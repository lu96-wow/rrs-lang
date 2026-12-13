#lang racket/base

;; 优化 pipeline。顺序固定、每步幂等、整体幂等（OPT3/OPT4）。
;;
;;   fold        常量折叠 + 立即数落地
;;   copy-prop   `mov d,s` 的读者改成 s（制造死 mov）
;;   fold        拷贝传播暴露出的新常量（例如 d 的源本身是常量）
;;   dce         删死 def + 不可达块
;;
;; 为什么 fold 跑两次：copy-prop 把 `mov d, s` 换成直接使用 s，s 可能是单 def
;; 的 `li` 常量，第二次 fold 才能把它落成操作数；成本是一次线性扫描。

(provide opt-mir-code
         opt-mir-module)

(require racket/list
         "../mir/api.rkt"
         "mir-fold.rkt"
         "mir-copy.rkt"
         "mir-dce.rkt")

(define (opt-mir-code c)
  (dce-mir-code (fold-mir-code (copy-prop-mir-code (fold-mir-code c)))))

(define (opt-mir-module m)
  (mir-module (mir-module-path m)
              (mir-module-globals m)
              (for/list ([c (in-list (mir-module-codes m))]) (opt-mir-code c))))
