#lang racket/base

;; Independent scheme language reader.
;;
;; Owns the complete scheme reader implementation under `reader/` (tokenizer,
;; datum/syntax, module normalization, default syntax module loading, file
;; dependency traversal).  It has no shared reader core and no language-policy
;; parameters: quote/quasiquote is always enabled, the shorthand language tag
;; is always `scheme`, and only `lang-lib/scheme-default-syntax.scm` is
;; injected.

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         file-path->module-path
         module-path->file-path
         default-module-file-paths
         entry-module? entry-module entry-module-path)

(require "../../rt/compiler/common/api.rkt"
         "../../rt/compiler/common/protocol-path.rkt"
         "reader/loader.rkt"
         "reader/module.rkt")
