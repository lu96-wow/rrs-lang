#lang racket/base

;; Pure require/provide spec parsing.
;;
;; Require specs are textual: module paths and imported names come from the
;; source text.  Provide specs keep their identifiers as syntax so that the
;; resolver can use scopes to select the exact local binding.

(provide
 ;; require specs
 (struct-out req-path)
 (struct-out req-rename)
 (struct-out req-prefix)
 (struct-out req-only)
 (struct-out req-except)
 parse-require-spec
 require-spec?
 require-spec-paths
 require-spec-spaces
 require-spec-may-import-macro?
 require-spec-may-import-value/type?
 resolve-require-exports
 resolve-require-macros
 ;; provide specs
 (struct-out provide-name)
 (struct-out provide-all-defined)
 (struct-out provide-all-from)
 (struct-out provide-rename)
 (struct-out provide-prefix)
 (struct-out provide-except)
 parse-provide-form
 parse-provide-spec
 provide-spec?
 ;; name specs
 name-spec-name
 name-spec-space
 name-spec-macro?)

(require racket/list
         racket/match
         "../../common/api.rkt")
;; NB: interface entry shape is (list name space binding-entry).  This module
;; does not depend on the namespace struct.

;; ---------------------------------------------------------------------------
;; name specs

(define (name-spec-name n)
  (cond
    [(symbol? n) n]
    [(and (pair? n) (memq (car n) '(value type macro label)) (symbol? (cadr n)))
     (cadr n)]
    [else (error 'spec "bad name spec: ~a" n)]))

(define (name-spec-space n)
  (cond
    [(symbol? n) #f]
    [(and (pair? n) (memq (car n) '(value type macro label))) (car n)]
    [else (error 'spec "bad name spec: ~a" n)]))

(define (name-spec-macro? n)
  (memq (name-spec-space n) '(#f macro)))

(define (spec-symbol s)
  (cond
    [(symbol? s) s]
    [(and (stx? s) (symbol? (stx-e s))) (stx-e s)]
    [else #f]))

;; ---------------------------------------------------------------------------
;; require specs

(struct req-path (path) #:transparent)
(struct req-rename (path pairs) #:transparent)
(struct req-prefix (prefix inner) #:transparent)
(struct req-only (path names) #:transparent)
(struct req-except (path names) #:transparent)

(define (require-spec? x)
  (or (req-path? x) (req-rename? x) (req-prefix? x)
      (req-only? x) (req-except? x)))

(define (parse-require-spec spec)
  (cond
    [(symbol? spec) (req-path spec)]
    [(pair? spec)
     (case (car spec)
       [(rename-in)
        (match spec
          [(list 'rename-in path pairs ...)
           (req-rename path
                       (for/list ([p (in-list pairs)])
                         (match p
                           [(list old new)
                            (cons (name-spec-name old) (name-spec-name new))]
                           [_ (error 'spec "bad rename-in pair: ~a" p)])))]
          [_ (error 'spec "bad rename-in: ~a" spec)])]
       [(prefix-in)
        (match spec
          [(list 'prefix-in prefix inner)
           (req-prefix (name-spec-name prefix) (parse-require-spec inner))]
          [_ (error 'spec "bad prefix-in: ~a" spec)])]
       [(only-in)
        (match spec
          [(list 'only-in path names ...)
           (req-only path names)]
          [_ (error 'spec "bad only-in: ~a" spec)])]
       [(except-in)
        (match spec
          [(list 'except-in path names ...)
           (req-except path names)]
          [_ (error 'spec "bad except-in: ~a" spec)])]
       [else (error 'spec "bad require spec: ~a" spec)])]
    [else (error 'spec "bad require spec: ~a" spec)]))

(define (require-spec-paths spec)
  (paths-of (if (require-spec? spec) spec (parse-require-spec spec))))

(define (paths-of s)
  (match s
    [(req-path p) (list p)]
    [(req-rename p _) (list p)]
    [(req-prefix _ inner) (paths-of inner)]
    [(req-only p _) (list p)]
    [(req-except p _) (list p)]))

(define (require-spec-spaces spec)
  (spaces-of (if (require-spec? spec) spec (parse-require-spec spec))))

(define all-spaces '(value type macro label))

(define (spaces-of s)
  (match s
    [(req-path _) all-spaces]
    [(req-rename _ _) all-spaces]
    [(req-prefix _ inner) (spaces-of inner)]
    [(req-only _ names)
     (remove-duplicates
      (append*
       (for/list ([n (in-list names)])
         (define sp (name-spec-space n))
         (if sp (list sp) all-spaces))))]
    [(req-except _ _) all-spaces]))

(define (require-spec-may-import-macro? spec)
  (memq 'macro (require-spec-spaces spec)))

(define (require-spec-may-import-value/type? spec)
  (let ([sp (require-spec-spaces spec)])
    (or (memq 'value sp) (memq 'type sp) (memq 'label sp))))

(define (prefix-name prefix name)
  (string->symbol (format "~a~a" prefix name)))

;; entries : (listof (list name space binding-entry))
;; result : (listof (list local-name space binding-entry))
(define (resolve-require-exports spec entries)
  (resolve-export-spec (if (require-spec? spec) spec (parse-require-spec spec)) entries))

(define (resolve-export-spec s entries)
  (define (rename-entry e new-name)
    (list new-name (cadr e) (caddr e)))
  (match s
    [(req-path _)
     entries]
    [(req-rename _ pairs)
     (append*
      (for/list ([pr (in-list pairs)])
        (for/list ([e (in-list entries)]
                   #:when (eq? (car e) (car pr)))
          (rename-entry e (cdr pr)))))]
    [(req-prefix prefix inner)
     (for/list ([e (in-list (resolve-export-spec inner entries))])
       (list (prefix-name prefix (car e)) (cadr e) (caddr e)))]
    [(req-only _ names)
     (append*
      (for/list ([n (in-list names)])
        (define name (name-spec-name n))
        (define wanted (name-spec-space n))
        (for/list ([e (in-list entries)]
                   #:when (and (eq? (car e) name)
                               (or (not wanted) (eq? (cadr e) wanted))))
          e)))]
    [(req-except _ names)
     (define drop (map name-spec-name names))
     (for/list ([e (in-list entries)]
                #:unless (memq (car e) drop))
       e)]))

;; Only macro entries.
(define (resolve-require-macros spec entries)
  (for/list ([e (in-list (resolve-require-exports spec entries))]
             #:when (eq? (cadr e) 'macro))
    (list (car e) 'macro (caddr e))))

;; ---------------------------------------------------------------------------
;; provide specs
;;
;; A provide spec keeps syntax identifiers so that resolution can use scopes.

(struct provide-name (space id) #:transparent)
;; space : #f | 'value | 'type | 'macro | 'label
;; id    : stx identifier | symbol

(struct provide-all-defined () #:transparent)
(struct provide-all-from (paths) #:transparent)
(struct provide-rename (pairs) #:transparent)
;; pairs : (listof (list old-spec new-id))
(struct provide-prefix (prefix specs) #:transparent)
(struct provide-except (inner names) #:transparent)

(define (provide-spec? x)
  (or (provide-name? x) (provide-all-defined? x) (provide-all-from? x)
      (provide-rename? x) (provide-prefix? x) (provide-except? x)))

(define (els s)
  (and (stx? s) (syntax-list-elements s)))

(define (provide-form-specs form)
  (define e (els form))
  (cond
    [(and e (eq? (stx-e (car e)) 'replace))
     (provide-form-specs (cadr e))]
    [(and e (eq? (stx-e (car e)) 'provide))
     (cdr e)]
    [else '()]))

(define (parse-provide-form form)
  (for/list ([s (in-list (provide-form-specs form))])
    (parse-provide-spec s)))

(define (parse-provide-spec spec)
  (define e (els spec))
  (cond
    [(identifier? spec) (provide-name #f spec)]
    [(and e (pair? e))
     (case (stx-e (car e))
       [(value type macro label)
        (unless (and (= 2 (length e)) (identifier? (cadr e)))
          (error 'spec "bad provide name spec: ~a" (stx->datum spec)))
        (provide-name (stx-e (car e)) (cadr e))]
       [(all-defined-out) (provide-all-defined)]
       [(all-from-out)
        (provide-all-from (map stx->datum (cdr e)))]
       [(rename-out)
        (provide-rename
         (for/list ([pr (in-list (cdr e))])
           (define pe (els pr))
           (unless (and pe (= 2 (length pe)) (identifier? (cadr pe)))
             (error 'spec "bad rename-out pair: ~a" (stx->datum pr)))
           (list (parse-provide-spec (car pe)) (cadr pe))))]
       [(prefix-out)
        (unless (>= (length e) 3)
          (error 'spec "bad prefix-out: ~a" (stx->datum spec)))
        (provide-prefix (stx-e (cadr e))
                        (map parse-provide-spec (cddr e)))]
       [(except-out)
        (unless (>= (length e) 2)
          (error 'spec "bad except-out: ~a" (stx->datum spec)))
        (provide-except
         (parse-provide-spec (cadr e))
         (map (lambda (n) (name-spec-name (stx->datum n))) (cddr e)))]
       [else (error 'spec "bad provide spec: ~a" (stx->datum spec))])]
    [else (error 'spec "bad provide spec: ~a" (stx->datum spec))]))
