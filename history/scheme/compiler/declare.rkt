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
         "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/diagnostic.rkt"
         "../../rt/compiler/macro/model.rkt"
         "../../rt/compiler/core/link-contract.rkt"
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
                               #:scope-world [scope-world (make-scope-world)]
                               #:type-code-start [type-code-start 32])
  (with-scheme-diagnostics
   (lambda ()
     (define path (macro-module-path macro-module))
     (define raw-forms (macro-module-syntax macro-module))
     (define form-entries (effective-scheme-forms raw-forms))
     (define module-scope (macro-module-scope macro-module))
     (define next-type-code (box type-code-start))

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
                 (not (and (eq? (scheme-import-decl-space imp) 'value)
                           (memq (scheme-import-decl-local imp)
                                 replaced-local-names))))
               import-decls))

     (define import-table (make-hash)) ; (space . name) -> import decl
     (for ([imp (in-list imports*)])
       (define name (scheme-import-decl-local imp))
       (define space (scheme-import-decl-space imp))
       (define key (scheme-import-decl-key imp))
       (define kind (scheme-import-decl-kind imp))
       (define label (scheme-import-decl-label imp))
       (define source-path (scheme-import-decl-source-path imp))
       (define export-name (scheme-import-decl-export-name imp))
       (hash-set! import-table (cons space name) imp)
       (define payload
         (case kind
           [(fun) (make-scheme-fun-binding key label)]
           [(boundary)
            (unless (link-label? label)
              (scheme-fail 'scheme-declare
                           "bad boundary import entry symbol"
                           imp #f))
            (make-scheme-boundary-binding key label)]
           [(global) (make-scheme-global-binding key label)]
           [(type)
            (unless (and (eq? space 'type)
                         (list? label)
                         (= 3 (length label))
                         (eq? (car label) 'record-type))
              (scheme-fail 'scheme-declare
                           "bad imported type binding"
                           imp #f))
            (make-scheme-record-binding key (cadr label) (caddr label))]
           [else
            (scheme-fail 'scheme-declare
                         (format "unknown import kind: ~a" kind)
                         imp #f)]))
       (define hn (make-module-hname space source-path phase-runtime
                                     export-name export-name))
       (add-binding! scope-world module-scope space name
                     (make-binding 'variable payload hn)
                     phase-runtime #f))

     (define seen (make-hash)) ; (space . name) -> #t
     (define funs-rev '())
     (define globals-rev '())
     (define types-rev '())
     (define defined-order-rev '())

     (define (install! space name-id name payload [fields #f])
       (when (reserved-name? name-id)
         (scheme-fail 'scheme-declare
                      (format "reserved #% identifier cannot be bound: ~a" name)
                      (form-datum name-id) (syntax-src name-id)))
       (define skey (cons space name))
       (when (hash-has-key? seen skey)
         (scheme-fail 'scheme-declare
                      (format "duplicate module definition: ~a" name)
                      (form-datum name-id) (syntax-src name-id)))
       (when (hash-has-key? import-table skey)
         (scheme-fail 'scheme-declare
                      (format "import conflicts with local definition: ~a" name)
                      (form-datum name-id) (syntax-src name-id)))
       (hash-set! seen skey #t)
       (define entry (if fields
                         (list name space (scheme-module-key path name) fields)
                         (list name space (scheme-module-key path name))))
       (set! defined-order-rev (cons entry defined-order-rev))
       (define hn (make-module-hname space path phase-runtime name name))
       (add-binding! scope-world (stx-scopes name-id) space name
                     (make-binding 'variable payload hn)
                     phase-runtime #f))

     (define (synthetic-id name name-id)
       (stx name (stx-scopes name-id) (stx-srcloc name-id)
            (stx-props name-id)))

     (define (record-generated-funs name fields)
       (append
        (list (list name (length fields)))
        (list (list (string->symbol (string-append (symbol->string name) "?"))
                    1))
        (for/list ([f (in-list fields)])
          (list (string->symbol
                 (string-append (symbol->string name) "-"
                                (symbol->string f)))
                1))))

     ;; ---------------------------------------------------------------------
     ;; module-level declaration handlers

     (define (declare-define-struct! f es)
       (unless (= (length es) 3)
         (scheme-fail 'scheme-declare
                      "malformed #%define-struct" (form-datum f) (syntax-src f)))
       (define name-id (cadr es))
       (unless (identifier? name-id)
         (scheme-fail 'scheme-declare
                      "define-struct name must be an identifier"
                      (form-datum f) (syntax-src f)))
       (define fields-el (syntax-list-elements (caddr es)))
       (unless (and fields-el (andmap identifier? fields-el))
         (scheme-fail 'scheme-declare
                      "define-struct fields must be an identifier list"
                      (form-datum f) (syntax-src f)))
       (define fields (map stx-e fields-el))
       (when (not (= (length fields) (length (remove-duplicates fields))))
         (scheme-fail 'scheme-declare
                      "define-struct field names must be distinct"
                      (form-datum f) (syntax-src f)))
       (define name (stx-e name-id))
       (define type-code (unbox next-type-code))
       (set-box! next-type-code (add1 type-code))
       (define type-key (scheme-module-key path name))
       (install! 'type name-id name
                 (make-scheme-record-binding type-key type-code fields)
                 fields)
       (for ([g (in-list (record-generated-funs name fields))])
         (define gname (car g))
         (define arity (cadr g))
         (define gkey (scheme-module-key path gname))
         (define glabel (scheme-fun-label-for path gname))
         (define gid (synthetic-id gname name-id))
         (install! 'value gid gname
                   (make-scheme-fun-binding gkey glabel))
         (set! funs-rev
               (cons (make-scheme-fun-decl gkey gname glabel arity)
                     funs-rev)))
       (set! types-rev
             (cons (make-scheme-record-decl type-key name type-code fields)
                   types-rev)))

     (define (declare-define-values! f es)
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
          (install! 'value name-id name (make-scheme-fun-binding key label))
          (set! funs-rev
                (cons (make-scheme-fun-decl key name label arity) funs-rev))]
         [else
          (install! 'value name-id name (make-scheme-global-binding key label))
          (set! globals-rev
                (cons (make-scheme-global-decl key name label) globals-rev))]))

     ;; ---------------------------------------------------------------------
     ;; module body in source order

     (for ([entry (in-list form-entries)])
       (define f (car entry))
       (define es (syntax-list-elements f))
       (cond
         [(and es (memq (stx-e (car es)) '(require provide)))
          (void)]
         [(and es (eq? (stx-e (car es)) '#%define-struct))
          (declare-define-struct! f es)]
         [(and es (eq? (stx-e (car es)) '#%define-values))
          (declare-define-values! f es)]
         [else
          ;; Module-body expressions are evaluated for effect during module
          ;; initialization; they introduce no binding.  Parse/lower handle
          ;; them in source order via a hidden global cell.
          (void)]))

     (define-values (exports provide-diags)
       (project-scheme-provides macro-module
                                (reverse defined-order-rev)
                                imports*))
     (values
      (make-scheme-declarations path
                                (reverse funs-rev)
                                (reverse globals-rev)
                                exports
                                imports*
                                (reverse types-rev))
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
