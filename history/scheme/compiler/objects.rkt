#lang racket/base

;; Scheme frontend object layout facade.
;;
;; State object/control layout lives in `scheme/state/compiler/layout.rkt`;
;; this file keeps the frontend-facing import path stable while exposing the
;; same canonical type codes and field offsets.

(provide (all-from-out "../state/compiler/layout.rkt"))

(require "../state/compiler/layout.rkt")
