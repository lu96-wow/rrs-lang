#lang racket/base

;; Link/layout protocol stream (0019).
;;
;; Protocol forms are removed from the module syntax stream during expansion.
;; For now they are carried as syntax nodes; layout/link consumers will lower
;; them to pure data together with the layout module.

(provide (struct-out protocol-entry)
         (struct-out link-protocol)
         make-link-protocol
         protocol-from-expansion)

(require racket/list
         racket/match
         "../syntax/api.rkt")

(struct protocol-entry (kind form override?) #:transparent)
;; kind : layout-bind | bind-rt-entry ; form : syntax
;; override? : boolean

(struct link-protocol (entries) #:transparent)

(define (make-link-protocol entries)
  (link-protocol entries))

(define (protocol-from-expansion exp)
  (for/list ([item (in-list (module-expansion-protocol exp))])
    (match-define (list kind form) item)
    (case kind
      [(layout-bind) (protocol-entry 'layout-bind form #f)]
      [(override-layout-bind) (protocol-entry 'layout-bind form #t)]
      [(bind-rt-entry) (protocol-entry 'bind-rt-entry form #f)]
      [(override-bind-rt-entry) (protocol-entry 'bind-rt-entry form #t)]
      [else (protocol-entry kind form #f)])))
