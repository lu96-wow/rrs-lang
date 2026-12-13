#lang racket/base

;; Program expansion: discover the macro dependency graph while expanding.
;;
;; A module is expanded on demand when a macro require is encountered.  The
;; resulting program is pure module data plus a typed dependency graph; macro
;; transformer procedures live in a side table.

(provide expand-program
         program-expand-order
         program-runtime-order
         program-module
         program-order)

(require racket/list
         racket/match
         "../common/api.rkt"
         "model.rkt"
         "spec.rkt"
         "expand.rkt")

(define (module-form-path form)
  (define els (syntax-list-elements form))
  (unless (and els (>= (length els) 4))
    (error 'modules "bad module form: ~a" (stx->datum form)))
  (define p (stx->datum (cadr els)))
  (unless (symbol? p)
    (error 'modules "module path must be a symbol: ~a" p))
  p)

(define (module-form-lang form)
  (define els (syntax-list-elements form))
  (define l (stx->datum (caddr els)))
  (unless (symbol? l)
    (error 'modules "module language must be a symbol: ~a" l))
  l)

(define default-language-preludes (hash))

(define (expand-program forms
                        #:language-preludes [language-preludes default-language-preludes])
  (define module-forms (make-hash))
  (define source-order '())
  (for ([form (in-list forms)])
    (define p (module-form-path form))
    (when (hash-has-key? module-forms p)
      (error 'modules "duplicate module path: ~a" p))
    (hash-set! module-forms p form)
    (set! source-order (append source-order (list p))))

  (define states (make-hash))
  (define expanded (make-hash))
  (define macro-impls (make-hash))
  (define graph graph-empty)
  (define order-rev '())
  (define stack '())

  (define (state p) (hash-ref states p 'unstarted))

  (define (macro-entries mod)
    (for/list ([(name entry) (in-hash (namespace-macro (module-exports mod)))])
      (list name 'macro entry)))

  (define (handle-require! importer req-form override?)
    (define origin (if (stx-property req-form 'origin) 'macro 'source))
    (define datas (stx->datum req-form))
    (unless (and (pair? datas) (eq? (car datas) 'require))
      (error 'modules "expected a require form: ~a" datas))
    (define imports (make-hash))
    (for ([spec-datum (in-list (cdr datas))])
      (define spec (parse-require-spec spec-datum))
      (define paths (require-spec-paths spec))
      (define spaces (require-spec-spaces spec))
      (for ([dep (in-list paths)])
        (unless (hash-has-key? module-forms dep)
          (error 'modules "module ~a requires unknown module ~a" importer dep))
        (define dep-mod
          (if (memq 'macro spaces)
              (expand-one! dep)
              (begin
                (when (eq? (state dep) 'unstarted)
                  (void))
                #f)))
        (when (and dep-mod (memq 'macro spaces))
          (define entries* (macro-entries dep-mod))
          (for ([entry (in-list (resolve-require-macros spec entries*))])
            (match-define (list local-name _space binding-entry) entry)
            (define hn (binding-entry-id binding-entry))
            (define transformer
              (hash-ref macro-impls hn
                        (lambda ()
                          (error 'modules
                                 "macro ~a from ~a has no implementation"
                                 (binding-entry-name binding-entry) dep))))
            (hash-set! imports local-name (list hn transformer dep))))
        (set! graph
              (graph-add-edge graph importer dep spaces
                              (list (import-request spec paths spaces origin override?))
                              origin))))
    imports)

  (define (expand-one! path)
    (case (state path)
      [(expanded) (hash-ref expanded path)]
      [(expanding)
       (error 'modules "macro require cycle: ~a"
              (reverse (cons path stack)))]
      [else
       (hash-set! states path 'expanding)
       (set! stack (cons path stack))
       (define form (hash-ref module-forms path))
       (define lang (module-form-lang form))
       (define prelude (hash-ref language-preludes lang (hash)))
       (define mod
         (expand-module form
                        (lambda (req-form override?)
                          (handle-require! path req-form override?))
                        #:prelude-macros prelude
                        #:macro-impls macro-impls))
       (hash-set! expanded path mod)
       (hash-set! states path 'expanded)
       (set! stack (cdr stack))
       (set! order-rev (cons path order-rev))
       mod]))

  (for ([p (in-list source-order)]) (expand-one! p))
  ;; A value/type-only require may have skipped a provider; expand leftovers.
  (for ([p (in-list source-order)]) (expand-one! p))

  (define modules
    (for/hash ([p (in-list source-order)])
      (values p (hash-ref expanded p))))
  (define layout-module
    (for/first ([p (in-list source-order)]
                #:when (eq? (module-lang (hash-ref expanded p)) 'layout))
      p))

  (program source-order modules graph macro-impls layout-module))

(define (program-module program path)
  (hash-ref (program-modules program) path #f))

(define (program-order program #:kinds [kinds '(macro value type label protocol)])
  (graph-order (program-graph program)
               (program-source-order program)
               #:kinds kinds))

(define (program-expand-order program)
  (program-order program #:kinds '(macro)))

(define (program-runtime-order program)
  (program-order program #:kinds '(value type label)))
