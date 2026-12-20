#lang racket/base

;; Lowering for hash table primitives.  Hash handles (type 16) point at a
;; separate storage object (type 17), so growth can allocate a fresh storage
;; through the GC-safe object-alloc boundary and install it in place without
;; changing the hash table value's identity.

(provide lower-hash-prim!
         hash-primitive?)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../errors.rkt"
         "state.rkt"
         "object.rkt")

(define hash-prims
  '(make-hash make-hasheq make-hasheqv
    make-immutable-hash make-immutable-hasheq make-immutable-hasheqv
    hash hasheq hasheqv
    hash? hash-equal? hash-eqv? hash-eq?
    mutable-hash? immutable-hash?
    hash-set! hash-set
    hash-ref hash-ref-key hash-has-key?
    hash-remove! hash-clear! hash-length hash-empty?))

(define (hash-primitive? name) (and (memq name hash-prims) #t))

(define (hash-mode-for name)
  (case name
    [(make-hash make-immutable-hash hash) 0]
    [(make-hasheqv make-immutable-hasheqv hasheqv hash-eqv?) 1]
    [(make-hasheq make-immutable-hasheq hasheq hash-eq?) 2]
    [else 0]))

(define (immutable-constructor? name)
  (and (memq name '(make-immutable-hash make-immutable-hasheq
                    make-immutable-hasheqv
                    hash hasheq hasheqv))
       #t))

(define (storage-size-op st cap-raw)
  (define cap-words (raw-binop! st 'mul cap-raw (core-i hash-entry-size) 'hash-cap-bytes))
  (raw-binop! st 'add cap-words (core-i hash-storage-entries-off) 'hash-storage-size))

(define (alloc-hash-handle! st mode-op immutable?)
  (define h (alloc-object! st (core-i hash-handle-size)))
  (rt-call! st 'scheme.hash/hash-init-handle 'void
            (list h mode-op (core-i (if immutable? 1 0)))
            '(raw raw raw))
  h)

(define (alloc-hash-storage! st cap-raw)
  (define size (storage-size-op st cap-raw))
  (define s (alloc-object! st size))
  (rt-call! st 'scheme.hash/hash-storage-init 'void
            (list s cap-raw) '(raw raw))
  s)

(define (init-hash-fixed! st mode cap immutable?)
  (define h (alloc-hash-handle! st (core-i mode) immutable?))
  (define cap-raw (core-i cap))
  (define s (alloc-hash-storage! st cap-raw))
  (rt-call! st 'scheme.hash/hash-install 'void (list h s) '(raw raw))
  h)

(define (init-hash-dynamic! st mode immutable? cap-slot)
  (define cap-raw (raw-fixnum! st cap-slot 'hash-cap))
  (define h (alloc-hash-handle! st (core-i mode) immutable?))
  (define s (alloc-hash-storage! st cap-raw))
  (rt-call! st 'scheme.hash/hash-install 'void (list h s) '(raw raw))
  h)

;; Grow in place if the load threshold is reached.  Returns after continuing
;; in a fresh block so callers may emit further instructions.
(define (emit-grow-if-needed! st h)
  (define need?
    (rt-call! st 'scheme.hash/hash-needs-grow 'boolean (list h) '(raw)))
  (define need-v (ensure-vreg! st need? val-type 'value "hash-grow-bool"))
  (define flag (new-vreg! st raw-type 'raw "hash-grow-flag"))
  (emit! st 'cmp #f 'ne (core-v flag) need-v (core-i scheme-imm-false))
  (define grow-label (fresh-block-label! st))
  (define cont-label (fresh-block-label! st))
  (emit-term! st 'brnz #f (core-v flag) grow-label cont-label)
  (start-block! st grow-label)
  (define cap-slot
    (rt-call! st 'scheme.hash/hash-capacity 'fixnum (list h) '(raw)))
  (define cap-raw (raw-fixnum! st cap-slot 'hash-old-cap))
  (define newcap (raw-binop! st 'mul cap-raw (core-i 2) 'hash-new-cap))
  (define ns (alloc-hash-storage! st newcap))
  (rt-call! st 'scheme.hash/hash-copy-resize 'void
            (list h ns newcap) '(raw raw raw))
  (emit-term! st 'jump #f cont-label)
  (start-block! st cont-label))

(define (power-of-two-for-pairs pairs)
  (let loop ([cap 8] [need (* pairs 2)])
    (if (< cap need) (loop (* cap 2) need) cap)))

(define (lower-make-hash! st name arg-slots src)
  (define mode (hash-mode-for name))
  (define immutable? (immutable-constructor? name))
  (cond
    [(null? arg-slots)
     (init-hash-fixed! st mode 8 immutable?)]
    [(null? (cdr arg-slots))
     (define assocs (core-s (car arg-slots)))
     (define cap-slot
       (rt-call! st 'scheme.hash/hash-assoc-capacity 'fixnum
                 (list assocs) '(raw)))
     (define h (init-hash-dynamic! st mode immutable? cap-slot))
     (rt-call! st 'scheme.hash/hash-populate-assocs 'void
               (list h assocs) '(raw raw))
     h]
    [else
     (scheme-fail 'scheme-lower
                  (format "~a expects 0 or 1 argument" name)
                  name src)]))

(define (lower-variadic-hash! st name arg-slots src)
  (unless (even? (length arg-slots))
    (scheme-fail 'scheme-lower
                 (format "~a expects an even number of arguments" name)
                 name src))
  (define mode (hash-mode-for name))
  (define pairs (quotient (length arg-slots) 2))
  (define cap (power-of-two-for-pairs pairs))
  (define h (init-hash-fixed! st mode cap #t))
  (let loop ([rest arg-slots])
    (unless (null? rest)
      (rt-call! st 'scheme.hash/hash-put-raw 'void
                (list h (core-s (car rest)) (core-s (cadr rest))
                      (core-i 1))
                '(raw raw raw raw))
      (loop (cddr rest))))
  h)

(define (lower-hash-ref! st name arg-slots src)
  (define (need n)
    (unless (and (>= (length arg-slots) n)
                 (<= (length arg-slots) (add1 n)))
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a or ~a arguments" name n (add1 n))
                   name src)))
  (need 2)
  (define h (core-s (car arg-slots)))
  (define key (core-s (cadr arg-slots)))
  (define key-mode? (eq? name 'hash-ref-key))
  (if (null? (cddr arg-slots))
      (rt-call! st
                (if key-mode?
                    'scheme.hash/hash-get-key-trap
                    'scheme.hash/hash-get-trap)
                'raw (list h key) '(raw raw))
      (rt-call! st
                (if key-mode?
                    'scheme.hash/hash-get-key-default
                    'scheme.hash/hash-get-default)
                'raw (list h key (core-s (caddr arg-slots)))
                '(raw raw raw))))

(define (lower-hash-set-immutable! st h key val)
  ;; Functionally copy into a fresh immutable handle/storage and insert.
  (define mode-slot
    (rt-call! st 'scheme.hash/hash-mode 'fixnum (list h) '(raw)))
  (define mode-raw (raw-fixnum! st mode-slot 'hash-mode))
  (define count-slot
    (rt-call! st 'scheme.hash/hash-len 'fixnum (list h) '(raw)))
  (define count-raw (raw-fixnum! st count-slot 'hash-count))
  (define cap-slot
    (rt-call! st 'scheme.hash/hash-capacity-for 'fixnum
              (list count-raw) '(raw)))
  (define cap-raw (raw-fixnum! st cap-slot 'hash-new-capacity))
  (define newh (alloc-hash-handle! st mode-raw #t))
  (define ns (alloc-hash-storage! st cap-raw))
  (rt-call! st 'scheme.hash/hash-copy-to-handle 'void
            (list h newh ns cap-raw) '(raw raw raw raw))
  (rt-call! st 'scheme.hash/hash-put-raw 'void
            (list newh key val (core-i 1)) '(raw raw raw raw))
  newh)

(define (lower-hash-prim! st name arg-slots src)
  (define (need n)
    (unless (= n (length arg-slots))
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a arguments" name n)
                   name src)))
  (case name
    [(make-hash make-hasheq make-hasheqv
      make-immutable-hash make-immutable-hasheq make-immutable-hasheqv)
     (lower-make-hash! st name arg-slots src)]
    [(hash hasheq hasheqv)
     (lower-variadic-hash! st name arg-slots src)]
    [(hash-ref hash-ref-key)
     (lower-hash-ref! st name arg-slots src)]
    [(hash?)
     (need 1)
     (rt-call! st 'scheme.hash/hash-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(hash-equal?)
     (need 1)
     (rt-call! st 'scheme.hash/hash-equal-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(hash-eqv?)
     (need 1)
     (rt-call! st 'scheme.hash/hash-eqv-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(hash-eq?)
     (need 1)
     (rt-call! st 'scheme.hash/hash-eq-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(mutable-hash?)
     (need 1)
     (rt-call! st 'scheme.hash/hash-mutable-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(immutable-hash?)
     (need 1)
     (rt-call! st 'scheme.hash/hash-immutable-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(hash-set!)
     (need 3)
     (define h (core-s (car arg-slots)))
     (define key (core-s (cadr arg-slots)))
     (define val (core-s (caddr arg-slots)))
     (emit-grow-if-needed! st h)
     (rt-call! st 'scheme.hash/hash-put-mut 'void
               (list h key val) '(raw raw raw))
     (core-i scheme-imm-unspecified)]
    [(hash-set)
     (need 3)
     (lower-hash-set-immutable! st
                                (core-s (car arg-slots))
                                (core-s (cadr arg-slots))
                                (core-s (caddr arg-slots)))]
    [(hash-has-key?)
     (need 2)
     (rt-call! st 'scheme.hash/hash-has-key 'boolean
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw raw))]
    [(hash-remove!)
     (need 2)
     (rt-call! st 'scheme.hash/hash-remove 'void
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw raw))
     (core-i scheme-imm-unspecified)]
    [(hash-clear!)
     (need 1)
     (rt-call! st 'scheme.hash/hash-clear 'void
               (list (core-s (car arg-slots))) '(raw))
     (core-i scheme-imm-unspecified)]
    [(hash-length)
     (need 1)
     (rt-call! st 'scheme.hash/hash-len 'fixnum
               (list (core-s (car arg-slots))) '(raw))]
    [(hash-empty?)
     (need 1)
     (define len-op
       (rt-call! st 'scheme.hash/hash-len 'fixnum
                 (list (core-s (car arg-slots))) '(raw)))
     (bool-eq! st (ensure-vreg! st len-op val-type 'value "hash-empty-len")
               (core-i (scheme-tag-fixnum 0)))]
    [else
     (scheme-fail 'scheme-lower
                  (format "internal: not a hash primitive: ~a" name)
                  name src)]))
