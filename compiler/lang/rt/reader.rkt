#lang racket/base

;; rt language reader facade.
;;
;; The reader owns the tokenizer and normalizes every surface datum into core
;; s-exp (`nil`/symbol/integer/boolean/pair, plus `#%...` compiler-evaluation
;; heads).  Quote/quasiquote syntax is rejected.  The file loader resolves
;; relative requires, loads dependencies, injects default syntax modules, and
;; identifies the entry module.
;;
;; Implementation groups live in `reader/`:
;;   syntax.rkt  reader-level syntax construction and normalization heads
;;   error.rkt   reader diagnostic exception boundary
;;   datum.rkt   cursor, comments, tokens, literals, datum dispatch
;;   module.rkt  module wrapping, default modules, protocol path normalization
;;   loader.rkt  program/file loading and dependency traversal

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         file-path->module-path
         module-path->file-path
         default-module-file-paths
         entry-module? entry-module entry-module-path)

(require "../../common/api.rkt"
         "../../common/protocol-path.rkt"
         "reader/loader.rkt"
         "reader/module.rkt")
