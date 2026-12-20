#lang racket/base

;; rt provide projection and entry-function discovery.

(provide resolve-provides
         module-entry-function)

(require racket/list
         "../../compiler/common/api.rkt"
         "../../compiler/common/module-spec.rkt"
         "../../compiler/macro/model.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../errors.rkt")

;; ---------------------------------------------------------------------------
;; provide resolution

(define (resolve-provides provide-forms fun-by-key global-decls type-entries
                          import-bindings [macro-module #f])
  ;; Deterministic local declaration list for all-defined-out: functions sorted
  ;; by label, then globals, then types.
  (define fun-defs
    (for/list ([rec (in-list (sort (hash-values fun-by-key)
                                   string<?
                                   #:key (lambda (r) (format "~s" (cadr r)))))]
               #:when (list? rec)
               #:when (>= (length rec) 9))
      (list (caddr rec) 'value (car rec))))
  (define global-defs
    (for/list ([g (in-list global-decls)])
      (list (key-name-of-global g) 'value (global-decl-key g))))
  (define type-defs
    (for/list ([e (in-list type-entries)])
      (list (cadr e) 'type (caddr e))))
  (define defs (append fun-defs global-defs type-defs))

  ;; Imported bindings may be re-exported by name or all-from-out.
  ;; entry shape: (local-name space key payload [source-path export-name]).
  (define import-origin
    (for/list ([imp (in-list import-bindings)])
      (list (car imp) (cadr imp) (caddr imp)
            (and (>= (length imp) 5) (list-ref imp 4))
            (and (>= (length imp) 6) (list-ref imp 5)))))
  (define import-defs
    (for/list ([imp (in-list import-origin)])
      (list (car imp) (cadr imp) (caddr imp))))

  (define local-by-name (make-hash))
  (for ([d (in-list defs)])
    (hash-set! local-by-name (cons (cadr d) (car d)) d))
  (define import-by-name (make-hash))
  (for ([d (in-list import-defs)])
    (hash-set! import-by-name (cons (cadr d) (car d)) d))

  (define (lookup-local space name)
    (hash-ref local-by-name (cons space name) #f))
  (define (lookup-local-bare name)
    (filter (lambda (d) (eq? (car d) name)) defs))
  (define (lookup-imported space name)
    (if space
        (hash-ref import-by-name (cons space name) #f)
        #f))
  (define (lookup-imported-bare name)
    (filter (lambda (d) (and (eq? (car d) name)
                             (memq (cadr d) '(value type label))))
            import-defs))

  (define (export-for-def export-name space key)
    (make-export-decl export-name space key))

  ;; Bare provide names may also name a macro owned by the macro frontend
  ;; (for example compile-time constants defined with define-syntax and
  ;; expanded to literals).  The macro projection exports those; rt declare
  ;; must not report them as missing value exports.
  (define (macro-visible? name)
    (and macro-module
         (let ([bindings (macro-module-bindings macro-module)]
               [exports
                (macro-interface-exports (macro-module-interface macro-module))])
           (or (ormap (lambda (b)
                        (and (eq? (macro-binding-name b) name)
                             (eq? (macro-binding-kind b) 'transformer)
                             (phase=? (macro-binding-phase b) phase-runtime)))
                      bindings)
               (ormap (lambda (e)
                        (and (eq? (macro-export-name e) name)
                             (phase=? (macro-export-phase e) phase-runtime)))
                      exports)))))

  (define (expand-provide-name name space [src #f])
    (cond
      [(and space (not (memq space '(value type label))))
       ;; Explicit macro/other-space selectors are owned by other projections.
       '()]
      [(eq? space 'value)
       (define d (or (lookup-local 'value name)
                     (lookup-imported 'value name)))
       (if d
           (list (export-for-def name 'value (caddr d)))
           (rt-fail 'rt-declare (format "undefined value export: ~a" name)
                    name src))]
      [(eq? space 'type)
       (define d (or (lookup-local 'type name)
                     (lookup-imported 'type name)))
       (if d
           (list (export-for-def name 'type (caddr d)))
           (rt-fail 'rt-declare (format "undefined type export: ~a" name)
                    name src))]
      [else
       (define ds (append (lookup-local-bare name)
                          (filter (lambda (d)
                                    (memq (cadr d) '(value type label)))
                                  (lookup-imported-bare name))))
       (cond
         [(pair? ds)
          (for/list ([d (in-list ds)])
            (export-for-def name (cadr d) (caddr d)))]
         [(macro-visible? name) '()]
         [else
          (rt-fail 'rt-declare (format "undefined export: ~a" name)
                   name src)])]))
  (define (resolve-spec spec)
    (cond
      [(provide-name? spec)
       (define id (provide-name-id spec))
       (define name (if (stx? id) (stx->datum id) id))
       (expand-provide-name name (provide-name-space spec)
                            (and (stx? id) (syntax-src id)))]
      [(provide-all-defined? spec)
       (for/list ([d (in-list defs)])
         (make-export-decl (car d) (cadr d) (caddr d)))]
      [(provide-all-from? spec)
       (define wanted (provide-all-from-paths spec))
       (define (wanted-source? p)
         (or (null? wanted)
             (ormap (lambda (x) (equal? x p)) wanted)))
       (for/list ([imp (in-list import-origin)]
                  #:when (and (wanted-source? (list-ref imp 3))
                              (memq (cadr imp) '(value type label))))
         (make-export-decl (car imp) (cadr imp) (caddr imp)))]
      [(provide-rename? spec)
       (append*
        (for/list ([pr (in-list (provide-rename-pairs spec))])
          (define new-id (cadr pr))
          (define new-name (stx->datum new-id))
          (define old-spec (car pr))
          (define old-exports
            (cond
              [(provide-name? old-spec)
               (define id (provide-name-id old-spec))
               (define n (if (stx? id) (stx->datum id) id))
               (expand-provide-name n (provide-name-space old-spec)
                                    (and (stx? id) (syntax-src id)))]
              [else (resolve-spec old-spec)]))
          (for/list ([e (in-list old-exports)])
            (make-export-decl new-name (export-decl-space e) (export-decl-key e)))))]
      [(provide-prefix? spec)
       (define p (symbol->string (provide-prefix-prefix spec)))
       (for/list ([e (in-list (append* (map resolve-spec (provide-prefix-specs spec))))])
         (make-export-decl
          (string->symbol (string-append p (symbol->string (export-decl-name e))))
          (export-decl-space e) (export-decl-key e)))]
      [(provide-except? spec)
       (define inner (resolve-spec (provide-except-inner spec)))
       (define drop
         (map (lambda (n)
                (cons (name-spec-space n) (name-spec-name n)))
              (provide-except-names spec)))
       (filter (lambda (e)
                 (not (for/or ([d (in-list drop)])
                        (and (eq? (cdr d) (export-decl-name e))
                             (or (not (car d))
                                 (eq? (car d) (export-decl-space e)))))))
               inner)]
      [(provide-for-phase? spec)
       (if (phase=? (provide-for-phase-phase spec) phase-runtime)
           (append* (map resolve-spec (provide-for-phase-specs spec)))
           '())]
      [else '()]))
  (append*
   (for/list ([pf (in-list provide-forms)])
     (append*
      (for/list ([spec (in-list (parse-provide-form pf))])
        (resolve-spec spec))))))

(define (key-name-of-global g)
  (define k (global-decl-key g))
  (cond
    [(and (pair? k) (eq? (car k) 'module-ref)) (list-ref k 3)]
    [(symbol? k) k]
    [else (last k)]))

;; The entry function is the first function declaration of the entry module.
(define (module-entry-function decls entry-module)
  (and entry-module
       (entry-module? entry-module)
       (equal? (entry-module-path entry-module) (rt-declarations-path decls))
       (let* ([imported-keys
               (for/list ([im (in-list (rt-declarations-imports decls))])
                 (import-decl-key im))]
              [local-funs
               (filter (lambda (fd)
                         (not (member (fun-decl-key fd) imported-keys)))
                       (rt-declarations-funs decls))])
         (and (pair? local-funs)
              (let ([fd (car local-funs)])
                (make-entry-function (fun-decl-key fd)
                                     (fun-decl-label fd)))))))
