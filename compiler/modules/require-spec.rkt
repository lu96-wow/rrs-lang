#lang racket/base

;; require spec 的解析与解析（12 §5.1、§5.3）
;;
;;   <module-path>
;;   (rename-in <path> [old new] ...)
;;   (prefix-in <prefix> <require-spec>)
;;   (only-in <path> <name-spec> ...)
;;   (except-in <path> <name-spec> ...)
;;
;; 结果是一列 `(local-name . entry)`，其中 entry 仍然是**提供者的原始**
;; `(cons 'variable var-binding)` / `(cons 'procedure fun-info)`（MO4：导入是别名）。

(provide (struct-out require-spec)
         parse-require-spec
         require-spec-paths
         resolve-require-spec
         install-imports)

(require racket/list
         racket/match
         "signature.rkt")

;; AST
(struct require-spec (kind path pairs names prefix inner) #:transparent)
;; kind : 'path | 'rename | 'prefix | 'only | 'except
;; path : symbol
;; pairs: (listof (cons old new))
;; names: (listof name-spec)
;; prefix : symbol
;; inner : require-spec（仅 'prefix）

(define (err fmt . args) (apply error 'modules (string-append "modules: " fmt) args))

(define (name-spec-name n)
  (cond
    [(symbol? n) n]
    [(and (pair? n) (memq (car n) '(value type macro))) (cadr n)]
    [else (err "bad name-spec: ~a" n)]))

(define (parse-require-spec spec)
  (cond
    [(symbol? spec) (require-spec 'path spec '() '() #f #f)]
    [(pair? spec)
     (case (car spec)
       [(rename-in)
        (match spec
          [(list 'rename-in path pairs ...)
           (require-spec 'rename path
                         (for/list ([p pairs])
                           (match p
                             [(list old new) (cons (name-spec-name old) new)]
                             [_ (err "bad rename-in pair: ~a" p)]))
                         '() #f #f)]
          [_ (err "bad rename-in: ~a" spec)])]
       [(prefix-in)
        (match spec
          [(list 'prefix-in prefix inner)
           (unless (symbol? prefix) (err "prefix-in: prefix must be a symbol: ~a" prefix))
           (require-spec 'prefix #f '() '() prefix (parse-require-spec inner))]
          [_ (err "bad prefix-in: ~a" spec)])]
       [(only-in)
        (match spec
          [(list 'only-in path names ...)
           (require-spec 'only path '() (map name-spec-name names) #f #f)]
          [_ (err "bad only-in: ~a" spec)])]
       [(except-in)
        (match spec
          [(list 'except-in path names ...)
           (require-spec 'except path '() (map name-spec-name names) #f #f)]
          [_ (err "bad except-in: ~a" spec)])]
       [(file) (err "v1 slice: file-based require is not supported: ~a" spec)]
       [else (err "bad require spec: ~a" spec)])]
    [else (err "bad require spec: ~a" spec)]))

;; 依赖图只需要路径
(define (require-spec-paths spec) (paths-of (parse-require-spec spec)))
(define (paths-of s)
  (case (require-spec-kind s)
    [(prefix) (paths-of (require-spec-inner s))]
    [else (list (require-spec-path s))]))

(define (prefix-name p n) (string->symbol (format "~a~a" p n)))

;; sigs : hash path -> module-signature
(define (resolve-require-spec spec sigs)
  (resolve-spec (parse-require-spec spec) sigs))

(define (resolve-spec s sigs)
  (define (sig-of p)
    (hash-ref sigs p (lambda () (err "missing signature for ~a" p))))
  (define (exports-of p)
    (for/list ([(name entry) (in-hash (module-signature-exports (sig-of p)))])
      (cons name entry)))
  (case (require-spec-kind s)
    [(path) (exports-of (require-spec-path s))]
    [(rename)
     (define base (exports-of (require-spec-path s)))
     (for ([pr (in-list (require-spec-pairs s))])
       (unless (assq (car pr) base)
         (err "rename-in: ~a is not exported by ~a" (car pr) (require-spec-path s))))
     (for/list ([e (in-list base)])
       (define pr (assq (car e) (require-spec-pairs s)))
       (cons (if pr (cdr pr) (car e)) (cdr e)))]
    [(prefix)
     (for/list ([e (in-list (resolve-spec (require-spec-inner s) sigs))])
       (cons (prefix-name (require-spec-prefix s) (car e)) (cdr e)))]
    [(only)
     (define base (exports-of (require-spec-path s)))
     (for/list ([n (in-list (require-spec-names s))])
       (define e (assq n base))
       (unless e (err "only-in: ~a is not exported by ~a" n (require-spec-path s)))
       e)]
    [(except)
     (define base (exports-of (require-spec-path s)))
     (for ([n (in-list (require-spec-names s))])
       (unless (assq n base)
         (err "except-in: ~a is not exported by ~a" n (require-spec-path s))))
     (filter (lambda (e) (not (memq (car e) (require-spec-names s)))) base)]))

;; 合并若干已解析的导入；同一本地名来自不同 module symbol ⇒ 错误（MO6）
;; groups : (listof (cons source-path (listof (local . entry))))
(define (install-imports groups)
  (define h (make-hash))
  (define origin (make-hash))
  (for ([g (in-list groups)])
    (define src (car g))
    (for ([e (in-list (cdr g))])
      (define name (car e))
      (define entry (cdr e))
      (cond
        [(hash-has-key? h name)
         (unless (equal? (hash-ref h name) entry)
           (err "import name ~a comes from two different bindings (~a and ~a); use rename-in"
                name (hash-ref origin name) src))]
        [else
         (hash-set! h name entry)
         (hash-set! origin name src)])))
  h)
