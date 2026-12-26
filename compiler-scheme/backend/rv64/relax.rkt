#lang racket/base

;; Compatibility facade: relaxation now runs before register allocation.

(provide (all-from-out "../../../compiler/backend/rv64-prelayout/relax.rkt"))
(require "../../../compiler/backend/rv64-prelayout/relax.rkt")
