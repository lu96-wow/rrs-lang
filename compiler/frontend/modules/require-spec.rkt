#lang racket/base
(require "../../types/api.rkt")

;; Require-spec parsing and macro-space resolution (0019).
;;
;; The macro graph only needs macro imports.  Value/type/label imports are
;; recorded for the later language pass and do not contribute here.

(provide (struct-out require-path)
         (struct-out require-rename)
         (struct-out require-prefix)
         (struct-out require-only)
         (struct-out require-except)
         (struct-out require-group)
         parse-require-spec
         require-spec-paths
         require-spec-may-import-macro?
         require-spec-may-import-value/type?
         resolve-require-macros
         resolve-require-exports
         install-macro-imports)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "interface.rkt")

(struct require-path (path) #:transparent)
(struct require-rename (path pairs) #:transparent)
(struct require-prefix (prefix inner) #:transparent)
(struct require-only (path names) #:transparent)
(struct require-except (path names) #:transparent)
(struct require-group (path entries) #:transparent)

(define (err fmt . args)
  (apply error 'require-spec (string-append "require: " fmt) args))

(define (name-spec-name n)
  (cond
    [(symbol? n) n]
    [(and (pair? n) (memq (car n) '(value type macro))) (cadr n)]
    [else (err "bad name-spec: ~a" n)]))

(define (name-spec-macro? n)
  (cond
    [(symbol? n) #t]
    [(and (pair? n) (eq? (car n) 'macro)) #t]
    [(and (pair? n) (memq (car n) '(value type))) #f]
    [else (err "bad name-spec: ~a" n)]))

(define (parse-require-spec spec)
  (cond
    [(symbol? spec) (require-path spec)]
    [(pair? spec)
     (case (car spec)
       [(rename-in)
        (match spec
          [(list 'rename-in path pairs ...)
           (require-rename
            path
            (for/list ([p (in-list pairs)])
              (match p
                [(list old new) (cons (name-spec-name old) (name-spec-name new))]
                [_ (err "bad rename-in pair: ~a" p)])))]
          [_ (err "bad rename-in: ~a" spec)])]
       [(prefix-in)
        (match spec
          [(list 'prefix-in prefix inner)
           (require-prefix (name-spec-name prefix) (parse-require-spec inner))]
          [_ (err "bad prefix-in: ~a" spec)])]
       [(only-in)
        (match spec
          [(list 'only-in path names ...)
           (require-only path names)]
          [_ (err "bad only-in: ~a" spec)])]
       [(except-in)
        (match spec
          [(list 'except-in path names ...)
           (require-except path names)]
          [_ (err "bad except-in: ~a" spec)])]
       [(file) (err "file-based require is not supported: ~a" spec)]
       [else (err "bad require spec: ~a" spec)])]
    [else (err "bad require spec: ~a" spec)]))

(define (require-spec-paths spec)
  (paths-of (parse-require-spec spec)))

(define (paths-of s)
  (match s
    [(require-prefix _ inner) (paths-of inner)]
    [(require-path p) (list p)]
    [(require-rename p _) (list p)]
    [(require-only p _) (list p)]
    [(require-except p _) (list p)]))

(define (require-spec-may-import-macro? spec)
  (may-import-macro? (parse-require-spec spec)))

(define (may-import-macro? s)
  (match s
    [(require-path _) #t]
    [(require-rename _ _) #t]
    [(require-prefix _ inner) (may-import-macro? inner)]
    [(require-only _ names) (for/or ([n (in-list names)]) (name-spec-macro? n))]
    [(require-except _ _) #t]))

(define (prefix-name p n)
  (string->symbol (format "~a~a" p n)))

(define (resolve-require-macros spec macro-exports)
  (resolve-spec (parse-require-spec spec) macro-exports))

(define (resolve-spec s macro-exports)
  (define (all) (for/list ([(n t) (in-hash macro-exports)]) (cons n t)))
  (define (lookup name explicit?)
    (define t (hash-ref macro-exports name #f))
    (cond
      [t t]
      [explicit? (err "~a is not a macro export" name)]
      [else #f]))
  (match s
    [(require-path _) (all)]
    [(require-rename _ pairs)
     (append*
      (for/list ([pr (in-list pairs)])
        (define t (lookup (car pr) #f))
        (if t (list (cons (cdr pr) t)) '())))]
    [(require-prefix prefix inner)
     (for/list ([e (in-list (resolve-spec inner macro-exports))])
       (cons (prefix-name prefix (car e)) (cdr e)))]
    [(require-only _ names)
     (append*
      (for/list ([n (in-list names)])
        (define name (name-spec-name n))
        (define t (lookup name (and (pair? n) (eq? (car n) 'macro))))
        (if t (list (cons name t)) '())))]
    [(require-except _ names)
     (define drop (map name-spec-name names))
     (for/list ([e (in-list (all))] #:unless (memq (car e) drop))
       e)]))

;; entries : (listof (cons local-name transformer))
(define (install-macro-imports entries [override? #f])
  (define h (make-hash))
  (for ([e (in-list entries)])
    (define name (car e))
    (define t (cdr e))
    (define old (hash-ref h name #f))
    (when (and old (not (eq? old t)))
      (err "macro import ~a comes from two different bindings" name))
    (hash-set! h name t))
  h)

;; ---------------------------------------------------------------------------
;; generic space resolution for language declarations

(define (interface-export-entries iface)
  (append
   (for/list ([(n t) (in-hash (module-interface-macro-exports iface))])
     (list n 'macro t))
   (for/list ([(n t) (in-hash (module-interface-value-exports iface))])
     (list n 'value t))
   (for/list ([(n t) (in-hash (module-interface-type-exports iface))])
     (list n 'type t))
   (for/list ([(n t) (in-hash (module-interface-label-exports iface))])
     (list n 'label t))))

(define (entries-named entries name)
  (for/list ([e (in-list entries)] #:when (eq? (car e) name)) e))

(define (require-spec-may-import-value/type? spec)
  (value/type-may? (parse-require-spec spec)))

(define (value/type-may? s)
  (match s
    [(require-path _) #t]
    [(require-rename _ _) #t]
    [(require-prefix _ inner) (value/type-may? inner)]
    [(require-only _ names)
     (for/or ([n (in-list names)])
       (not (and (pair? n) (eq? (car n) 'macro))))]
    [(require-except _ _) #t]))

;; result : (listof (list local-name space payload))
(define (resolve-require-exports spec iface)
  (resolve-export-spec (parse-require-spec spec)
                       (interface-export-entries iface)))

(define (resolve-export-spec s entries)
  (define (rename-entry e new-name)
    (list new-name (cadr e) (caddr e)))
  (match s
    [(require-path _) entries]
    [(require-rename _ pairs)
     (append*
      (for/list ([pr (in-list pairs)])
        (for/list ([e (in-list (entries-named entries (car pr)))])
          (rename-entry e (cdr pr)))))]
    [(require-prefix prefix inner)
     (for/list ([e (in-list (resolve-export-spec inner entries))])
       (list (prefix-name prefix (car e)) (cadr e) (caddr e)))]
    [(require-only _ names)
     (append*
      (for/list ([n (in-list names)])
        (define name (name-spec-name n))
        (define space
          (cond [(and (pair? n) (eq? (car n) 'value)) 'value]
                [(and (pair? n) (eq? (car n) 'type)) 'type]
                [(and (pair? n) (eq? (car n) 'macro)) 'macro]
                [else #f]))
        (define matches (entries-named entries name))
        (define keep
          (if space
              (for/list ([e (in-list matches)] #:when (eq? (cadr e) space)) e)
              matches))
        (keep)))]
    [(require-except _ names)
     (define drop (map name-spec-name names))
     (for/list ([e (in-list entries)] #:unless (memq (car e) drop)) e)]))
