#lang racket/base

;; Scheme compiler ABI facade.  It re-exports the shared RV64 register/profile
;; definitions from the rt compiler project and the scheme ABI locally.  The
;; import direction is one-way: compiler-scheme -> compiler.

(provide (all-from-out "../../compiler/abi/riscv64.rkt")
         (all-from-out "layout.rkt"))

(require "../../compiler/abi/riscv64.rkt"
         "layout.rkt")
