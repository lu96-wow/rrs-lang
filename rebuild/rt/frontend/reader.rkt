#lang racket/base

;; Independent rt language reader.
;;
;; Owns the complete rt reader implementation under `reader/` (tokenizer,
;; datum/syntax, module normalization, default syntax module loading, file
;; dependency traversal).  It has no shared reader core and no language-policy
;; parameters: quote/quasiquote is always rejected, the shorthand language tag
;; is always `rt`, and only `lang-lib/rt-default-syntax.rt` is injected.

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         file-path->module-path
         module-path->file-path
         default-module-file-paths
         entry-module? entry-module entry-module-path)

(require "../compiler/common/api.rkt"
         "../compiler/common/protocol-path.rkt"
         "reader/loader.rkt"
         "reader/module.rkt")
