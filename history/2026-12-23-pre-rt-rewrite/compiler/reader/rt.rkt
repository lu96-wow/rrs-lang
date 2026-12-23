#lang racket/base

;; Independent rt language reader entry point (shared parser, rt policy).

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         default-module-file-paths)

(require racket/runtime-path
         "../common/api.rkt"
         "policy.rkt"
         (prefix-in loader: "loader.rkt"))

(define-runtime-path lang-lib-dir "../../lang-lib")

(define default-module-file-paths
  (list (build-path lang-lib-dir "rt-default-syntax.rt")))


(define (read-program-string str [name '<rt>]
                             #:module-path [module-path #f]
                             #:default-paths [default-paths default-module-file-paths]
                             #:start-offset [start-offset 0])
  (loader:read-program-string str rt-policy name
                              #:module-path module-path
                              #:default-paths default-paths
                              #:start-offset start-offset))

(define (read-program-syntax in [name '<rt>]
                             #:module-path [module-path #f]
                             #:default-paths [default-paths default-module-file-paths]
                             #:start-offset [start-offset 0])
  (loader:read-program-syntax in rt-policy name
                              #:module-path module-path
                              #:default-paths default-paths
                              #:start-offset start-offset))

(define (read-module-file path
                          #:default-paths [default-paths default-module-file-paths])
  (loader:read-module-file path rt-policy
                           #:default-paths default-paths))

(define (read-program-file path
                           #:default-paths [default-paths default-module-file-paths])
  (loader:read-program-file path rt-policy
                            #:default-paths default-paths))
