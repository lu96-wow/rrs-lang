#lang racket/base

;; require spec 的解析与解析（12 §5.1、§5.3）
;;
;;   <module-path>
;;   (rename-in <path> [old new] ...)
;;   (prefix-in <prefix> <require-spec>)
;;   (only-in <path> <name-spec> ...)
;;   (except-in <path> <name-spec> ...)
;;
;; 解析结果是 tagged union；每种 kind 只带自己有效的字段。
;; 解析后是一列 `(local-name . entry)`，entry 仍是**提供者的原始**
;; `(cons 'variable var-binding)` / `(cons 'procedure fun-info)`（MO4：导入是别名）。

(provide (struct-out require-path)
         (struct-out require-rename)
         (struct-out require-prefix)
         (struct-out require-only)
         (struct-out require-except)
         (struct-out require-group)
         parse-require-spec
         require-spec-paths
         resolve-require-spec
         install-imports)

(require racket/list
         racket/match
         "signature.rkt")

;; 一个 require spec 的合法形态。
(struct require-path (path) #:transparent)
(struct require-rename (path pairs) #:transparent)       ; pairs : (listof (cons old new))
(struct require-prefix (prefix inner) #:transparent)     ; inner : require-spec
(struct require-only (path names) #:transparent)         ; names : (listof symbol)
(struct require-except (path names) #:transparent)

;; 一个已解析的导入组：来自哪个 module path，以及本地名 -> 提供者 entry。
(struct require-group (path entries) #:transparent)

(define (err fmt . args) (apply error 'modules (string-append "modules: " fmt) args))

(define (name-spec-name n)
  (cond
    [(symbol? n) n]
    [(and (pair? n) (memq (car n) '(value type macro))) (cadr n)]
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
                [(list old new) (cons (name-spec-name old) new)]
                [_ (err "bad rename-in pair: ~a" p)])))]
          [_ (err "bad rename-in: ~a" spec)])]
       [(prefix-in)
        (match spec
          [(list 'prefix-in prefix inner)
           (unless (symbol? prefix) (err "prefix-in: prefix must be a symbol: ~a" prefix))
           (require-prefix prefix (parse-require-spec inner))]
          [_ (err "bad prefix-in: ~a" spec)])]
       [(only-in)
        (match spec
          [(list 'only-in path names ...)
           (require-only path (map name-spec-name names))]
          [_ (err "bad only-in: ~a" spec)])]
       [(except-in)
        (match spec
          [(list 'except-in path names ...)
           (require-except path (map name-spec-name names))]
          [_ (err "bad except-in: ~a" spec)])]
       [(file) (err "v1 slice: file-based require is not supported: ~a" spec)]
       [else (err "bad require spec: ~a" spec)])]
    [else (err "bad require spec: ~a" spec)]))

;; 依赖图只需要路径。
(define (require-spec-paths spec) (paths-of (parse-require-spec spec)))

(define (paths-of s)
  (match s
    [(require-prefix _ inner) (paths-of inner)]
    [(require-path p) (list p)]
    [(require-rename p _) (list p)]
    [(require-only p _) (list p)]
    [(require-except p _) (list p)]))

(define (prefix-name p n) (string->symbol (format "~a~a" p n)))

;; sigs : hash path -> module-signature
(define (resolve-require-spec spec sigs)
  (resolve-spec (parse-require-spec spec) sigs))

(define (resolve-spec s sigs)
  (define (sig-of p)
    (hash-ref sigs p (lambda () (err "missing signature for ~a" p))))
  (define (exports-of p) (signature-export-list (sig-of p)))
  (match s
    [(require-path p) (exports-of p)]
    [(require-rename p pairs)
     (define base (exports-of p))
     (for ([pr (in-list pairs)])
       (unless (assq (car pr) base)
         (err "rename-in: ~a is not exported by ~a" (car pr) p)))
     (for/list ([e (in-list base)])
       (define pr (assq (car e) pairs))
       (cons (if pr (cdr pr) (car e)) (cdr e)))]
    [(require-prefix prefix inner)
     (for/list ([e (in-list (resolve-spec inner sigs))])
       (cons (prefix-name prefix (car e)) (cdr e)))]
    [(require-only p names)
     (define base (exports-of p))
     (for/list ([n (in-list names)])
       (define e (assq n base))
       (unless e (err "only-in: ~a is not exported by ~a" n p))
       e)]
    [(require-except p names)
     (define base (exports-of p))
     (for ([n (in-list names)])
       (unless (assq n base)
         (err "except-in: ~a is not exported by ~a" n p)))
     (filter (lambda (e) (not (memq (car e) names))) base)]))

;; groups : (listof require-group)
;; 合并若干已解析的导入；同一本地名来自不同 module symbol ⇒ 错误（MO6）
(define (install-imports groups)
  (define h (make-hash))
  (define origin (make-hash))
  (for ([g (in-list groups)])
    (define src (require-group-path g))
    (for ([e (in-list (require-group-entries g))])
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
