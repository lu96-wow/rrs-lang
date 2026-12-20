#lang racket/base

;; Scheme closure analysis.
;;
;; Runs on the parsed raw AST before lowering and computes:
;;   - free local keys of every real closure lambda / case-lambda;
;;   - closure lambda labels + free-key order (deterministic source order);
;;   - `boxed?` = captured by a closure AND mutated by set!.
;;
;; Immediate lambda applications (let / beta redex) are inlined by lowering
;; and therefore do not allocate closure objects or get their own code label.
;; Nested lambdas inside their bodies are still scanned normally.
;;
;; A `case-lambda` is one closure object.  Its free-key set is the union of
;; all clause free-key sets in source clause order; every clause function gets
;; the same hidden env parameters so dynamic app's env copy loop can reuse one
;; closure layout.

(provide closure-context?
         analyze-scheme-closures
         closure-boxed?
         closure-mutated?
         closure-lambda-info
         closure-case-lambda-info
         closure-entries
         closure-case-entries
         case-lambda-info?
         case-lambda-info-label
         case-lambda-info-free-keys
         case-lambda-info-clauses
         case-clause-info?
         case-clause-info-node
         case-clause-info-label
         case-clause-info-arity
         case-clause-info-rest?
         case-clause-info-index
         case-lambda-entry?
         case-lambda-entry-node
         case-lambda-entry-info
         lambda-free-keys
         lambda-info?
         lambda-info-label
         lambda-info-free-keys
         lambda-entry?
         lambda-entry-node
         lambda-entry-info)

(require racket/list
         "datum.rkt"
         "names.rkt")

