#lang racket/base

;; Shared checker failure macro; each call site records its compiler location.

(provide fail)

(require (for-syntax racket/base "../../compiler/common/compiler-site.rkt")
         "../errors.rkt"
         "../../compiler/common/compiler-site.rkt")

;; All type-check diagnostics share the checker as their source; operator
;; names stay in the message text so error kind/source remain stable.
;; This is a macro so the captured compiler source location is the exact
;; checker call site, not this wrapper definition.
(define-syntax (fail stx)
  (syntax-case stx ()
    [(_ who msg form src)
     #`(rt-fail* 'rt-check msg form src
                 (quote #,(syntax->compiler-site stx)))]))
