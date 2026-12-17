#lang racket/base

;; Scheme closure analysis.
;;
;; Runs on the parsed raw AST before lowering and computes:
;;   - free local keys of every real closure lambda;
;;   - closure lambda labels + free-key order (deterministic source order);
;;   - `boxed?` = captured by a closure AND mutated by set!.
;;
;; Immediate lambda applications (let / beta redex) are inlined by lowering
;; and therefore do not allocate closure objects or get their own code label.
;; Nested lambdas inside their bodies are still scanned normally.

(provide closure-context?
         analyze-scheme-closures
         closure-boxed?
         closure-lambda-info
         closure-entries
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
(struct lambda-entry (node info) #:transparent)
(struct closure-context (boxed-keys lambda-table lambda-entries) #:transparent)

;; ---------------------------------------------------------------------------
;; free local keys (first-occurrence order, deterministic)

(define (lambda-free-keys lam)
  (define bound (map scheme-formal-key (s-lambda-formals lam)))
  (define result '())
  (define (add-free! key bound*)
    (unless (or (member key bound*)
                (member key result))
      (set! result (append result (list key)))))
  (define (walk x bound*)
    (cond
      [(s-lit? x) (void)]
      [(s-local? x)
       (add-free! (s-local-key x) bound*)]
      [(s-set-local? x)
       (add-free! (s-set-local-key x) bound*)
       (walk (s-set-local-rhs x) bound*)]
      [(s-global? x) (void)]
      [(s-prim-ref? x) (void)]
      [(s-if? x)
       (walk (s-if-test x) bound*)
       (walk (s-if-then x) bound*)
       (walk (s-if-else x) bound*)]
      [(s-begin? x)
       (for ([e (in-list (s-begin-exprs x))]) (walk e bound*))]
      [(s-set-global? x)
       (walk (s-set-global-rhs x) bound*)]
      [(s-call? x)
       (for ([e (in-list (s-call-args x))]) (walk e bound*))]
      [(s-prim? x)
       (for ([e (in-list (s-prim-args x))]) (walk e bound*))]
      [(s-boundary? x)
       (for ([e (in-list (s-boundary-args x))]) (walk e bound*))]
      [(s-lambda? x)
       (define inner-bound
         (append (map scheme-formal-key (s-lambda-formals x)) bound*))
       (walk (s-lambda-body x) inner-bound)]
      [(s-app? x)
       (walk (s-app-rator x) bound*)
       (for ([e (in-list (s-app-args x))]) (walk e bound*))]
      [else (void)]))
  (walk (s-lambda-body lam) bound)
  result)

;; ---------------------------------------------------------------------------
;; module-wide capture/mutation analysis

(define (analyze-scheme-closures mod)
  (define mutated (make-hash))
  (define captured (make-hash))
  (define lambda-table (make-hasheq))
  (define entries-rev '())
  (define lambda-counter 0)

  (define (next-lambda-info! owner-label node)
    (define free-keys (lambda-free-keys node))
    (for ([key (in-list free-keys)])
      (hash-set! captured key #t))
    (define id lambda-counter)
    (set! lambda-counter (add1 lambda-counter))
    (define label (append owner-label (list 'lambda id)))
    (define info (lambda-info label free-keys))
    (hash-set! lambda-table node info)
    (set! entries-rev (cons (lambda-entry node info) entries-rev))
    info)

  ;; closure-context? is #t for ordinary expression lambdas and #f for the
  ;; immediate beta lambda in operator position of an application.
  (define (scan! e owner-label closure-context?)
    (cond
      [(s-lambda? e)
       (when closure-context?
         (next-lambda-info! owner-label e))
       (scan! (s-lambda-body e) owner-label #t)]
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
       (scan! rator owner-label (not (s-lambda? rator)))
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

  (closure-context boxed-keys lambda-table (reverse entries-rev)))

(define (closure-boxed? ctx key)
  (hash-has-key? (closure-context-boxed-keys ctx) key))

(define (closure-lambda-info ctx node)
  (hash-ref (closure-context-lambda-table ctx) node #f))

(define (closure-entries ctx)
  (closure-context-lambda-entries ctx))
