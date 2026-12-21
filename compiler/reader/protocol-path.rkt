#lang racket/base

;; Protocol-form path normalization at the reader boundary.
;;
;; Rewrites file-path strings and path-like symbols in require/provide forms
;; into canonical module-path syntax and records absolute dependencies.

(provide resolve-protocol-form)

(require racket/list
         racket/path
         racket/string
         "../common/api.rkt"
         "../common/diagnostics.rkt"
         "syntax.rkt")

(define (string-form-bytes s)
  (define els (syntax-list-elements s))
  (and els
       (eq? (syntax-head-symbol s) string-head)
       (let ([bs (for/list ([e (in-list (cdr els))]) (stx-e e))])
         (and (andmap exact-integer? bs)
              (andmap (lambda (b) (<= 0 b 255)) bs)
              bs))))

(define (path-like-symbol? sym)
  (define str (symbol->string sym))
  (or (string-contains? str "/")
      (string-suffix? str ".rt")
      (string-suffix? str ".scm")))

(define (path-string-of-node node)
  (define bs (string-form-bytes node))
  (cond
    [bs (bytes->string/utf-8 (apply bytes bs))]
    [(and (stx? node) (symbol? (stx-e node))
          (path-like-symbol? (stx-e node)))
     (symbol->string (stx-e node))]
    [else #f]))

(define (rebuild-form form elems)
  (syntax-list-rebuild elems
                        (stx-srcloc form)
                        (stx-scopes form)
                        (stx-props form)))

(define (path-syntax mp node)
  (datum->syntax/context node (module-path->datum mp)))

(define (record-dependency! box mp)
  (unless (for/or ([old (in-list (unbox box))]) (module-path=? old mp))
    (set-box! box (append (unbox box) (list mp)))))

(define (resolve-filesystem-path source-dir raw)
  (define p (string->path raw))
  (unless (or (absolute-path? p) source-dir)
    (raise-diagnostics!
     (list (make-diagnostic* 'module 'require
                             "relative path needs an absolute source module path"
                             #f raw #f))))
  (define abs (if (absolute-path? p) p (build-path source-dir p)))
  (file-path->module-path (simplify-path abs #f)))

(define (resolve-relative-module-path source-dir mp)
  (if (or (module-path-absolute? mp) (not source-dir))
      mp
      (file-path->module-path
       (apply build-path source-dir
              (map (lambda (c) (string->path (symbol->string c)))
                   (module-path-components mp))))))

(define (resolve-path-node node source-dir deps-box who [record? #t])
  (define raw (path-string-of-node node))
  (cond
    [raw
     (define mp (resolve-filesystem-path source-dir raw))
     (when record? (record-dependency! deps-box mp))
     (path-syntax mp node)]
    [else
     (define d (stx->datum node))
     (cond
       [(module-path? d)
        (define mp0 d)
        (define mp (resolve-relative-module-path source-dir mp0))
        (when (and record? (module-path-absolute? mp))
          (record-dependency! deps-box mp))
        (path-syntax mp node)]
       [(or (symbol? d) (and (list? d) (andmap symbol? d) (pair? d)))
        (define mp0 (datum->module-path d))
        (define mp (resolve-relative-module-path source-dir mp0))
        (when (and record? (module-path-absolute? mp))
          (record-dependency! deps-box mp))
        (path-syntax mp node)]
       [else node])]))

;; ---------------------------------------------------------------------------
;; require specs

(define (rewrite-require-spec spec source-dir deps-box)
  (define els (syntax-list-elements spec))
  (define head (and els (identifier? (car els)) (stx-e (car els))))
  (case head
    [(rename-in only-in except-in)
     (if (and els (>= (length els) 2))
         (rebuild-form
          spec
          (cons (car els)
                (cons (resolve-path-node (cadr els) source-dir deps-box 'require)
                      (cddr els))))
         spec)]
    [(prefix-in)
     (if (and els (= (length els) 3))
         (rebuild-form
          spec
          (list (car els)
                (cadr els)
                (rewrite-require-spec (caddr els) source-dir deps-box)))
         spec)]
    [(for-phase)
     (if (and els (>= (length els) 3))
         (rebuild-form
          spec
          (cons (car els)
                (cons (cadr els)
                      (for/list ([s (in-list (cddr els))])
                        (rewrite-require-spec s source-dir deps-box)))))
         spec)]
    [(for-syntax)
     (if els
         (rebuild-form
          spec
          (cons (car els)
                (for/list ([s (in-list (cdr els))])
                  (rewrite-require-spec s source-dir deps-box))))
         spec)]
    [else (resolve-path-node spec source-dir deps-box 'require)]))

(define (rewrite-require-form form source-dir deps-box)
  (define els (syntax-list-elements form))
  (if (and els (identifier? (car els)) (eq? (stx-e (car els)) 'require))
      (rebuild-form
       form
       (cons (car els)
             (for/list ([s (in-list (cdr els))])
               (rewrite-require-spec s source-dir deps-box))))
      form))

;; ---------------------------------------------------------------------------
;; provide specs

(define (rewrite-provide-spec spec source-dir deps-box)
  (define els (syntax-list-elements spec))
  (define head (and els (identifier? (car els)) (stx-e (car els))))
  (case head
    [(all-from-out)
     (if els
         (rebuild-form
          spec
          (cons (car els)
                (for/list ([p (in-list (cdr els))])
                  (resolve-path-node p source-dir deps-box 'provide #f))))
         spec)]
    [(rename-out)
     (if els
         (rebuild-form
          spec
          (cons (car els)
                (for/list ([pr (in-list (cdr els))])
                  (define pe (syntax-list-elements pr))
                  (if (and pe (= (length pe) 2))
                      (rebuild-form pr
                                    (list (rewrite-provide-spec
                                           (car pe) source-dir deps-box)
                                          (cadr pe)))
                      pr))))
         spec)]
    [(prefix-out)
     (if (and els (>= (length els) 3))
         (rebuild-form
          spec
          (cons (car els)
                (cons (cadr els)
                      (for/list ([s (in-list (cddr els))])
                        (rewrite-provide-spec s source-dir deps-box)))))
         spec)]
    [(except-out)
     (if (and els (>= (length els) 2))
         (rebuild-form
          spec
          (cons (car els)
                (cons (rewrite-provide-spec (cadr els) source-dir deps-box)
                      (cddr els))))
         spec)]
    [(for-phase)
     (if (and els (>= (length els) 3))
         (rebuild-form
          spec
          (cons (car els)
                (cons (cadr els)
                      (for/list ([s (in-list (cddr els))])
                        (rewrite-provide-spec s source-dir deps-box)))))
         spec)]
    [(for-syntax)
     (if els
         (rebuild-form
          spec
          (cons (car els)
                (for/list ([s (in-list (cdr els))])
                  (rewrite-provide-spec s source-dir deps-box))))
         spec)]
    [else spec]))

(define (rewrite-provide-form form source-dir deps-box)
  (define els (syntax-list-elements form))
  (if (and els (identifier? (car els)) (eq? (stx-e (car els)) 'provide))
      (rebuild-form
       form
       (cons (car els)
             (for/list ([s (in-list (cdr els))])
               (rewrite-provide-spec s source-dir deps-box))))
      form))

(define (resolve-protocol-form form source-dir)
  (define deps-box (box '()))
  (define form*
    (case (and (stx? form) (syntax-head-symbol form))
      [(require) (rewrite-require-form form source-dir deps-box)]
      [(provide) (rewrite-provide-form form source-dir deps-box)]
      [else form]))
  (values form* (unbox deps-box)))