(struct lambda-info (label free-keys) #:transparent)
(struct case-clause-info (node label arity rest? index) #:transparent)
(struct case-lambda-info (label free-keys clauses) #:transparent)
(struct lambda-entry (node info) #:transparent)
(struct case-lambda-entry (node info) #:transparent)
(struct closure-context (boxed-keys mutated-keys lambda-table case-table
                         lambda-entries case-entries)
  #:transparent)

;; ---------------------------------------------------------------------------
;; free local keys (first-occurrence order, deterministic)

(define (lambda-bound-keys lam)
  (append (map scheme-formal-key (s-lambda-formals lam))
          (let ([rf (s-lambda-rest-formal lam)])
            (if rf (list (scheme-formal-key rf)) '()))))

;; Compute free local keys for a list of (bound-keys . expr) roots.  A nested
;; lambda/case-lambda extends the bound set for its own clauses only; free
;; keys it needs are also needed by the enclosing expression.
(define (compute-free-keys roots)
  (define result '())
  (define (add-free! key bound*)
    (unless (or (member key bound*)
                (member key result))
      (set! result (append result (list key)))))
  (define (walk x bound*)
    (cond
      [(s-lit? x) (void)]
      [(s-const? x) (void)]
      [(s-local? x)
       (add-free! (s-local-key x) bound*)]
      [(s-set-local? x)
       (add-free! (s-set-local-key x) bound*)
       (walk (s-set-local-rhs x) bound*)]
      [(s-global? x) (void)]
      [(s-fun-ref? x) (void)]
      [(s-prim-ref? x) (void)]
      [(s-if? x)
       (walk (s-if-test x) bound*)
       (walk (s-if-then x) bound*)
       (walk (s-if-else x) bound*)]
      [(s-begin? x)
       (for ([e (in-list (s-begin-exprs x))]) (walk e bound*))]
      [(s-record-new? x)
       (for ([e (in-list (s-record-new-fields x))]) (walk e bound*))]
      [(s-record-pred? x) (walk (s-record-pred-arg x) bound*)]
      [(s-record-ref? x) (walk (s-record-ref-arg x) bound*)]
      [(s-set-global? x)
       (walk (s-set-global-rhs x) bound*)]
      [(s-call? x)
       (for ([e (in-list (s-call-args x))]) (walk e bound*))]
      [(s-prim? x)
       (for ([e (in-list (s-prim-args x))]) (walk e bound*))]
      [(s-boundary? x)
       (for ([e (in-list (s-boundary-args x))]) (walk e bound*))]
      [(s-lambda? x)
       (define inner-bound (append (lambda-bound-keys x) bound*))
       (walk (s-lambda-body x) inner-bound)]
      [(s-case-lambda? x)
       (for ([cl (in-list (s-case-lambda-clauses x))])
         (define inner-bound (append (lambda-bound-keys cl) bound*))
         (walk (s-lambda-body cl) inner-bound))]
      [(s-app? x)
       (walk (s-app-rator x) bound*)
       (for ([e (in-list (s-app-args x))]) (walk e bound*))]
      [else (void)]))
  (for ([root (in-list roots)])
    (walk (cdr root) (car root)))
  result)

(define (lambda-free-keys lam)
  (compute-free-keys
   (list (cons (lambda-bound-keys lam) (s-lambda-body lam)))))

(define (case-lambda-free-keys node)
  (compute-free-keys
   (for/list ([cl (in-list (s-case-lambda-clauses node))])
     (cons (lambda-bound-keys cl) (s-lambda-body cl)))))

;; ---------------------------------------------------------------------------
;; module-wide capture/mutation analysis

(define (analyze-scheme-closures mod)
  (define mutated (make-hash))
  (define captured (make-hash))
  (define lambda-table (make-hasheq))
  (define case-table (make-hasheq))
  (define entries-rev '())
  (define case-entries-rev '())
  (define lambda-counter 0)

  (define (fresh-closure-label! owner-label)
    (define id lambda-counter)
    (set! lambda-counter (add1 lambda-counter))
    (append owner-label (list 'lambda id)))

  (define (next-lambda-info! owner-label node)
    (define free-keys (lambda-free-keys node))
    (for ([key (in-list free-keys)])
      (hash-set! captured key #t))
    (define label (fresh-closure-label! owner-label))
    (define info (lambda-info label free-keys))
    (hash-set! lambda-table node info)
    (set! entries-rev (cons (lambda-entry node info) entries-rev))
    info)

  (define (next-case-lambda-info! owner-label node)
    (define free-keys (case-lambda-free-keys node))
    (for ([key (in-list free-keys)])
      (hash-set! captured key #t))
    (define label (fresh-closure-label! owner-label))
    (define clauses
      (for/list ([cl (in-list (s-case-lambda-clauses node))]
                 [i (in-naturals)])
        (define cl-label (append label (list 'case-clause i)))
        (case-clause-info cl cl-label
                          (length (s-lambda-formals cl))
                          (and (s-lambda-rest-formal cl) #t)
                          i)))
    (define info (case-lambda-info label free-keys clauses))
    (hash-set! case-table node info)
    (set! case-entries-rev
          (cons (case-lambda-entry node info) case-entries-rev))
    info)

  ;; closure-context? is #t for ordinary expression lambdas and #f for the
  ;; immediate beta lambda in operator position of an application.
  (define (scan! e owner-label closure-context?)
    (cond
      [(s-const? e) (void)]
      [(s-lambda? e)
       (when closure-context?
         (next-lambda-info! owner-label e))
       (scan! (s-lambda-body e) owner-label #t)]
      [(s-case-lambda? e)
       ;; case-lambda is never beta-reduced by the current lowerer, so it is
       ;; always a real closure entry.
       (define info (next-case-lambda-info! owner-label e))
       (for ([cl (in-list (case-lambda-info-clauses info))])
         (scan! (s-lambda-body (case-clause-info-node cl))
                (case-clause-info-label cl) #t))]
      [(s-set-local? e)
       (hash-set! mutated (s-set-local-key e) #t)
       (scan! (s-set-local-rhs e) owner-label #t)]
      [(s-if? e)
       (scan! (s-if-test e) owner-label #t)
       (scan! (s-if-then e) owner-label #t)
       (scan! (s-if-else e) owner-label #t)]
      [(s-begin? e)
       (for ([x (in-list (s-begin-exprs e))])
         (scan! x owner-label #t))]
      [(s-record-new? e)
       (for ([x (in-list (s-record-new-fields e))])
         (scan! x owner-label #t))]
      [(s-record-pred? e)
       (scan! (s-record-pred-arg e) owner-label #t)]
      [(s-record-ref? e)
       (scan! (s-record-ref-arg e) owner-label #t)]
      [(s-set-global? e)
       (scan! (s-set-global-rhs e) owner-label #t)]
      [(s-call? e)
       (for ([x (in-list (s-call-args e))])
         (scan! x owner-label #t))]
      [(s-prim? e)
       (for ([x (in-list (s-prim-args e))])
         (scan! x owner-label #t))]
      [(s-boundary? e)
       (for ([x (in-list (s-boundary-args e))])
         (scan! x owner-label #t))]
      [(s-app? e)
       (define rator (s-app-rator e))
       (define immediate-lambda?
         (and (s-lambda? rator)
              (not (s-lambda-rest-formal rator))))
       (scan! rator owner-label (not immediate-lambda?))
       (for ([x (in-list (s-app-args e))])
         (scan! x owner-label #t))]
      [else (void)]))

  (for ([f (in-list (scheme-module-funs mod))])
    (scan! (scheme-fun-body f) (scheme-fun-label f) #t))

  ;; Module global initializers are lowered into the synthetic module init
  ;; function.  Lambdas inside initializer expressions belong to that function
  ;; and get deterministic labels under its owner label.
  (define init-label (scheme-module-init-label (scheme-module-path mod)))
  (for ([g (in-list (scheme-module-globals mod))])
    (scan! (scheme-global-init g) init-label #t))

  (define boxed-keys (make-hash))
  (for ([(key _v) (in-hash captured)])
    (when (hash-has-key? mutated key)
      (hash-set! boxed-keys key #t)))

  (closure-context boxed-keys mutated lambda-table case-table
                   (reverse entries-rev) (reverse case-entries-rev)))

(define (closure-boxed? ctx key)
  (hash-has-key? (closure-context-boxed-keys ctx) key))

;; True when a local key is the target of any `set!`.  Immediate lambda
;; application uses this to avoid aliasing a formal with an outer slot when
;; either side can be mutated.
(define (closure-mutated? ctx key)
  (hash-has-key? (closure-context-mutated-keys ctx) key))

(define (closure-lambda-info ctx node)
  (hash-ref (closure-context-lambda-table ctx) node #f))

(define (closure-case-lambda-info ctx node)
  (hash-ref (closure-context-case-table ctx) node #f))

(define (closure-entries ctx)
  (closure-context-lambda-entries ctx))

(define (closure-case-entries ctx)
  (closure-context-case-entries ctx))
