#lang racket/base

;; Explicit phase-language value store.
;;
;; The store is a tagged list of `(hname . opaque-value)` entries.  The
;; transformer/phase value is the one intentional opaque leaf; keys and the
;; datum view stay printable.

(provide phase-store? make-phase-store phase-store
         empty-phase-store
         phase-store-set
         phase-store-ref
         phase-store-has?
         phase-store-merge
         phase-store-values
         phase-store->datum)

(require racket/list
         "../common/api.rkt")

(define (phase-store? x) (tagged-list? x 'phase-store))
(define (make-phase-store entries) (list 'phase-store (list 'entries entries)))
(define (phase-store-values store)
  (cadr (assq 'entries (cdr store))))

(define phase-store make-phase-store)
(define empty-phase-store (make-phase-store '()))

(define (entry-hname=? a b)
  (or (equal? a b) (and (hname? a) (hname? b) (hname=? a b))))

(define (phase-store-set store hname value)
  (define entries (phase-store-values store))
  (define found? (for/or ([e (in-list entries)]) (entry-hname=? (car e) hname)))
  (make-phase-store
   (if found?
       (for/list ([e (in-list entries)])
         (if (entry-hname=? (car e) hname)
             (cons hname value)
             e))
       (append entries (list (cons hname value))))))

(define (phase-store-ref store hname)
  (define p (for/first ([e (in-list (phase-store-values store))]
                        #:when (entry-hname=? (car e) hname))
              e))
  (and p (cdr p)))

(define (phase-store-has? store hname)
  (for/or ([e (in-list (phase-store-values store))])
    (entry-hname=? (car e) hname)))

(define (phase-store-merge a b)
  (for/fold ([out a]) ([e (in-list (phase-store-values b))])
    (phase-store-set out (car e) (cdr e))))

;; Opaque runtime leaves get stable printable placeholders in the datum view.
;; A transformer procedure or phase-value box is an implementation detail, not
;; part of the printable contract.
(define (opaque-value->datum v)
  (cond
    [(procedure? v) '(opaque procedure)]
    [(box? v) '(opaque phase-value)]
    [else v]))

(define (phase-store->datum store)
  (list 'phase-store
        (sort (for/list ([e (in-list (phase-store-values store))])
                (list (hname->datum (car e))
                      (opaque-value->datum (cdr e))))
              (lambda (a b) (string<? (format "~s" (car a)) (format "~s" (car b)))))))
