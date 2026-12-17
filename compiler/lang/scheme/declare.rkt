#lang racket/base

;; Scheme declare pass: macro-module -> scheme-declarations.
;;
;; Module level names form a letrec environment: imported value bindings and
;; every local function/global binding are installed before RHS bodies are
;; parsed.  Functions are recognized from
;; `(#%define-values (name) (lambda (arg ...) body ...))`; remaining
;; `#%define-values` become constant module globals.
;;
;; Multi-module support: `#:imports` is a `scheme-imports` bundle projected
;; from provider declarations (functions/globals/re-exports).  Provide forms
;; are resolved with the shared module protocol (`scheme/provides.rkt`).

(provide declare-scheme-module
         scheme-declarations-entry
         scheme-declarations-fun)

(require racket/list
         racket/string
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "forms.rkt"
         "names.rkt"
         "errors.rkt"
         "provides.rkt")

(define (syntax-src s)
  (and (stx? s) (stx-srcloc s)))

(define (form-datum f)
  (if (stx? f) (stx->datum f) f))

(define (reserved-name? id)
  (and (identifier? id)
       (string-prefix? (symbol->string (stx-e id)) "#%")))

(define (lambda-info rhs)
  ;; Returns (list arity formals-syntax) if rhs is a direct lambda, else #f.
  (define es (syntax-list-elements rhs))
  (cond
    [(and es (eq? (stx-e (car es)) 'lambda) (>= (length es) 3))
     (define fs (syntax-list-elements (cadr es)))
     (and fs (andmap identifier? fs)
          (list (length fs) fs))]
    [else #f]))

(define (declare-scheme-module macro-module
                               #:imports [imports '()]
                               #:scope-world [scope-world (make-scope-world)])
  (with-scheme-diagnostics
   (lambda ()
     (define path (macro-module-path macro-module))
     (define raw-forms (macro-module-syntax macro-module))
     (define form-entries (effective-scheme-forms raw-forms))
     (define module-scope (macro-module-scope macro-module))

     (define bundle? (scheme-imports? imports))
     (define import-decls
       (if bundle? (scheme-imports-bindings imports) imports))

     ;; A local `(replace (#%define-values (x) ...))` supersedes an import of
     ;; the same name.  Drop that import before installing bindings.
     (define replaced-local-names
       (filter values
               (for/list ([ent (in-list form-entries)])
                 (and (cadr ent)
                      (define-values-name (car ent))))))
     (define imports*
       (filter (lambda (imp)
                 (not (memq (scheme-import-decl-local imp)
                            replaced-local-names)))
               import-decls))

     (define import-table (make-hash))
     (for ([imp (in-list imports*)])
       (define name (scheme-import-decl-local imp))
       (define space (scheme-import-decl-space imp))
       (define key (scheme-import-decl-key imp))
       (define kind (scheme-import-decl-kind imp))
       (define label (scheme-import-decl-label imp))
       (define source-path (scheme-import-decl-source-path imp))
       (define export-name (scheme-import-decl-export-name imp))
       (hash-set! import-table name imp)
       (define payload
         (case kind
           [(fun) (make-scheme-fun-binding key label)]
           [(global) (make-scheme-global-binding key label)]
           [else
            (scheme-fail 'scheme-declare
                         (format "unknown import kind: ~a" kind)
                         imp #f)]))
       (define hn (make-module-hname 'value source-path phase-runtime
                                     export-name export-name))
       (add-binding! scope-world module-scope space name
                     (make-binding 'variable payload hn)
                     phase-runtime #f))

     (define seen (make-hash))
     (define funs-rev '())
     (define globals-rev '())
     (define defined-order-rev '())

     (define (install! name-id name payload)
       (when (reserved-name? name-id)
         (scheme-fail 'scheme-declare
                      (format "reserved #% identifier cannot be bound: ~a" name)
                      (form-datum name-id) (syntax-src name-id)))
       (when (hash-has-key? seen name)
         (scheme-fail 'scheme-declare
                      (format "duplicate module definition: ~a" name)
                      (form-datum name-id) (syntax-src name-id)))
       (when (hash-has-key? import-table name)
         (scheme-fail 'scheme-declare
                      (format "import conflicts with local definition: ~a" name)
                      (form-datum name-id) (syntax-src name-id)))
       (hash-set! seen name #t)
       (set! defined-order-rev (cons (list name 'value
                                           (scheme-module-key path name))
                                     defined-order-rev))
       (define hn (make-module-hname 'value path phase-runtime name name))
       (add-binding! scope-world (stx-scopes name-id) 'value name
                     (make-binding 'variable payload hn)
                     phase-runtime #f))

     (for ([entry (in-list form-entries)])
       (define f (car entry))
       (define es (syntax-list-elements f))
       (cond
         [(and es (memq (stx-e (car es)) '(require provide)))
          (void)]
         [(and es (eq? (stx-e (car es)) '#%define-values))
          (unless (= (length es) 3)
            (scheme-fail 'scheme-declare
                         "malformed #%define-values" (form-datum f) (syntax-src f)))
          (define ids (syntax-list-elements (cadr es)))
          (unless (and ids (= (length ids) 1) (identifier? (car ids)))
            (scheme-fail 'scheme-declare
                         "v1 supports one name per #%define-values"
                         (form-datum f) (syntax-src f)))
          (define name-id (car ids))
          (define name (stx-e name-id))
          (define rhs (caddr es))
          (define key (scheme-module-key path name))
          (define label (scheme-fun-label-for path name))
          (define lf (lambda-info rhs))
          (cond
            [lf
             (define arity (car lf))
             (install! name-id name (make-scheme-fun-binding key label))
             (set! funs-rev
                   (cons (make-scheme-fun-decl key name label arity) funs-rev))]
            [else
             (install! name-id name (make-scheme-global-binding key label))
             (set! globals-rev
                   (cons (make-scheme-global-decl key name label) globals-rev))])]
         [else
          (scheme-fail 'scheme-declare
                       (format "unsupported module-level form: ~a: ~a"
                               (stx-e (car es)) (form-datum f))
                       (form-datum f) (syntax-src f))]))

     (define-values (exports provide-diags)
       (project-scheme-provides macro-module
                                (reverse defined-order-rev)
                                imports*))
     (values
      (make-scheme-declarations path
                                (reverse funs-rev)
                                (reverse globals-rev)
                                exports
                                imports*)
      provide-diags))))

(define (scheme-declarations-fun decls name)
  (findf (lambda (d) (eq? (scheme-fun-decl-name d) name))
         (scheme-declarations-funs decls)))

;; Entry function: `main` when defined, otherwise the first function.
(define (scheme-declarations-entry decls)
  (define funs (scheme-declarations-funs decls))
  (define f (or (findf (lambda (d) (eq? (scheme-fun-decl-name d) 'main)) funs)
                (and (pair? funs) (car funs))))
  (and f (make-s-entry (scheme-fun-decl-key f) (scheme-fun-decl-label f))))
