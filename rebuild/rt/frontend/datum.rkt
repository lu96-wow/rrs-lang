#lang racket/base

;; rt frontend data facade.
;;
;; Public shapes are printable s-exp.  The definitions live in `datum/` by
;; contract group: typed AST, place, storage plan, and declarations.  Lower
;; consumes these directly and emits core IR; it does not look at syntax/scope.

(provide (all-from-out "datum/ast.rkt")
         (all-from-out "datum/place.rkt")
         (all-from-out "datum/storage-plan.rkt")
         (all-from-out "datum/declarations.rkt"))

(require "datum/ast.rkt"
         "datum/place.rkt"
         "datum/storage-plan.rkt"
         "datum/declarations.rkt")
