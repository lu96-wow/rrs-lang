#lang racket/base

;; 层门面：syntax/（文本 → syntax；scope 在此存在）
;;
;; 4 §1 P3：层外只认这个文件。这里全量重导出本层模块，避免"用到的名字正好没导出"。

(provide (all-from-out "reader.rkt")
         (all-from-out "expand.rkt")
         (all-from-out "env.rkt")
         (all-from-out "prim.rkt")
         (all-from-out "prelude.rkt")
         (all-from-out "eval.rkt")
         (all-from-out "../common/api.rkt"))

(require "reader.rkt"
         "expand.rkt"
         "env.rkt"
         "prim.rkt"
         "prelude.rkt"
         "eval.rkt"
         "../common/api.rkt")
