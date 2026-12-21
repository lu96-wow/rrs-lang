#lang racket/base

;; Layer S1 mixed reader facade.
;;
;; The scheme reader module owns the legacy->core conversion and shared reader
;; facet registration; this module exposes the mixed rt/scheme reader entry
;; points under the dedicated mixed-reader path.

(provide register-scheme-reader-facets!
         read-mixed-source!
         read-mixed-file!
         read-legacy-mixed-module-file
         read-scheme-source!
         read-scheme-file!
         default-scheme-module-paths
         default-mixed-module-paths)

(require "reader.rkt")
