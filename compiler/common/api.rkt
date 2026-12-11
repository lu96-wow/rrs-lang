#lang racket/base

;; 层门面：common/（无依赖的纯数据）
;;
;; 14 §3：这一层只放"跨阶段存在的身份与表示"，以及不携带阶段语义的纯数据结构工具。
;; syntax / scope / label-chain / module-symbol / key / type / frame / BIR 都在这里；
;; hash/graph 只实现通用的集合、可达性与图着色，不引入 slot/vreg/阶段类型。
;; 其他层只能通过本文件使用它们（14 §1 P3）。

(provide (all-from-out "syntax.rkt")
         (all-from-out "source.rkt")
         (all-from-out "scope.rkt")
         (all-from-out "module-symbol.rkt")
         (all-from-out "key.rkt")
         (all-from-out "type.rkt")
         (all-from-out "check-type.rkt")
         (all-from-out "frame.rkt")
         (all-from-out "bir.rkt")
         (all-from-out "module-form.rkt")
         (all-from-out "hash.rkt")
         (all-from-out "graph.rkt")
         (all-from-out "registers.rkt"))

(require "module-form.rkt"
         "syntax.rkt"
         "source.rkt"
         "scope.rkt"
         "module-symbol.rkt"
         "key.rkt"
         "type.rkt"
         "check-type.rkt"
         "frame.rkt"
         "bir.rkt"
         "hash.rkt"
         "graph.rkt"
         "registers.rkt")
