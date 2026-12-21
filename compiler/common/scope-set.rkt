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
         racket/vector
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

(define (scope-set-from-ordered scopes-vec ids-vec)
  (define count (vector-length scopes-vec))
  (define code
    (for/fold ([code 0]) ([sc (in-vector scopes-vec)])
      (bitwise-xor code (scope-key sc))))
  (scope-set scopes-vec ids-vec count code))

(define (vector-insert-at v index x)
  (define n (vector-length v))
  (define out (make-vector (add1 n)))
  (vector-copy! out 0 v 0 index)
  (vector-set! out index x)
  (vector-copy! out (add1 index) v index n)
  out)

(define (vector-remove-at v index)
  (define n (vector-length v))
  (define out (make-vector (sub1 n)))
  (vector-copy! out 0 v 0 index)
  (vector-copy! out index v (add1 index) n)
  out)

(define (make-scope-set scopes)
  (define unique
    (sort (remove-duplicates (for/list ([s (in-list scopes)]) s)
                             #:key scope-id)
          >
          #:key scope-id))
  (if (null? unique)
      empty-scope-set
      (let* ([scopes-vec (list->vector unique)]
             [ids-vec (list->vector (map scope-id unique))])
        (scope-set-from-ordered scopes-vec ids-vec))))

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
     (define scopes (scope-set-scopes s))
     (define ids (scope-set-ids s))
     (define id (scope-id sc))
     (define n (vector-length ids))
     ;; ids/scopes are descending; find the first position whose id is smaller.
     (define pos
       (let loop ([i 0])
         (cond
           [(= i n) i]
           [(> (vector-ref ids i) id) (loop (add1 i))]
           [else i])))
     (scope-set-from-ordered (vector-insert-at scopes pos sc)
                             (vector-insert-at ids pos id))]))

(define (scope-set-remove s sc)
  (cond
    [(not (scope-set-member? s sc)) s]
    [else
     (define ids (scope-set-ids s))
     (define n (vector-length ids))
     (define target (scope-id sc))
     (define pos
       (let loop ([lo 0] [hi n])
         (cond
           [(>= lo hi) #f]
           [else
            (define mid (quotient (+ lo hi) 2))
            (define v (vector-ref ids mid))
            (cond
              [(= v target) mid]
              [(> v target) (loop (add1 mid) hi)]
              [else (loop lo mid)])])))
     (cond
       [(not pos) s]
       [else
        (scope-set-from-ordered
         (vector-remove-at (scope-set-scopes s) pos)
         (vector-remove-at ids pos))])]))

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
