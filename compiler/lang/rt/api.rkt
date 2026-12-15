#lang racket/base

;; rt language facade: data, types, reader/syntax, frontend passes, lowering.
;;
;; The frontend flow lives in frontend-flow.rkt; frontend.rkt keeps the
;; `analyze-rt-module` / `compile-rt-module` convenience facade.  Top-level
;; single-module orchestration lives in `compiler/driver.rkt`.

(provide (all-from-out "datum.rkt")
         (all-from-out "names.rkt")
         (all-from-out "errors.rkt")
         (all-from-out "literal.rkt")
         (all-from-out "declare.rkt")
         (all-from-out "parse.rkt")
         (all-from-out "check.rkt")
         (all-from-out "optimize.rkt")
         (all-from-out "storage.rkt")
         (all-from-out "lower.rkt")
         (all-from-out "frontend.rkt")
         (all-from-out "frontend-flow.rkt")
         (all-from-out "imports.rkt")
         (all-from-out "program.rkt")
         (all-from-out "reader.rkt")
         (all-from-out "syntax.rkt"))

(require "datum.rkt"
         "names.rkt"
         "errors.rkt"
         "literal.rkt"
         "declare.rkt"
         "parse.rkt"
         "check.rkt"
         "optimize.rkt"
         "storage.rkt"
         "lower.rkt"
         "frontend.rkt"
         "frontend-flow.rkt"
         "imports.rkt"
         "program.rkt"
         "reader.rkt"
         "syntax.rkt")
