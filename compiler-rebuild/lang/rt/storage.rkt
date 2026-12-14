#lang racket/base

;; rt storage plan.
;;
;; Pure scan of a typed module produces one `storage-plan` per function.
;; Classification:
;;
;;   aggregate / vector type      -> slot(aggregate)
;;   address-taken scalar         -> slot(local | param)
;;   val                          -> slot(local | param)    (GC-visible, no vreg)
;;   scalar param                 -> param slot + vreg(entry load)
;;   other scalar                 -> vreg(local)
;;   sret                         -> slot(sret), type (ptr ret)
;;
;; Input must already be typed (no ivar) and names resolved to keys.
;; Output ids are dense, assigned in deterministic source order.

(provide plan-rt-module
         plan-typed-fun
         address-taken-keys)

(require racket/list
         racket/match
         "datum.rkt"
         "types.rkt"
         "errors.rkt")

;; ---------------------------------------------------------------------------
;; traversal helpers

(define (ast-children e)
  (define tag (ast-tag e))
  (case tag
    [(literal void var lambda-ptr) '()]
    [(define-var) (let ([i (ast-ref e 1)]) (if i (list i) '()))]
    [(set) (list (ast-ref e 1))]
    [(if) (list (ast-ref e 0) (ast-ref e 1) (ast-ref e 2))]
    [(when while) (cons (ast-ref e 0) (ast-ref e 1))]
    [(return) (let ([v (ast-ref e 0)]) (if v (list v) '()))]
    [(begin) (ast-ref e 0)]
    [(let) (append (map binding-init (ast-ref e 0)) (list (ast-ref e 1)))]
    [(call) (ast-ref e 1)]
    [(call-ptr) (cons (ast-ref e 0) (ast-ref e 1))]
    [(prim) (filter ast? (ast-ref e 1))]
    [(addr-of read) '()]
    [(make) (map cdr (ast-ref e 1))]
    [(array-of vector-literal) (ast-ref e 1)]
    [(zero asm) '()]
    [else '()]))

(define (expr-places e)
  (define tag (ast-tag e))
  (case tag
    [(set addr-of read) (list (ast-ref e 0))]
    [else '()]))

(define (walk-place p walk-expr collect-var)
  (case (place-tag p)
    [(var) (collect-var (place-ref p 0))]
    [(field) (walk-place (place-ref p 0) walk-expr collect-var)]
    [(index)
     (walk-place (place-ref p 0) walk-expr collect-var)
     (walk-expr (place-ref p 1))]
    [(deref) (walk-expr (place-ref p 0))]
    [else (void)]))

(define (walk-expr-tree e walk-expr collect-var)
  (for ([p (in-list (expr-places e))])
    (walk-place p walk-expr collect-var))
  (for ([c (in-list (ast-children e))])
    (walk-expr c)))

;; Collect variable keys referenced by an address-of place chain.
(define (place-root-vars p)
  (case (place-tag p)
    [(var) (list (place-ref p 0))]
    [(field index) (place-root-vars (place-ref p 0))]
    [else '()]))

(define (address-taken-keys fun)
  (define seen (make-hash))
  (define out '())
  (define (collect-var k)
    (unless (hash-has-key? seen k)
      (hash-set! seen k #t)
      (set! out (append out (list k)))))
  (define (walk e)
    (when (and (ast? e) (eq? (ast-tag e) 'addr-of))
      (for ([k (in-list (place-root-vars (ast-ref e 0)))])
        (collect-var k)))
    (for ([p (in-list (expr-places e))])
      (walk-place p walk (lambda (_k) (void))))
    (for ([c (in-list (ast-children e))]) (walk c)))
  (walk (typed-fun-body fun))
  out)

;; Collect local bindings in source order: (list (key type hint src)).
(define (collect-locals fun)
  (define seen (make-hash))
  (define out '())
  (for ([f (in-list (typed-fun-formals fun))])
    (hash-set! seen (typed-formal-key f) #t))
  (define (add! key type hint src)
    (unless (hash-has-key? seen key)
      (hash-set! seen key #t)
      (set! out (append out (list (list key type hint src))))))
  (define (walk e)
    (when (and (ast? e) (eq? (ast-tag e) 'let))
      (for ([b (in-list (ast-ref e 0))])
        (add! (binding-key b) (binding-type b) 'let (binding-src b))
        (walk (binding-init b)))
      (walk (ast-ref e 1)))
    (when (and (ast? e) (eq? (ast-tag e) 'define-var))
      (add! (ast-ref e 0) (ast-type e) 'define-var (ast-src e))
      (when (ast-ref e 1) (walk (ast-ref e 1))))
    (unless (and (ast? e) (memq (ast-tag e) '(let define-var)))
      (for ([p (in-list (expr-places e))])
        (walk-place p walk (lambda (_k) (void))))
      (for ([c (in-list (ast-children e))]) (walk c))))
  (walk (typed-fun-body fun))
  out)

;; ---------------------------------------------------------------------------
;; plan

(define (aggregate? t) (type-aggregate? t))
(define (slot-needed? type address-taken?)
  (or (aggregate? type) (type-value? type) address-taken?))

(define (plan-typed-fun fun)
  (define addr-taken (address-taken-keys fun))
  (define addr-set (make-hash))
  (for ([k (in-list addr-taken)]) (hash-set! addr-set k #t))
  (define next-vreg 0)
  (define next-slot 0)
  (define vregs '())
  (define slots '())
  (define params '())
  (define sret '())

  (define (new-vreg! key type kind name)
    (define id next-vreg)
    (set! next-vreg (add1 next-vreg))
    (set! vregs (append vregs (list (make-plan-vreg id key type kind name))))
    id)
  (define (new-slot! key type kind name)
    (define id next-slot)
    (set! next-slot (add1 next-slot))
    (set! slots (append slots (list (make-plan-slot id key kind type name))))
    id)

  ;; parameters: always get a param slot
  (for ([f (in-list (typed-fun-formals fun))] [i (in-naturals)])
    (define key (typed-formal-key f))
    (define type (typed-formal-type f))
    (define name (typed-formal-name f))
    (define slot-id (new-slot! key type 'param name))
    (set! params (append params (list (make-plan-param i key slot-id))))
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
       (define kind (if (aggregate? type) 'aggregate 'local))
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
    (set! sret (append sret (list id))))

  (make-storage-plan vregs slots params sret))

(define (key-display-name k)
  (cond
    [(and (pair? k) (eq? (car k) 'local-ref)) (cadr k)]
    [(and (pair? k) (eq? (car k) 'module-ref)) (list-ref k 3)]
    [(symbol? k) k]
    [else 'tmp]))

(define (plan-rt-module typed-module)
  (with-rt-diagnostics
   (lambda ()
     (define entries
       (for/list ([f (in-list (rt-module-funs typed-module))])
         (list (typed-fun-label f) (plan-typed-fun f))))
     (values (make-storage-plan-module entries) '()))))
