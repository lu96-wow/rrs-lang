#lang racket/base

;; 导出签名与导入安装（12 §5）
;;
;; 签名不是纯数据也够用：导入必须拿到**原始 key**（别名语义，MO4/§5.3）。
;; 需要跨进程/落盘时再走 `signature->datum`（阶段 4b）。

(provide (struct-out module-signature)
         make-signature
         signature-exports
         signature-export-list
         signature->datum)

(require racket/list
         racket/match
         "../rt/api.rkt")

(struct module-signature (path exports) #:transparent)
;; exports : hash 名字 -> (cons 'variable var-binding) | (cons 'procedure fun-info)

(define (make-signature path exports) (module-signature path exports))
(define (signature-exports sig) (module-signature-exports sig))

;; 确定性导出序：导入解析与 signature->datum 都从这里取。
(define (signature-export-list sig)
  (sort (for/list ([(name entry) (in-hash (module-signature-exports sig))])
          (cons name entry))
        (lambda (a b) (string<? (symbol->string (car a)) (symbol->string (car b))))))

;; 纯数据形式：给 image-layout / .map 这类需要序列化的地方用（12 §3.3）
(define (signature->datum sig)
  (list 'module-signature
        (module-signature-path sig)
        (for/list ([pr (in-list (signature-export-list sig))])
          (list (car pr) (car (cdr pr))))))
