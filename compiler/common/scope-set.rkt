#lang racket/base

;; Pure scope and scope-set values.
;;
;; A scope-set is an immutable, id-descending vector of scopes plus its id
;; vector and hash code.  Operations are pure and independent of syntax objects.

(provide scope?
         scope
         scope-id
         scope-key
         scope-kind
         scope-interned?
         make-scope-key

         scope-set?
         scope-set
         scope-set-scopes
         scope-set-ids
         scope-set-count
         scope-set-code
         empty-scope-set
         make-scope-set
         scope-set-empty?
         scope-set-member?
         scope-set-add
         scope-set-remove
         scope-set-flip
         scope-set-subset?
         scope-set=?
         scope-set-max
         scope-set-max-id
         scope-set-key
         scope-set-key-subset?
         scope-key-subset?
         ids-subset?
         ids-proper-subset?)

(require racket/list
         "printable.rkt")

;; ---------------------------------------------------------------------------
;; scopes

(struct scope (id key kind interned?)
  #:property prop:printable
  (lambda (self)
    (list 'scope
          (scope-id self)
          (scope-key self)
          (scope-kind self)
          (scope-interned? self))))

;; A stable hash contribution for a scope id.  The exact function is not
;; semantic; it only lets scope-set equality reject most unequal sets quickly.
(define (make-scope-key id)
  (define x (bitwise-and id #x3fffffff))
  (bitwise-and
   (bitwise-xor (+ (* x #x9e3779b1) (arithmetic-shift id -11)) #x5bd1e995)
   #x3fffffff))

;; ---------------------------------------------------------------------------
;; scope sets

(struct scope-set (scopes ids count code)
  #:property prop:printable
  (lambda (self)
    ;; Print ids ascending for human-readable deterministic dumps.
    (list 'scope-set
          (reverse (for/list ([id (in-vector (scope-set-ids self))]) id)))))

(define empty-scope-set (scope-set #() #() 0 0))

(define (make-scope-set scopes)
  (define unique
    (sort (remove-duplicates (for/list ([s (in-list scopes)]) s)
                             #:key scope-id)
          >
          #:key scope-id))
  (if (null? unique)
      empty-scope-set
      (let* ([scopes-vec (list->vector unique)]
             [ids-vec (list->vector (map scope-id unique))]
             [count (vector-length scopes-vec)]
             [code (for/fold ([code 0]) ([sc (in-vector scopes-vec)])
                     (bitwise-xor code (scope-key sc)))])
        (scope-set scopes-vec ids-vec count code))))

(define (scope-set-empty? s)
  (zero? (scope-set-count s)))

(define (id-vector-member? ids id)
  ;; ids are descending.
  (let loop ([lo 0] [hi (vector-length ids)])
    (cond
      [(>= lo hi) #f]
      [else
       (define mid (quotient (+ lo hi) 2))
       (define v (vector-ref ids mid))
       (cond
         [(= v id) #t]
         [(> v id) (loop (add1 mid) hi)]
         [else (loop lo mid)])])))

(define (scope-set-member? s sc)
  (and (scope? sc)
       (id-vector-member? (scope-set-ids s) (scope-id sc))))

(define (scope-set-add s sc)
  (cond
    [(scope-set-member? s sc) s]
    [else
     (make-scope-set
      (cons sc (for/list ([x (in-vector (scope-set-scopes s))]) x)))]))

(define (scope-set-remove s sc)
  (if (not (scope-set-member? s sc))
      s
      (make-scope-set
       (for/list ([x (in-vector (scope-set-scopes s))]
                  #:unless (= (scope-id x) (scope-id sc)))
         x))))

(define (scope-set-flip s sc)
  (if (scope-set-member? s sc)
      (scope-set-remove s sc)
      (scope-set-add s sc)))

;; Both vectors are descending.
(define (ids-subset? a b)
  (let loop ([i 0] [j 0])
    (define na (vector-length a))
    (define nb (vector-length b))
    (cond
      [(>= i na) #t]
      [(>= j nb) #f]
      [else
       (define va (vector-ref a i))
       (define vb (vector-ref b j))
       (cond
         [(= va vb) (loop (add1 i) (add1 j))]
         [(< va vb) (loop i (add1 j))]
         [else #f])])))

(define (ids-proper-subset? a b)
  (and (ids-subset? a b)
       (not (equal? a b))))

(define (scope-set-subset? a b)
  (or (eq? a b)
      (ids-subset? (scope-set-ids a) (scope-set-ids b))))

(define (scope-set=? a b)
  (or (eq? a b)
      (and (= (scope-set-count a) (scope-set-count b))
           (= (scope-set-code a) (scope-set-code b))
           (equal? (scope-set-ids a) (scope-set-ids b)))))

;; Newest non-interned scope, or newest scope if all are interned.
(define (scope-set-max s)
  (define scopes (scope-set-scopes s))
  (and (> (vector-length scopes) 0)
       (or (for/first ([i (in-range (vector-length scopes))]
                       #:when (not (scope-interned? (vector-ref scopes i))))
             (vector-ref scopes i))
           (vector-ref scopes 0))))

(define (scope-set-max-id s)
  (define ids (scope-set-ids s))
  (and (> (vector-length ids) 0)
       (vector-ref ids 0)))

(define (scope-set-key s) (scope-set-ids s))
(define (scope-set-key-subset? a b) (ids-subset? a b))
(define (scope-key-subset? a b) (ids-subset? a b))
