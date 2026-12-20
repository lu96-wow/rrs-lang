#lang racket/base

;; Scheme core IR metadata facade.
;;
;; Metadata shapes and deterministic label helpers live in the scheme state
;; compiler (`scheme/state/compiler/meta.rkt`) so state/compiler can consume
;; them without depending back on scheme/compiler.

(provide (all-from-out "../state/compiler/meta.rkt"))

(require "../state/compiler/meta.rkt")
