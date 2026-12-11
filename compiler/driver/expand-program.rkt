#lang racket/base

;; expand-program: discover the macro dependency graph while expanding (0019).
;;
;; There is no static "build graph then expand" step.  A module is expanded
;; on demand when a require is encountered.  Macro imports are installed into
;; the importer's module scope before expansion continues.
;;
;; Value/type/label imports are recorded but do not force expansion here; they
;; will be ordered by the language consumers' runtime graph later.

(provide (struct-out program-expansion)
         expand-program
         default-language-preludes)

(require racket/list
         racket/match
         "../syntax/api.rkt"
         "../modules/api.rkt"
         "../lang/rt/prelude.rkt")

(struct program-expansion
  (order interfaces expansions modules protocol)
  #:transparent)

(define (module-path form)
  (define els (syntax-list-elements form))
  (unless (and els (>= (length els) 4))
    (error 'modules "bad module form: ~a" (stx->datum form)))
  (define p (stx->datum (cadr els)))
  (unless (symbol? p)
    (error 'modules "module path must be a symbol: ~a" p))
  p)

(define (module-lang form)
  (define els (syntax-list-elements form))
  (define l (stx->datum (caddr els)))
  (unless (symbol? l)
    (error 'modules "module language must be a symbol: ~a" l))
  l)

;; Language preludes are data, not expander callbacks.  The common expander
;; installs the table for a module's language in a scope outside the module
;; scope, so module definitions can still shadow a prelude name.
(define default-language-preludes
  (hash 'rt rt-prelude-macros))

(define (expand-program forms
                        #:language-preludes [language-preludes default-language-preludes])
  (define modules (make-hash))
  (define source-order '())
  (for ([form (in-list forms)])
    (define p (module-path form))
    (when (hash-has-key? modules p)
      (error 'modules "duplicate module path: ~a" p))
    (hash-set! modules p form)
    (set! source-order (append source-order (list p))))

  (define states (make-hash))       ; path -> unstarted | expanding | expanded
  (define interfaces (make-hash))   ; path -> module-interface
  (define expansions (make-hash))   ; path -> module-expansion
  (define order-rev '())
  (define stack '())

  (define (state p) (hash-ref states p 'unstarted))

  (define (handle-require! importer req-form override?)
    (define els (syntax-list-elements req-form))
    (unless (and els (eq? (stx-e (car els)) 'require))
      (error 'modules "expected a require form, got ~a" (stx->datum req-form)))
    (define entries
      (append*
       (for/list ([spec-syn (in-list (cdr els))])
         (define spec (stx->datum spec-syn))
         (define paths (require-spec-paths spec))
         (append*
          (for/list ([dep (in-list paths)])
            (unless (hash-has-key? modules dep)
              (error 'modules "module ~a requires unknown module ~a" importer dep))
            (cond
              [(require-spec-may-import-macro? spec)
               (define iface (expand-one! dep))
               (resolve-require-macros spec (module-interface-macro-exports iface))]
              [else
               ;; Value/type-only require: no macro edge and no expansion yet.
               '()]))))))
    (install-macro-imports entries override?))

  (define (expand-one! path)
    (case (state path)
      [(expanded) (hash-ref interfaces path)]
      [(expanding)
       (error 'modules "macro require cycle: ~a"
              (reverse (cons path stack)))]
      [else
       (hash-set! states path 'expanding)
       (set! stack (cons path stack))
       (define form (hash-ref modules path))
       (define prelude
         (hash-ref language-preludes (module-lang form) (hash)))
       (define exp
         (expand-module form
                        (lambda (req-form override?)
                          (handle-require! path req-form override?))
                        #:prelude-macros prelude))
       (define macro-exports
         (resolve-provide-macros (module-expansion-provides exp)
                                 (module-expansion-local-macros exp)
                                 (module-expansion-imported-macros exp)))
       (define iface
         (make-module-interface path
                                (module-expansion-lang exp)
                                macro-exports
                                (module-expansion-requires exp)
                                (module-expansion-provides exp)
                                (module-expansion-protocol exp)))
       (hash-set! expansions path exp)
       (hash-set! interfaces path iface)
       (hash-set! states path 'expanded)
       (set! stack (cdr stack))
       (set! order-rev (cons path order-rev))
       iface]))

  ;; Expand all source roots.  Macro edges may pull in providers early.
  (for ([p (in-list source-order)])
    (expand-one! p))

  ;; A value-only require may have skipped a provider; expand any remaining
  ;; module now, in source order, so every module has streams.
  (for ([p (in-list source-order)])
    (expand-one! p))

  (define order (reverse order-rev))
  (define protocol
    (make-link-protocol
     (append* (for/list ([p (in-list order)])
                (protocol-from-expansion (hash-ref expansions p))))))
  (program-expansion order interfaces expansions modules protocol))
