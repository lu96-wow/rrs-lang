#lang racket/base

;; Srt (scheme runtime) reader.
;;
;; srt is the scheme world's low-level runtime language, separate from the
;; independent rt raw language.  It uses the shared datum lexer/loader with an
;; srt reader policy; module forms are `(module (srt ...) srt ...)`.

(provide srt-policy
         read-program-string
         read-program-syntax
         read-module-file
         read-program-file)

(require racket/file
         racket/path
         racket/port
         "../../compiler/common/api.rkt"
         "../../compiler/reader/policy.rkt"
         (prefix-in loader: "../../compiler/reader/loader.rkt"))

(define srt-policy
  (reader-policy 'srt #f 'exact-integer))

(define (read-program-string str [name '<srt>]
                             #:module-path [module-path #f]
                             #:start-offset [start-offset 0])
  (loader:read-program-string str srt-policy name
                              #:module-path module-path
                              #:default-paths '()
                              #:start-offset start-offset))

(define (read-program-syntax in [name '<srt>]
                             #:module-path [module-path #f]
                             #:start-offset [start-offset 0])
  (loader:read-program-syntax in srt-policy name
                              #:module-path module-path
                              #:default-paths '()
                              #:start-offset start-offset))

(define (read-module-file path)
  (loader:read-module-file path srt-policy #:default-paths '()))

(define (read-program-file path)
  (loader:read-program-file path srt-policy #:default-paths '()))
