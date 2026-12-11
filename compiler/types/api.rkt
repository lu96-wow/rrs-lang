#lang racket/base

;; 层门面：types/（核心类型）
;;
;; 只 re-export 本边界自己的文件；不 re-export common/frontend/...

(provide (all-from-out "ivar.rkt")
         (all-from-out "label-chain.rkt")
         (all-from-out "type.rkt")
         (all-from-out "check-core.rkt")
         (all-from-out "module-symbol.rkt"))

(require "ivar.rkt"
         "label-chain.rkt"
         "type.rkt"
         "check-core.rkt"
         "module-symbol.rkt")
