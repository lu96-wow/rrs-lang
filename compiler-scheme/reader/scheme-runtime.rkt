#lang racket/base

;; Low-level scheme-runtime module reader (same datum lexer, fixed core syntax,
;; no default macro modules).

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file)

(require "../../compiler/common/api.rkt"
         "policy.rkt"
         (prefix-in loader: "../../compiler/reader/loader.rkt"))

(define (read-program-string str [name '<scheme-runtime>]
                             #:module-path [module-path #f]
                             #:start-offset [start-offset 0])
  (loader:read-program-string str scheme-runtime-policy name
                              #:module-path module-path
                              #:default-paths '()
                              #:start-offset start-offset))

(define (read-program-syntax in [name '<scheme-runtime>]
                             #:module-path [module-path #f]
                             #:start-offset [start-offset 0])
  (loader:read-program-syntax in scheme-runtime-policy name
                              #:module-path module-path
                              #:default-paths '()
                              #:start-offset start-offset))

(define (read-module-file path)
  (loader:read-module-file path scheme-runtime-policy #:default-paths '()))

(define (read-program-file path)
  (loader:read-program-file path scheme-runtime-policy #:default-paths '()))
