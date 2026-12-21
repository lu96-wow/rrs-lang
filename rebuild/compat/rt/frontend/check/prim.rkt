#lang racket/base

;; Primitive expression checking and conversion rules.
;;
;; `check-expr` is supplied explicitly by the caller so primitive operands use
;; the same checking entry point without a module cycle with `expr.rkt`.

(provide check-prim)

(require racket/list
         racket/match
         "../../compiler/common/api.rkt"
         "../datum.rkt"
         "../types.rkt"
         "../names.rkt"
         "../prim.rkt"
         "state.rkt"
         "unify.rkt"
         "error.rkt")

(define (check-prim c e check-expr)
  (define src (expr-src e))
  (define prim (ast-ref e 0))
  (define rands (ast-ref e 1))
  (define st (cctx-st c))
  (define ar (prim-arity prim))
  (when (and ar (not (prim-arity-ok? (length rands) ar)))
    (fail 'rt-check
          (format "~a expects ~a argument(s), got ~a"
                  prim (prim-arity-label ar) (length rands))
          e src))
  (define (checked) (for/list ([r (in-list rands)]) (check-expr c r)))
  (define (unify-same-operand-types! what rs)
    ;; Unify operands left-to-right; on a concrete mismatch report the
    ;; offending operand position before falling back to generic unify!.
    (define t (expr-type (car rs)))
    (for ([r (in-list (cdr rs))] [i (in-naturals 2)])
      (define a (deref t st))
      (define b (deref (expr-type r) st))
      (when (and (not (ivar? a)) (not (ivar? b))
                 (not (check-core-equal? (type->check-core a)
                                         (type->check-core b))))
        (fail 'rt-check
              (format "~a operand ~a has type ~a, expected ~a"
                      what i (type->string b) (type->string a))
              r (expr-src r)))
      (set! t (unify! t (expr-type r) st what e src)))
    t)
  (define (same-int what)
    (define rs (checked))
    (define t (unify-same-operand-types! what rs))
    (define ti (expect-int! t st what e src))
    (ast-prim src ti prim rs))
  (case prim
    [(+ - * band bor bxor) (same-int prim)]
    [(/ rem)
     (same-int prim)]
    [(neg bnot)
     (define rs (checked))
     (define t (expect-int! (expr-type (car rs)) st prim e src))
     (ast-prim src t prim rs)]
    [(shl shr sar)
     (define rs (checked))
     (unless (= (length rs) 2) (fail 'rt-check "shift arity" e src))
     (define t (expect-int! (expr-type (car rs)) st prim e src))
     (unify! (make-bnum 64 #f) (expr-type (cadr rs)) st prim e src)
     (ast-prim src t prim rs)]
    [(= != < <= > >=)
     (define rs (checked))
     (define t (unify-same-operand-types! prim rs))
     (define t* (deref t st))
     (unless (or (ivar? t*)
                 (type-bnum? t*)
                 (and (memq t* '(char string bytes))
                      (andmap (lambda (r)
                                (equal? (deref (expr-type r) st) t*))
                              rs)))
       (fail 'rt-check
             (format "~a: cannot compare ~a" prim (type->string t*))
             e src))
     (ast-prim src bool-type prim rs)]
    [(land lor lnot)
     (define rs (checked))
     (for ([r (in-list rs)])
       (expect-bool! (expr-type r) st e src))
     (ast-prim src bool-type prim rs)]
    [(ptr-add ptr-sub)
     (define rs (checked))
     (unless (= (length rs) 2) (fail 'rt-check "ptr arithmetic arity" e src))
     (define lt (expect-address! (expr-type (car rs)) st e src))
     (unify! (make-bnum 64 #f) (expr-type (cadr rs)) st prim e src)
     (ast-prim src lt prim rs)]
    [(ptr-diff)
     (define rs (checked))
     (unless (= (length rs) 2) (fail 'rt-check "ptr-diff arity" e src))
     (for ([r (in-list rs)]) (expect-address! (expr-type r) st e src))
     (ast-prim src (make-bnum 64 #t) prim rs)]
    [(ptr-null)
     (ast-prim src addr-type prim '())]
    [(ptr-null?)
     (define rs (checked))
     (expect-address! (expr-type (car rs)) st e src)
     (ast-prim src bool-type prim rs)]
    [(sizeof alignof array-bytes)
     ;; operands are explicit (type τ) wrappers, not expressions.
     (match rands
       [(list tops)
        (unless (prim-type? tops)
          (fail 'rt-check (format "~a needs a (type T) operand" prim) e src))
        (ast-prim src (make-bnum 64 #t) prim rands)]
       [_ (fail 'rt-check (format "bad ~a" prim) e src)])]
    [(offsetof)
     (match rands
       [(list tops fops)
        (unless (and (prim-type? tops) (prim-field? fops))
          (fail 'rt-check "offsetof needs (type T) and (field-key f)" e src))
        (define typ (prim-type-value tops))
        (define fk (prim-field-value fops))
        (define st* (deref typ st))
        (define sd (and (type-struct? st*)
                        (hash-ref (cctx-structs-by-key c) (cadr st*) #f)))
        (unless sd (fail 'rt-check "offsetof needs a known struct type" e src))
        (define fk* (resolve-field-key sd fk))
        (unless fk* (fail 'rt-check "unknown offsetof field" fk src))
        (ast-prim src (make-bnum 64 #t) prim
                  (list (make-prim-type st*) (make-prim-field fk*)))]
       [_ (fail 'rt-check "bad offsetof" e src)])]
    [(load)
     (match rands
       [(list tops p off)
        (unless (prim-type? tops)
          (fail 'rt-check "load needs a (type T) operand" e src))
        (define target (prim-type-value tops))
        (unless (load-store-type? target)
          (fail 'rt-check "load type must be scalar/raw" target src))
        (define p* (check-expr c p))
        (expect-address! (expr-type p*) st e src)
        (define off* (check-expr c off))
        (unify! (make-bnum 64 #f) (expr-type off*) st 'rt-check 'load src)
        (ast-prim src target 'load (list tops p* off*))]
       [_ (fail 'rt-check "bad load" e src)])]
    [(store)
     (match rands
       [(list tops p off v)
        (unless (prim-type? tops)
          (fail 'rt-check "store needs a (type T) operand" e src))
        (define target (prim-type-value tops))
        (unless (load-store-type? target)
          (fail 'rt-check "store type must be scalar/raw" target src))
        (define p* (check-expr c p))
        (expect-address! (expr-type p*) st e src)
        (define off* (check-expr c off))
        (unify! (make-bnum 64 #f) (expr-type off*) st 'rt-check 'store src)
        (define v* (check-expr c v))
        (unify! target (expr-type v*) st 'rt-check 'store src)
        (ast-prim src void-type 'store (list tops p* off* v*))]
       [_ (fail 'rt-check "bad store" e src)])]
    [(truncate zext sext bitcast)
     (match rands
       [(list tops x)
        (unless (prim-type? tops)
          (fail 'rt-check (format "~a needs a (type T) operand" prim) e src))
        (define target (prim-type-value tops))
        (define x* (check-expr c x))
        (check-conversion prim target x* e src st)
        (ast-prim src target prim (list tops x*))]
       [_ (fail 'rt-check "bad conversion" e src)])]
    [(object-as-layout layout-as-object)
     (match rands
       [(list x tops)
        (unless (prim-type? tops)
          (fail 'rt-check (format "~a needs a (type T) operand" prim) e src))
        (define target (prim-type-value tops))
        (define x* (check-expr c x))
        (expect-address! (expr-type x*) st e src)
        (ast-prim src addr-type prim (list x* tops))]
       [_ (fail 'rt-check "bad object/layout conversion" e src)])]
    [(make-foreign)
     (define rs (checked))
     (expect-address! (expr-type (car rs)) st e src)
     (ast-prim src val-type prim rs)]
    [(foreign?)
     (define rs (checked))
     (unify! val-type (expr-type (car rs)) st prim e src)
     (ast-prim src bool-type prim rs)]
    [(value-tag)
     (define rs (checked))
     (unify! val-type (expr-type (car rs)) st prim e src)
     (ast-prim src (make-bnum 8 #f) prim rs)]
    [(foreign-ptr unsafe-borrow)
     (define rs (checked))
     (unify! val-type (expr-type (car rs)) st prim e src)
     (ast-prim src addr-type prim rs)]
    [else (fail 'rt-check (format "unknown primitive: ~a" prim) e src)]))

(define (load-store-type? t)
  (or (type-bnum? t) (type-ptr? t) (type-lambda-ptr? t)
      (memq t '(bool addr char string bytes))))

(define (check-conversion prim target x e src st)
  (define tx (deref (expr-type x) st))
  (define x-ivar? (ivar? tx))
  (define target-lp (type-lambda-ptr? target))
  (define target-ptr (type-ptr? target))
  (define target-bnum (type-bnum? target))
  (define target-char (type-char? target))
  (unless (or target-lp target-ptr target-bnum target-char)
    (fail 'rt-check (format "~a target must be integer/char/ptr/lambda-ptr" prim) e src))
  (define x-lp (type-lambda-ptr? tx))
  (define x-ptr (type-ptr? tx))
  (define x-bnum (type-bnum? tx))
  (define x-char (type-char? tx))
  (unless (or x-lp x-ptr x-bnum x-char (ivar? tx))
    (fail 'rt-check "conversion source must be integer/char/ptr/lambda-ptr" e src))
  (define tw (cond [target-lp 64] [target-ptr 64] [target-bnum (cadr target)]
                   [target-char 32] [else #f]))
  (define sw (cond [x-lp 64] [x-ptr 64] [x-bnum (cadr tx)]
                   [x-char 32] [x-ivar? 64] [else #f]))
  (case prim
    [(truncate)
     (unless (and (or x-bnum x-char x-ivar?)
                  (or target-bnum target-char) (<= tw sw))
       (fail 'rt-check "truncate: target wider than source" e src))]
    [(zext)
     (define x-unsigned? (or x-char (and x-bnum (not (caddr tx)))))
     (unless (and x-unsigned? target-bnum (> tw sw))
       (fail 'rt-check "zext: source must be unsigned/char and target wider" e src))]
    [(sext)
     (unless (and x-bnum (caddr tx) target-bnum (> tw sw))
       (fail 'rt-check "sext: source must be signed and target wider" e src))]
    [(bitcast)
     (cond
       [target-char
        (unless (or x-char (and x-bnum (= sw 32)))
          (fail 'rt-check "bitcast: char target needs char or 32-bit source" e src))]
       [x-char
        (unless (or target-char (and target-bnum (= tw 32)))
          (fail 'rt-check "bitcast: char source needs char or 32-bit target" e src))]
       [(or target-lp target-ptr)
        (unless (or x-lp x-ptr (and x-bnum (= 64 sw)))
          (fail 'rt-check "bitcast: pointer target needs pointer/64-bit source" e src))]
       [(or x-lp x-ptr)
        (unless (= tw 64)
          (fail 'rt-check "bitcast: pointer source needs 64-bit target" e src))]
       [else
        (unless (and x-bnum target-bnum (= tw sw))
          (fail 'rt-check "bitcast: widths must match" e src))])]))
