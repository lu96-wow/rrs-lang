#lang racket/base

;; Scheme declare pass: macro-module -> scheme-declarations.
;;
;; Module level names form a letrec environment: every function/global binding
;; is installed before RHS bodies are parsed.  Functions are recognized from
;; `(#%define-values (name) (lambda (arg ...) body ...))`; remaining
;; `#%define-values` become constant module globals.

(provide declare-scheme-module
         scheme-declarations-entry
         scheme-declarations-fun)

(require racket/list
         racket/string
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../macro/model.rkt"
         "datum.rkt"
         "names.rkt"
         "errors.rkt")

(define (syntax-src s)
  (and (stx? s) (stx-srcloc s)))

(define (form-datum f)
  (if (stx? f) (stx->datum f) f))

(define (reserved-name? id)
  (and (identifier? id)
       (string-prefix? (symbol->string (stx-e id)) "#%")))

;; Flatten top-level `begin` and unwrap `(replace form)` for declaration scan.
(define (flatten-top-forms forms)
  (append*
   (for/list ([f (in-list forms)])
     (define es (syntax-list-elements f))
     (cond
       [(and es (eq? (stx-e (car es)) 'begin))
        (flatten-top-forms (cdr es))]
       [(and es (eq? (stx-e (car es)) 'replace) (= (length es) 2))
        (flatten-top-forms (list (cadr es)))]
       [else (list f)]))))

(define (lambda-info rhs)
  ;; Returns (list arity formals-syntax) if rhs is a direct lambda, else #f.
  (define es (syntax-list-elements rhs))
  (cond
    [(and es (eq? (stx-e (car es)) 'lambda) (>= (length es) 3))
     (define fs (syntax-list-elements (cadr es)))
     (and fs (andmap identifier? fs)
          (list (length fs) fs))]
    [else #f]))

(define (collect-provide-names forms)
  (define out-rev '())
  (define (add! n) (set! out-rev (cons n out-rev)))
  (define (walk-spec s)
    (define es (syntax-list-elements s))
    (cond
      [(identifier? s) (add! (stx-e s))]
      [(and es (pair? es))
       (case (stx-e (car es))
         [(rename-out)
          (for ([pr (in-list (cdr es))])
            (define pe (syntax-list-elements pr))
            (when (and pe (= 2 (length pe)) (identifier? (cadr pe)))
              (add! (stx-e (cadr pe)))))]
         [(prefix-out except-out)
          (for ([x (in-list (cddr es))]) (walk-spec x))]
         [(only-in)
          (for ([x (in-list (cddr es))]) (walk-spec x))]
         [else (void)])]
      [else (void)]))
  (for ([f (in-list forms)])
    (define es (syntax-list-elements f))
    (when (and es (eq? (stx-e (car es)) 'provide))
      (for ([spec (in-list (cdr es))]) (walk-spec spec))))
  (reverse out-rev))

(define (declare-scheme-module macro-module
                               #:imports [imports '()]
                               #:scope-world [scope-world (make-scope-world)])
  (with-scheme-diagnostics
   (lambda ()
     (define path (macro-module-path macro-module))
     (define raw-forms (macro-module-syntax macro-module))
     (define forms (flatten-top-forms raw-forms))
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
       (hash-set! seen name #t)
       (set! defined-order-rev (cons name defined-order-rev))
       (define hn (make-module-hname 'value path phase-runtime name name))
       (add-binding! scope-world (stx-scopes name-id) 'value name
                     (make-binding 'variable payload hn)
                     phase-runtime #f))

     (for ([f (in-list forms)])
       (define es (syntax-list-elements f))
       (cond
         [(and es (memq (stx-e (car es)) '(require provide replace)))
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
                       (format "unsupported module-level form: ~a" (form-datum f))
                       (form-datum f) (syntax-src f))]))
     (define provided (collect-provide-names forms))
     (define exports (if (null? provided) (reverse defined-order-rev) provided))
     (values
      (make-scheme-declarations path
                                (reverse funs-rev)
                                (reverse globals-rev)
                                exports
                                imports)
      '()))))

(define (scheme-declarations-fun decls name)
  (findf (lambda (d) (eq? (scheme-fun-decl-name d) name))
         (scheme-declarations-funs decls)))

;; Entry function: `main` when defined, otherwise the first function.
(define (scheme-declarations-entry decls)
  (define funs (scheme-declarations-funs decls))
  (define f (or (findf (lambda (d) (eq? (scheme-fun-decl-name d) 'main)) funs)
                (and (pair? funs) (car funs))))
  (and f (make-s-entry (scheme-fun-decl-key f) (scheme-fun-decl-label f))))
