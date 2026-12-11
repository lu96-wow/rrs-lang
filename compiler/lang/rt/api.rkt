#lang racket/base

;; 层门面：lang/rt（rt 前端 + lowering）
;;
;; 只 re-export 本消费者自己的文件；common/types/core/typecheck 由调用方
;; 分别 require 对应边界的 api.rkt。

(provide expand-rt-program
         rt-language-preludes
         (all-from-out "core-expr.rkt")
         (all-from-out "declare.rkt")
         (all-from-out "binders.rkt")
         (all-from-out "parse.rkt")
         (all-from-out "typecheck.rkt")
         (all-from-out "optimize.rkt")
         (all-from-out "flow-core.rkt")
         (all-from-out "flow-cfg.rkt")
         (all-from-out "lower.rkt")
         (all-from-out "provide.rkt")
         (all-from-out "prelude.rkt")
         (all-from-out "prims.rkt"))

(require "../../frontend/api.rkt"
         "prelude.rkt"
         "core-expr.rkt"
         "declare.rkt"
         "binders.rkt"
         "parse.rkt"
         "typecheck.rkt"
         "optimize.rkt"
         "flow-core.rkt"
         "flow-cfg.rkt"
         "lower.rkt"
         "provide.rkt"
         "prelude.rkt"
         "prims.rkt")

;; rt 语言消费层负责把 prelude 交给与语言无关的 expander。
(define rt-language-preludes
  (hash 'rt rt-prelude-macros))

(define (expand-rt-program forms)
  (expand-program forms #:language-preludes rt-language-preludes))
