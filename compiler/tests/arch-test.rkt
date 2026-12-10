#lang racket/base

;; 架构测试（14 §1 P4）：扫 require 的相对路径，检查层间依赖 DAG。
;;
;; 层 = compiler/ 下的一级目录。规则：
;;   common   ← 无
;;   syntax   ← common
;;   scheme   ← common syntax
;;   rt       ← common
;;   bir      ← common rt scheme
;;   backend  ← common bir            （阶段 2 之前有一条已知债务）
;;   modules  ← common syntax
;;   layout ← common syntax
;;   driver   ← 任意
;;
;; 另外：backend 是唯一允许 require riscv-compiler 的层。

(require rackunit
         racket/list
         racket/string
         racket/path
         racket/runtime-path
         racket/file)

(define-runtime-path here ".")
(define compiler-root (simplify-path (path->complete-path (build-path here ".."))))

(define layers '(common syntax scheme rt asm bir vasm backend modules layout driver))

(define allowed
  (hash 'common '()
        'syntax '(common)
        'scheme '(common syntax)
        'rt '(common)
        'asm '(common)
        'bir '(common rt scheme)
        'vasm '(common bir)
        'backend '(common bir vasm layout)
        'modules '(common syntax rt scheme)
        'layout '(common)
        'driver layers))

;; 阶段 2（14 §6）之前的已知债务：backend 还需要 rt/model.rkt 里的
;; frame/slot/type 辅助。拆分后这里应当清空。
(define debt '())

(define (norm p) (simplify-path (path->complete-path p)))

(define (layer-of path)
  (define r (find-relative-path compiler-root (norm path)))
  (define parts (explode-path r))
  (and (pair? parts)
       (let ([l (path->string (car parts))])
         (and (memq (string->symbol l) layers) (string->symbol l)))))

(define (relative-requires file)
  (define s (file->string file))
  (define ms (regexp-match* #rx"\"([^\"]+\\.rkt)\"" s #:match-select cadr))
  (for/list ([m (in-list ms)]
             #:when (and (not (string-prefix? m "/"))
                         (not (string-prefix? m "riscv-compiler"))))
    m))

(define (all-rkt dir)
  (append*
   (for/list ([p (in-directory dir)])
     (if (and (file-exists? p) (equal? (path-get-extension p) #".rkt")) (list p) '()))))

(define (inside-tests? p)
  (for/or ([part (in-list (explode-path (find-relative-path compiler-root (norm p))))])
    (equal? (path->string part) "tests")))

(define violations '())
(define internal-cross '0)

(for* ([layer (in-list layers)]
       [file (in-list (all-rkt (build-path compiler-root (symbol->string layer))))]
       #:unless (inside-tests? file))
  (for ([rel (in-list (relative-requires file))])
    (define target (norm (build-path (path-only file) rel)))
    (define tl (layer-of target))
    (when (and tl (not (eq? tl layer)))
      (define allowed? (memq tl (hash-ref allowed layer)))
      (unless (or allowed?
                  (for/or ([d (in-list debt)])
                    (and (eq? (car d) layer) (eq? (cadr d) tl)
                         (equal? (path->string (file-name-from-path target)) (caddr d)))))
        (set! violations (cons (list (find-relative-path compiler-root (norm file))
                                     '-> (find-relative-path compiler-root (norm target)))
                               violations)))
      ;; 跨层 require 是否走对方 api.rkt（阶段 2 起逐步收紧）
      (unless (equal? (file-name-from-path target) (string->path "api.rkt"))
        (set! internal-cross (add1 internal-cross))))))

(check-equal? violations '() "层间依赖违反 14 §1 P4")

;; 明确的关键方向（防回归）
(define (layer-depends-on? layer targets)
  (for*/or ([f (in-list (all-rkt (build-path compiler-root (symbol->string layer))))]
            [rel (in-list (relative-requires f))])
    (memq (layer-of (norm (build-path (path-only f) rel))) targets)))

(check-false (layer-depends-on? 'backend '(driver modules))
             "backend 不得依赖 driver/modules（layout 除外，14 §3）")
(check-false (layer-depends-on? 'rt '(backend))
             "rt 不得依赖 backend（编排在 driver）")
(check-false (layer-depends-on? 'common '(syntax scheme rt bir backend modules layout driver))
             "common 不得依赖任何其他层")

(check-equal? internal-cross 0 "跨层 require 必须经对方 api.rkt（14 §1 P3）")

(printf "arch-test: ok（跨层 require 全部经 api.rkt）\n")
