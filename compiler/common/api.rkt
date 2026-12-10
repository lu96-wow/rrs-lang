#lang racket/base

;; 层门面：common/（无依赖的纯数据）
;;
;; 14 §3：这一层只放"跨阶段存在的身份与表示"。
;; syntax / scope / label-chain / module-symbol / key / type / frame / BIR 都在这里；
;; 其他层只能通过本文件使用它们（14 §1 P3）。

(provide (all-from-out "syntax.rkt")
         (all-from-out "scope.rkt")
         (all-from-out "module-symbol.rkt")
         (all-from-out "key.rkt")
         (all-from-out "type.rkt")
         (all-from-out "frame.rkt")
         (all-from-out "bir.rkt")
         (all-from-out "module-form.rkt"))

(require "module-form.rkt"
         "syntax.rkt"
         "scope.rkt"
         "module-symbol.rkt"
         "key.rkt"
         "type.rkt"
         "frame.rkt"
         "bir.rkt")
