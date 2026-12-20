#lang racket/base

;; Lowering for Scheme heap-object primitives and record helpers.
;;
;; Sections:
;;   - shared GC-safe runtime-call helpers (`alloc-object!`, `rt-call!`, ...);
;;   - record constructor/predicate/accessor calls;
;;   - compile-time UTF-8 string construction;
;;   - primitive dispatch for pairs/lists/vectors/strings/bytes/records/box?.
;;
;; Object logic lives in rt (`runtime/scheme/objects.rt`).  The scheme lowerer
;; only orchestrates GC-safe allocation: variable-size constructors query raw
;; byte sizes with leaf rt calls, allocate with a size-only may-gc? boundary
;; call (`scheme.objects/object-alloc`), then initialize fields/bytes with leaf
;; rt calls after reloading scheme values from their frame slots.

(provide lower-object-prim!
         lower-string-constant!
         lower-bytes-constant!
         lower-record-new-slots!
         lower-record-pred-slot!
         lower-record-ref-slot!
         raw-binop! raw-fixnum! alloc-object! rt-call!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../errors.rkt"
         "state.rkt"
         "boundary.rkt")

(define (raw-binop! st op a b name)
  (define r (new-vreg! st raw-type 'raw name))
  (emit! st 'binop #f op (core-v r) a b)
  (core-v r))

(define (op-of x) (if (exact-integer? x) (core-s x) x))

(define (raw-fixnum! st op name)
  (define v (ensure-vreg! st (op-of op) val-type 'value name))
  (define r (new-vreg! st raw-type 'raw
                       (string->symbol (format "~a-raw" name))))
  (emit! st 'binop #f 'sar (core-v r) v (core-i scheme-tag-bits))
  (core-v r))

(define (alloc-object! st size-op)
  (emit-runtime-helper-call! st 'scheme.objects/object-alloc
                             (list size-op)))

(define (rt-call! st entry ret arg-ops param-types [dst #f])
  (emit-runtime-call! st entry arg-ops param-types ret dst))

(define (size-from-fixnum-slot st slot-or-op scale offset)
  (define n (raw-fixnum! st slot-or-op 'obj-len))
  (define scaled (if (= scale 1)
                     n
                     (raw-binop! st 'mul n (core-i scale) 'obj-scaled)))
  (raw-binop! st 'add scaled (core-i offset) 'obj-size))

(define (need n actual name)
  (unless (= n actual)
    (scheme-fail 'scheme-lower
                 (format "~a expects ~a arguments" name n)
                 name #f)))

(define (lower-record-new-slots! st type-code field-slots src)
  (define n (length field-slots))
  (define obj (alloc-object! st (core-i (+ record-fields-off (* 8 n)))))
  (rt-call! st 'scheme.objects/record-init 'void
            (list obj
                  (core-i type-code)
                  (core-i (scheme-tag-fixnum n)))
            '(raw raw fixnum))
  (for ([slot (in-list field-slots)] [i (in-naturals)])
    (rt-call! st 'scheme.objects/record-set 'void
              (list obj
                    (core-i (scheme-tag-fixnum i))
                    (core-s slot))
              '(raw fixnum raw)))
  obj)

(define (lower-record-pred-slot! st type-code slot)
  (rt-call! st 'scheme.objects/record-type-p 'boolean
            (list (core-s slot) (core-i type-code))
            '(raw raw)))

(define (lower-record-ref-slot! st type-code index slot)
  (rt-call! st 'scheme.objects/record-type-ref 'raw
            (list (core-s slot)
                  (core-i type-code)
                  (core-i (scheme-tag-fixnum index)))
            '(raw raw fixnum)))

;; ---------------------------------------------------------------------------
;; compile-time UTF-8 string constants

(define (bytes->le-word bs off count)
  (let loop ([j 0] [w 0])
    (if (= j count)
        w
        (loop (add1 j)
              (bitwise-ior w
                           (arithmetic-shift (bytes-ref bs (+ off j))
                                             (* 8 j)))))))

(define (emit-const-bytes! st entry obj bs)
  (let loop ([off 0])
    (when (< off (bytes-length bs))
      (define count (min 7 (- (bytes-length bs) off)))
      (define word (bytes->le-word bs off count))
      (rt-call! st entry 'void
                (list obj (core-i off) (core-i word) (core-i count))
                '(raw raw raw raw))
      (loop (+ off count)))))

;; Build an immutable UTF-8 string object from compile-time bytes.  The
;; object is allocated first, then fully initialized by leaf calls before any
;; further safepoint.
(define (lower-string-constant! st str)
  (define bs (string->bytes/utf-8 str))
  (define len (bytes-length bs))
  (define obj (alloc-object! st (core-i (+ string-bytes-off len))))
  (rt-call! st 'scheme.objects/string-const-init 'void
            (list obj (core-i len)) '(raw raw))
  (emit-const-bytes! st 'scheme.objects/string-const-set-word obj bs)
  obj)

;; Build an immutable bytevector object from a compile-time byte list.
(define (lower-bytes-constant! st byte-list)
  (define bs (apply bytes byte-list))
  (define len (bytes-length bs))
  (define obj (alloc-object! st (core-i (+ bytevector-data-off len))))
  (rt-call! st 'scheme.objects/bytes-const-init 'void
            (list obj (core-i len)) '(raw raw))
  (emit-const-bytes! st 'scheme.objects/bytes-const-set-word obj bs)
  obj)

;; Copy the spine of list A and link its last pair to list B.  Each loop
;; iteration allocates one pair and uses leaf pair-init/pair-set-cdr calls;
;; head/tail/cur/child roots live in frame slots across allocation safepoints.
(define (lower-append2! st a-slot b-slot)
  (define cur-slot (new-temp-slot! st 'append-cur))
  (define head-slot (new-temp-slot! st 'append-head))
  (define tail-slot (new-temp-slot! st 'append-tail))
  (define result-slot (new-temp-slot! st 'append-result))
  (define loop-label (fresh-block-label! st))
  (define body-label (fresh-block-label! st))
  (define first-label (fresh-block-label! st))
  (define link-label (fresh-block-label! st))
  (define after-elem-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (define empty-label (fresh-block-label! st))
  (define nonempty-label (fresh-block-label! st))
  (define finish-label (fresh-block-label! st))

  (store-slot! st cur-slot (core-s a-slot))
  (store-slot! st head-slot (core-i scheme-imm-null))
  (store-slot! st tail-slot (core-i scheme-imm-null))
  (emit-term! st 'jump #f loop-label)

  (start-block! st loop-label)
  (define cur-v (load-slot! st cur-slot val-type 'value "append-cur-v"))
  (define live-flag (new-vreg! st raw-type 'raw "append-cur-live"))
  (emit! st 'cmp #f 'ne (core-v live-flag) cur-v (core-i scheme-imm-null))
  (emit-term! st 'brnz #f (core-v live-flag) body-label done-label)

  (start-block! st body-label)
  (define car-op
    (rt-call! st 'scheme.objects/pair-car 'raw
              (list (core-s cur-slot)) '(raw)))
  (define cdr-op
    (rt-call! st 'scheme.objects/pair-cdr 'raw
              (list (core-s cur-slot)) '(raw)))
  (define pair-op (alloc-object! st (core-i pair-size)))
  (rt-call! st 'scheme.objects/pair-init 'void
            (list pair-op car-op (core-i scheme-imm-null))
            '(raw raw raw))
  (define head-v (load-slot! st head-slot val-type 'value "append-head-v"))
  (define head-null (new-vreg! st raw-type 'raw "append-head-null"))
  (emit! st 'cmp #f 'eq (core-v head-null) head-v
         (core-i scheme-imm-null))
  (emit-term! st 'brnz #f (core-v head-null) first-label link-label)

  (start-block! st first-label)
  (store-slot! st head-slot pair-op)
  (store-slot! st tail-slot pair-op)
  (emit-term! st 'jump #f after-elem-label)

  (start-block! st link-label)
  (rt-call! st 'scheme.objects/pair-set-cdr 'void
            (list (core-s tail-slot) pair-op) '(raw raw))
  (store-slot! st tail-slot pair-op)
  (emit-term! st 'jump #f after-elem-label)

  (start-block! st after-elem-label)
  (store-slot! st cur-slot cdr-op)
  (emit-term! st 'jump #f loop-label)

  (start-block! st done-label)
  (define final-head (load-slot! st head-slot val-type 'value "append-head"))
  (define final-null (new-vreg! st raw-type 'raw "append-head-null"))
  (emit! st 'cmp #f 'eq (core-v final-null) final-head
         (core-i scheme-imm-null))
  (emit-term! st 'brnz #f (core-v final-null) empty-label nonempty-label)

  (start-block! st empty-label)
  (store-slot! st result-slot (core-s b-slot))
  (emit-term! st 'jump #f finish-label)

  (start-block! st nonempty-label)
  (rt-call! st 'scheme.objects/pair-set-cdr 'void
            (list (core-s tail-slot) (core-s b-slot)) '(raw raw))
  (store-slot! st result-slot (core-s head-slot))
  (emit-term! st 'jump #f finish-label)

  (start-block! st finish-label)
  (core-s result-slot))

(define (lower-object-prim! st name arg-slots src)
  (case name
    ;; -----------------------------------------------------------------------
    ;; pairs / lists
    [(cons)
     (need 2 (length arg-slots) name)
     (define obj (alloc-object! st (core-i pair-size)))
     (rt-call! st 'scheme.objects/pair-init 'void
               (list obj (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw raw raw))
     obj]
    [(car)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/pair-car 'raw
               (list (core-s (car arg-slots))) '(raw))]
    [(cdr)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/pair-cdr 'raw
               (list (core-s (car arg-slots))) '(raw))]
    [(pair?)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/pair-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(null?)
     (need 1 (length arg-slots) name)
     (define v (load-slot! st (car arg-slots) val-type 'value "null-v"))
     (bool-eq! st v (core-i scheme-imm-null))]
    [(list?)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/list-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(length)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/list-length 'fixnum
               (list (core-s (car arg-slots))) '(raw))]
    [(list-ref)
     (need 2 (length arg-slots) name)
     (rt-call! st 'scheme.objects/list-ref 'raw
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw fixnum))]
    [(%append2)
     (need 2 (length arg-slots) name)
     (lower-append2! st (car arg-slots) (cadr arg-slots))]
    [(memq memv member)
     (need 2 (length arg-slots) name)
     (rt-call! st
               (case name
                 [(memq) 'scheme.objects/memq]
                 [(memv) 'scheme.objects/memv]
                 [(member) 'scheme.objects/member])
               'raw
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw raw))]

    ;; -----------------------------------------------------------------------
    ;; vectors
    [(make-vector)
     (need 2 (length arg-slots) name)
     (define size (size-from-fixnum-slot st (car arg-slots) 8 vector-data-off))
     (define obj (alloc-object! st size))
     (rt-call! st 'scheme.objects/vector-init 'void
               (list obj (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw fixnum raw))
     obj]
    [(vector?)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/vector-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(vector-length)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/vector-length 'fixnum
               (list (core-s (car arg-slots))) '(raw))]
    [(vector-ref)
     (need 2 (length arg-slots) name)
     (rt-call! st 'scheme.objects/vector-ref 'raw
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw fixnum))]
    [(vector-set!)
     (need 3 (length arg-slots) name)
     (rt-call! st 'scheme.objects/vector-set 'void
               (list (core-s (car arg-slots))
                     (core-s (cadr arg-slots))
                     (core-s (caddr arg-slots)))
               '(raw fixnum raw))]
    [(list->vector)
     (need 1 (length arg-slots) name)
     (define len-slot (rt-call! st 'scheme.objects/list-length 'fixnum
                                (list (core-s (car arg-slots))) '(raw)))
     (define size (size-from-fixnum-slot st len-slot 8 8))
     (define obj (alloc-object! st size))
     (rt-call! st 'scheme.objects/list-copy-to-vector 'void
               (list obj (core-s (car arg-slots)) len-slot)
               '(raw raw fixnum))
     obj]

    ;; -----------------------------------------------------------------------
    ;; strings
    [(make-string)
     (need 2 (length arg-slots) name)
     ;; Upper bound: 4 bytes per UTF-8 codepoint + 12-byte header.
     (define size (size-from-fixnum-slot st (car arg-slots) 4 string-bytes-off))
     (define obj (alloc-object! st size))
     (rt-call! st 'scheme.objects/string-fill-init 'void
               (list obj (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw fixnum raw))
     obj]
    [(string?)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/string-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(string-length)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/string-length 'fixnum
               (list (core-s (car arg-slots))) '(raw))]
    [(string-ref)
     (need 2 (length arg-slots) name)
     (rt-call! st 'scheme.objects/string-ref 'raw
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw fixnum))]
    [(string=?)
     (need 2 (length arg-slots) name)
     (rt-call! st 'scheme.objects/string-eq 'boolean
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw raw))]
    [(string-append)
     (need 2 (length arg-slots) name)
     (define la-slot (rt-call! st 'scheme.objects/string-byte-length 'fixnum
                               (list (core-s (car arg-slots))) '(raw)))
     (define lb-slot (rt-call! st 'scheme.objects/string-byte-length 'fixnum
                               (list (core-s (cadr arg-slots))) '(raw)))
     (define ra (raw-fixnum! st la-slot 'str-la))
     (define rb (raw-fixnum! st lb-slot 'str-lb))
     (define total (raw-binop! st 'add ra rb 'str-total))
     (define size (raw-binop! st 'add total (core-i string-bytes-off) 'str-size))
     (define obj (alloc-object! st size))
     (rt-call! st 'scheme.objects/string-append-init 'void
               (list obj
                     (core-s (car arg-slots))
                     (core-s (cadr arg-slots)))
               '(raw raw raw))
     obj]

    ;; -----------------------------------------------------------------------
    ;; bytevectors
    [(make-bytes)
     (need 2 (length arg-slots) name)
     (define size (size-from-fixnum-slot st (car arg-slots) 1 bytevector-data-off))
     (define obj (alloc-object! st size))
     (rt-call! st 'scheme.objects/bytes-init 'void
               (list obj (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw fixnum fixnum))
     obj]
    [(bytes?)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/bytes-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(bytes-length)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/bytes-length 'fixnum
               (list (core-s (car arg-slots))) '(raw))]
    [(bytes-ref)
     (need 2 (length arg-slots) name)
     (rt-call! st 'scheme.objects/bytes-ref 'fixnum
               (list (core-s (car arg-slots)) (core-s (cadr arg-slots)))
               '(raw fixnum))]
    [(bytes-set!)
     (need 3 (length arg-slots) name)
     (rt-call! st 'scheme.objects/bytes-set 'void
               (list (core-s (car arg-slots))
                     (core-s (cadr arg-slots))
                     (core-s (caddr arg-slots)))
               '(raw fixnum fixnum))]

    ;; -----------------------------------------------------------------------
    ;; box predicate
    [(box?)
     (need 1 (length arg-slots) name)
     (rt-call! st 'scheme.objects/box-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [else
     (scheme-fail 'scheme-lower
                  (format "internal: not an object primitive: ~a" name)
                  name src)]))
