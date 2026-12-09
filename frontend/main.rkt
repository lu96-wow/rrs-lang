#lang racket/base

;; Public facade for the `scheme` front end.
;;
;; The orchestration lives in `pipeline.rkt`; this module re-exports the
;; pipeline plus the stage entry points and syntax helpers used by callers.

(provide
 (struct-out compilation)
 compile-source
 compile-forms
 compile-file
 read-program
 expand-program
 parse-program
 optimize-program
 read-syntax-string
 read-syntax-file
 expand-module
 parse-module
 make-static-env
 static-expand
 stx->datum)

(require "pipeline.rkt"
         "reader.rkt"
         "expand.rkt"
         "parse.rkt"
         "static.rkt"
         "syntax.rkt")
