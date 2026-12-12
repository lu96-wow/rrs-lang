#lang racket/base

;; Link/layout protocol stream (0019).
;;
;; Protocol forms are removed from the module syntax stream during expansion.
;; For now they are carried as syntax nodes; layout/link consumers will lower
;; them to pure data together with the layout module.

(provide (struct-out protocol-entry)
         (struct-out link-protocol)
         make-link-protocol
         protocol-from-expansion
         protocol-target-id
         protocol-target-hname)

(require racket/list
         racket/match
         "../expand.rkt")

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

;; Protocol targets are identifiers (or `(value id)`), so they obey the same
;; hygienic scope rules as ordinary references.  This is the one place that
;; knows how to unwrap a protocol target before resolving it.
(define (protocol-target-id x form)
  (cond
    [(identifier? x) x]
    [else
     (define els (syntax-list-elements x))
     (cond
       [(and els
             (memq (stx-e (car els)) '(value type macro))
             (identifier? (cadr els)))
        (cadr els)]
       [else
        (raise-syntax-error 'protocol "bad protocol target: ~a" form)])]))

(define (protocol-target-hname id form)
  (define b (resolve id 0 'value (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous)
     (raise-syntax-error 'protocol "ambiguous protocol target: ~a" form)]
    [(binding? b) (binding-hname b)]
    [else
     (raise-syntax-error 'protocol "unbound protocol target: ~a" form)]))
