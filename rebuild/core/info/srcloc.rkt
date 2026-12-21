#lang racket/base

;; Source identity, srcloc, origin, and source units.
;; These are the single source-location types used across rebuild layers.

(provide (struct-out source-id)
         (struct-out srcloc)
         (struct-out origin)
         (struct-out source-unit)
         source-id->display
         path-source-id virtual-source-id builtin-source-id
         srcloc-valid? srcloc->datum srcloc->string
         source-origin synthetic-origin origin-srcloc
         make-source-unit source-unit?)

(struct source-id (kind value) #:transparent)

(struct srcloc (source-id start end) #:transparent)

(struct origin (kind srcloc parent reason) #:transparent)

(struct source-unit (id language text name) #:transparent)

(define (path-source-id p)
  (source-id 'path (if (path? p) (path->string p) p)))

(define (virtual-source-id name) (source-id 'virtual name))
(define (builtin-source-id name) (source-id 'builtin name))

(define (source-id->display sid)
  (define v (source-id-value sid))
  (if (path? v) (path->string v) v))

(define (srcloc-valid? loc)
  (and (srcloc? loc)
       (exact-nonnegative-integer? (srcloc-start loc))
       (exact-nonnegative-integer? (srcloc-end loc))
       (<= (srcloc-start loc) (srcloc-end loc))))

(define (srcloc->datum loc)
  (and loc
       (list 'srcloc
             (source-id->display (srcloc-source-id loc))
             (srcloc-start loc)
             (srcloc-end loc))))

(define (srcloc->string loc)
  (if (not loc)
      "<unknown>"
      (format "~a:~a-~a"
              (source-id->display (srcloc-source-id loc))
              (srcloc-start loc)
              (srcloc-end loc))))

(define (source-origin loc)
  (origin 'source loc #f #f))

(define (synthetic-origin loc parent reason)
  (origin 'synthetic loc parent reason))

(define make-source-unit source-unit)
