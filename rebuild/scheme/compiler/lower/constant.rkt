#lang racket/base

;; Heap constant collection and materialization.
;;
;; Parse produces `s-const` nodes carrying a printable constant descriptor.
;; This pass:
;;   - collects constants in deterministic source traversal order and maps
;;     each parse id to a hidden module constant global label;
;;   - emits `global-get` for constant expression references;
;;   - materializes a descriptor graph during module initialization using the
;;     GC-safe two-phase protocol (allocate/init leaves; live children stay in
;;     frame slots across later allocation safepoints).

(provide collect-constants
         collect-fun-ref-labels
         lower-constant-ref!
         lower-constant-value!)

(require racket/list
         "../../../rt/compiler/common/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../errors.rkt"
         "state.rkt"
         "object.rkt"
         "symbol.rkt"
         "number.rkt")

;; ---------------------------------------------------------------------------
;; deterministic collection

(define (collect-constants mod path)
  (define entries-rev '())
  (define seen (make-hash))
  (define (add! e)
    (define id (s-const-id e))
    (unless (hash-has-key? seen id)
      (hash-set! seen id #t)
      (set! entries-rev
            (cons (list id (s-const-datum e) (s-const-src e))
                  entries-rev))))
  (define (walk x)
    (cond
      [(s-const? x) (add! x)]
      [(s-lit? x) (void)]
      [(s-local? x) (void)]
      [(s-global? x) (void)]
      [(s-fun-ref? x) (void)]
      [(s-prim-ref? x) (void)]
      [(s-if? x)
       (walk (s-if-test x)) (walk (s-if-then x)) (walk (s-if-else x))]
      [(s-begin? x)
       (for ([e (in-list (s-begin-exprs x))]) (walk e))]
      [(s-record-new? x)
       (for ([e (in-list (s-record-new-fields x))]) (walk e))]
      [(s-record-pred? x) (walk (s-record-pred-arg x))]
      [(s-record-ref? x) (walk (s-record-ref-arg x))]
      [(s-set-local? x) (walk (s-set-local-rhs x))]
      [(s-set-global? x) (walk (s-set-global-rhs x))]
      [(s-call? x)
       (for ([e (in-list (s-call-args x))]) (walk e))]
      [(s-prim? x)
       (for ([e (in-list (s-prim-args x))]) (walk e))]
      [(s-boundary? x)
       (for ([e (in-list (s-boundary-args x))]) (walk e))]
      [(s-lambda? x) (walk (s-lambda-body x))]
      [(s-case-lambda? x)
       (for ([cl (in-list (s-case-lambda-clauses x))])
         (walk (s-lambda-body cl)))]
      [(s-app? x)
       (walk (s-app-rator x))
       (for ([e (in-list (s-app-args x))]) (walk e))]
      [else (void)]))
  (for ([f (in-list (scheme-module-funs mod))])
    (walk (scheme-fun-body f)))
  (for ([g (in-list (scheme-module-globals mod))])
    (walk (scheme-global-init g)))
  (define raw (reverse entries-rev))
  (define labels
    (for/hash ([ent (in-list raw)] [i (in-naturals)])
      (values (car ent)
              (append (module-path-list path)
                      (list '%const i)))))
  (define entries
    (for/list ([ent (in-list raw)])
      (list (hash-ref labels (car ent)) (cadr ent) (caddr ent))))
  (values entries labels))

;; ---------------------------------------------------------------------------
;; first-class function reference collection

;; Collect every module-function label referenced as a value (`s-fun-ref`) in
;; deterministic source traversal order.  Used by the program pass to decide
;; which provider modules must materialize a cached function closure global.
(define (collect-fun-ref-labels mod)
  (define seen (make-hash))
  (define labels-rev '())
  (define (add! label)
    (unless (hash-has-key? seen label)
      (hash-set! seen label #t)
      (set! labels-rev (cons label labels-rev))))
  (define (walk x)
    (cond
      [(s-fun-ref? x) (add! (s-fun-ref-label x))]
      [(s-const? x) (void)]
      [(s-lit? x) (void)]
      [(s-local? x) (void)]
      [(s-global? x) (void)]
      [(s-prim-ref? x) (void)]
      [(s-if? x)
       (walk (s-if-test x)) (walk (s-if-then x)) (walk (s-if-else x))]
      [(s-begin? x)
       (for ([e (in-list (s-begin-exprs x))]) (walk e))]
      [(s-record-new? x)
       (for ([e (in-list (s-record-new-fields x))]) (walk e))]
      [(s-record-pred? x) (walk (s-record-pred-arg x))]
      [(s-record-ref? x) (walk (s-record-ref-arg x))]
      [(s-set-local? x) (walk (s-set-local-rhs x))]
      [(s-set-global? x) (walk (s-set-global-rhs x))]
      [(s-call? x)
       (for ([e (in-list (s-call-args x))]) (walk e))]
      [(s-prim? x)
       (for ([e (in-list (s-prim-args x))]) (walk e))]
      [(s-boundary? x)
       (for ([e (in-list (s-boundary-args x))]) (walk e))]
      [(s-lambda? x) (walk (s-lambda-body x))]
      [(s-case-lambda? x)
       (for ([cl (in-list (s-case-lambda-clauses x))])
         (walk (s-lambda-body cl)))]
      [(s-app? x)
       (walk (s-app-rator x))
       (for ([e (in-list (s-app-args x))]) (walk e))]
      [else (void)]))
  (for ([f (in-list (scheme-module-funs mod))])
    (walk (scheme-fun-body f)))
  (for ([g (in-list (scheme-module-globals mod))])
    (walk (scheme-global-init g)))
  (reverse labels-rev))

;; ---------------------------------------------------------------------------
;; expression reference

(define (lower-constant-ref! st e)
  (define id (s-const-id e))
  (define label (hash-ref (lstate-constant-labels st) id #f))
  (unless label
    (scheme-fail 'scheme-lower "missing constant global" id (s-const-src e)))
  (emit-global-load! st label "const-value"))

;; ---------------------------------------------------------------------------
;; descriptor materialization

(define (constant-fail msg desc src)
  (scheme-fail 'scheme-lower msg desc src))

(define (validate-bytes bs desc src)
  (unless (and (list? bs)
               (andmap (lambda (b)
                         (and (exact-integer? b) (<= 0 b 255)))
                       bs))
    (constant-fail "invalid bytes constant" desc src)))

(define (lower-constant-value! st desc [src #f])
  (unless (and (pair? desc) (symbol? (car desc)))
    (constant-fail (format "invalid constant descriptor: ~s" desc) desc src))
  (case (car desc)
    [(null)
     (core-i scheme-imm-null)]
    [(boolean)
     (unless (and (= 2 (length desc)) (boolean? (cadr desc)))
       (constant-fail "invalid boolean constant" desc src))
     (core-i (if (cadr desc) scheme-imm-true scheme-imm-false))]
    [(integer)
     (unless (and (= 2 (length desc)) (exact-integer? (cadr desc)))
       (constant-fail "invalid integer constant" desc src))
     (lower-integer-literal! st (cadr desc) src)]
    [(char)
     (unless (and (= 2 (length desc)) (exact-integer? (cadr desc))
                  (<= 0 (cadr desc) #x10ffff))
       (constant-fail "invalid char constant" desc src))
     (core-i (scheme-tag-char (cadr desc)))]
    [(symbol)
     (unless (and (= 2 (length desc)) (string? (cadr desc)))
       (constant-fail "invalid symbol constant" desc src))
     (lower-symbol-value! st (cadr desc))]
    [(string)
     (unless (and (= 2 (length desc)) (string? (cadr desc)))
       (constant-fail "invalid string constant" desc src))
     (lower-string-constant! st (cadr desc))]
    [(bytes)
     (define bs (cdr desc))
     (validate-bytes bs desc src)
     (lower-bytes-constant! st bs)]
    [(vector)
     (define elems (cdr desc))
     (define elem-ops
       (for/list ([e (in-list elems)])
         (lower-constant-value! st e src)))
     (define n (length elem-ops))
     (define obj (alloc-object! st (core-i (+ vector-data-off (* 8 n)))))
     (rt-call! st 'scheme.objects/vector-init 'void
               (list obj
                     (core-i (scheme-tag-fixnum n))
                     (core-i scheme-imm-false))
               '(raw fixnum raw))
     (for ([op (in-list elem-ops)] [i (in-naturals)])
       (rt-call! st 'scheme.objects/vector-set 'void
                 (list obj
                       (core-i (scheme-tag-fixnum i))
                       op)
                 '(raw fixnum raw)))
     obj]
    [(pair)
     (unless (= 3 (length desc))
       (constant-fail "invalid pair constant" desc src))
     (define car-op (lower-constant-value! st (cadr desc) src))
     (define cdr-op (lower-constant-value! st (caddr desc) src))
     (define obj (alloc-object! st (core-i pair-size)))
     (rt-call! st 'scheme.objects/pair-init 'void
               (list obj car-op cdr-op)
               '(raw raw raw))
     obj]
    [else
     (constant-fail "unsupported constant descriptor" desc src)]))
