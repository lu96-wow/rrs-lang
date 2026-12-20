#lang racket/base

;; Scheme emitter compatibility aliases over state/compiler/layout.rkt and
;; compiler/meta.rkt.  Emitters keep the frozen binary-layout naming while the
;; single source of constants remains the state layout module.

(provide scheme-type-pair scheme-type-closure scheme-type-case-closure
         scheme-closure-header-size scheme-closure-code-desc-off
         scheme-closure-free-off
         scheme-cd-entry-off scheme-cd-frame-size-off
         scheme-cd-frame-layout-off scheme-cd-n-param-off
         scheme-cd-n-env-off scheme-cd-arity-flags-off
         scheme-cd-required-arity-off scheme-cd-n-live-maps-off
         scheme-cd-live-maps-off scheme-cd-live-map-entry-size
         scheme-fl-params-off scheme-fl-param-entry-size
         scheme-case-desc-count-off scheme-case-desc-entries-off
         scheme-case-desc-entry-min-arity-off scheme-case-desc-entry-flags-off
         scheme-case-desc-entry-desc-off scheme-case-desc-entry-size
         scheme-case-arity-fixed scheme-case-arity-rest
         scheme-app-args-count-off scheme-app-args-entries-off
         scheme-app-args-entry-size
         scheme-null-immediate scheme-pair-header-word
         scheme-frame-layout-label scheme-code-desc-label
         scheme-live-map-label scheme-case-desc-label
         scheme-empty-case-desc-label scheme-app-args-label
         scheme-point-label)

(require "../../../state/compiler/layout.rkt"
         "../../meta.rkt")

(define scheme-type-pair type-pair)
(define scheme-type-closure type-closure)
(define scheme-type-case-closure type-case-closure)
(define scheme-closure-header-size closure-header-size)
(define scheme-closure-code-desc-off closure-code-desc-off)
(define scheme-closure-free-off closure-free-off)
(define scheme-cd-entry-off cd-entry-off)
(define scheme-cd-frame-size-off cd-frame-size-off)
(define scheme-cd-frame-layout-off cd-frame-layout-off)
(define scheme-cd-n-param-off cd-n-param-off)
(define scheme-cd-n-env-off cd-n-env-off)
(define scheme-cd-arity-flags-off cd-arity-flags-off)
(define scheme-cd-required-arity-off cd-required-arity-off)
(define scheme-cd-n-live-maps-off cd-n-live-maps-off)
(define scheme-cd-live-maps-off cd-live-maps-off)
(define scheme-cd-live-map-entry-size cd-live-map-entry-size)
(define scheme-fl-params-off fl-params)
(define scheme-fl-param-entry-size fl-param-entry-size)
(define scheme-case-desc-count-off case-desc-count-off)
(define scheme-case-desc-entries-off case-desc-entries-off)
(define scheme-case-desc-entry-min-arity-off case-desc-entry-min-arity-off)
(define scheme-case-desc-entry-flags-off case-desc-entry-flags-off)
(define scheme-case-desc-entry-desc-off case-desc-entry-desc-off)
(define scheme-case-desc-entry-size case-desc-entry-size)
(define scheme-case-arity-fixed case-arity-fixed)
(define scheme-case-arity-rest case-arity-rest)
(define scheme-app-args-count-off app-args-count-off)
(define scheme-app-args-entries-off app-args-entries-off)
(define scheme-app-args-entry-size app-args-entry-size)
(define scheme-null-immediate null-immediate)
(define scheme-pair-header-word pair-header-word)
