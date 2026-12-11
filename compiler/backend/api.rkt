#lang racket/base

;; 层门面：backend/（BIR → native → 镜像）
(provide emit-image
         emit-program
         collect-sections
         measure-sections
         default-image-params
         (struct-out image-params)
         (struct-out b-section)
         (struct-out code-position)
         (struct-out native-line)
         code-offset-map
         code-positions
         positions-by-source
         asm-listing
         (all-from-out "effects.rkt"))

(require "emit.rkt"
         "effects.rkt")
