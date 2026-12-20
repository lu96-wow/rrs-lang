#lang racket/base

;; rt storage plan.
;;
;; Pure scan of a typed module produces one `storage-plan` per function.
;; Classification:
;;
;;   aggregate / vector type      -> slot(aggregate)
;;   address-taken scalar         -> slot(local | param)
;;   scalar param                 -> param slot + vreg(entry load)
;;   other scalar (including val) -> vreg(local)
;;
;; rt has no GC; `val` is an opaque 8-byte word, not a GC-visible slot.
;;   sret                         -> slot(sret), type (ptr ret)
;;
;; Input must already be typed (no ivar) and names resolved to keys.
;; Output ids are dense, assigned in deterministic source order.

(provide plan-rt-module
         plan-typed-fun
         address-taken-keys)

(require racket/list
         racket/match
         "../compiler/common/sexp.rkt"
         "datum.rkt"
         "types.rkt"
         "errors.rkt")

;; ---------------------------------------------------------------------------
;; traversal helpers

(define (ast-children e)
  (ast-child-exprs e))

(define (expr-places e)
  (ast-child-places e))

(define (walk-place p walk-expr collect-var)
  (case (place-tag p)
    [(var) (collect-var (place-ref p 0))]
    [else
     (when (place-base-place p)
       (walk-place (place-base-place p) walk-expr collect-var))
     (for ([e (in-list (place-child-exprs p))])
       (walk-expr e))]))

;; Collect variable keys referenced by an address-of place chain.
(define (place-root-vars p)
  (cond
    [(eq? (place-tag p) 'var) (list (place-ref p 0))]
    [(place-base-place p) (place-root-vars (place-base-place p))]
    [else '()]))

(define (address-taken-keys fun)
  (define seen (make-hash))
  (define out-rev '())
  (define (collect-var k)
    (unless (hash-has-key? seen k)
      (hash-set! seen k #t)
      (set! out-rev (cons k out-rev))))
  (define (walk e)
    (when (and (ast? e) (eq? (ast-tag e) 'addr-of))
      (for ([k (in-list (place-root-vars (ast-ref e 0)))])
        (collect-var k)))
    (for ([p (in-list (expr-places e))])
      (walk-place p walk (lambda (_k) (void))))
    (for ([c (in-list (ast-children e))]) (walk c)))
  (walk (typed-fun-body fun))
  (reverse out-rev))

;; Collect local bindings in source order: (list (key type hint src)).
(define (collect-locals fun)
  (define seen (make-hash))
  (define out-rev '())
  (for ([f (in-list (typed-fun-formals fun))])
    (hash-set! seen (typed-formal-key f) #t))
  (define (add! key type hint src)
    (unless (hash-has-key? seen key)
      (hash-set! seen key #t)
      (set! out-rev (cons (list key type hint src) out-rev))))
  (define (walk e)
    (when (and (ast? e) (eq? (ast-tag e) 'let))
      (for ([b (in-list (ast-ref e 0))])
        (add! (binding-key b) (binding-type b) 'let (binding-src b))
        (walk (binding-init b)))
      (walk (ast-ref e 1)))
    (when (and (ast? e) (eq? (ast-tag e) 'define-var))
      (add! (ast-ref e 0) (ast-ref e 1) 'define-var (ast-src e))
      (when (ast-ref e 2) (walk (ast-ref e 2))))
    (unless (and (ast? e) (memq (ast-tag e) '(let define-var)))
      (for ([p (in-list (expr-places e))])
        (walk-place p walk (lambda (_k) (void))))
      (for ([c (in-list (ast-children e))]) (walk c))))
  (walk (typed-fun-body fun))
  (reverse out-rev))

;; ---------------------------------------------------------------------------
;; plan

(define (slot-needed? type address-taken?)
  (or (type-aggregate? type) address-taken?))

(define (plan-typed-fun fun)
  (define addr-taken (address-taken-keys fun))
  (define addr-set (make-hash))
  (for ([k (in-list addr-taken)]) (hash-set! addr-set k #t))
  (define next-vreg 0)
  (define next-slot 0)
  (define vregs-rev '())
  (define slots-rev '())
  (define params-rev '())
  (define sret-rev '())

  (define (new-vreg! key type kind name)
    (define id next-vreg)
    (set! next-vreg (add1 next-vreg))
    (set! vregs-rev (cons (make-plan-vreg id key type kind name) vregs-rev))
    id)
  (define (new-slot! key type kind name)
    (define id next-slot)
    (set! next-slot (add1 next-slot))
    (set! slots-rev (cons (make-plan-slot id key kind type name) slots-rev))
    id)

  ;; parameters: always get a param slot
  (for ([f (in-list (typed-fun-formals fun))] [i (in-naturals)])
    (define key (typed-formal-key f))
    (define type (typed-formal-type f))
    (define name (typed-formal-name f))
    (define slot-id (new-slot! key type 'param name))
    (set! params-rev (cons (make-plan-param i key slot-id) params-rev))
    (cond
      [(slot-needed? type (hash-has-key? addr-set key)) (void)]
      [(type-register-allocatable? type)
       (new-vreg! key type 'param name)]
      [else (void)]))

  ;; locals from let and block define-var
  (for ([entry (in-list (collect-locals fun))])
    (match-define (list key type hint src) entry)
    (define name (key-display-name key))
    (cond
      [(slot-needed? type (hash-has-key? addr-set key))
       (define kind (if (type-aggregate? type) 'aggregate 'local))
       (new-slot! key type kind name)]
      [(type-register-allocatable? type)
       (new-vreg! key type 'local name)]
      [else
       (rt-fail 'rt-storage
                (format "local type cannot be stored: ~a" (type->string type))
                entry src)]))

  ;; hidden sret
  (when (type-aggregate? (typed-fun-ret fun))
    (define sret-type (make-ptr (typed-fun-ret fun)))
    (define id (new-slot! 'sret sret-type 'sret "sret"))
    (set! sret-rev (cons id sret-rev)))

  (make-storage-plan (reverse vregs-rev)
                     (reverse slots-rev)
                     (reverse params-rev)
                     (reverse sret-rev)))

(define (key-display-name k)
  (cond
    [(tagged-list? k 'local-ref) (cadr k)]
    [(tagged-list? k 'module-ref) (list-ref k 3)]
    [(symbol? k) k]
    [else 'tmp]))

(define (plan-rt-module typed-module)
  (with-rt-diagnostics
   (lambda ()
     (define entries
       (for/list ([f (in-list (rt-module-funs typed-module))])
         (list (typed-fun-label f) (plan-typed-fun f))))
     (values (make-storage-plan-module entries) '()))))
