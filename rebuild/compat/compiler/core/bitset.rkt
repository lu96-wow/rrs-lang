#lang racket/base

;; Immutable bitsets used by the backend analyses.
;;
;; Public shape is s-exp so it can cross pass boundaries and be golden-tested:
;;
;;   (bits n (w0 w1 ... w_{m-1}))
;;
;; n is the number of vregs.  Words are 32-bit, little-endian; bit i of word
;; (quotient i 32) is vreg i.  The word list always has ceil(n/32) elements,
;; so equal? is the canonical set equality.

(provide bits?
         bits-n
         bits-words
         bits-empty
         bits-full
         bits-member?
         bits-add
         bits-remove
         bits-union
         bits-diff
         bits-intersect
         bits=?
         bits-empty?
         bits-count
         bits->ids
         ids->bits)

(require racket/list)

(define word-bits 32)
(define word-mask #xffffffff)

(define (bits? x)
  (and (pair? x)
       (eq? (car x) 'bits)
       (pair? (cdr x))
       (exact-nonnegative-integer? (cadr x))
       (pair? (cddr x))
       (list? (caddr x))))

(define (bits-n b)
  (unless (bits? b) (raise-argument-error 'bits-n "bits?" b))
  (cadr b))

(define (bits-words b)
  (unless (bits? b) (raise-argument-error 'bits-words "bits?" b))
  (caddr b))

(define (word-count n) (quotient (+ n (sub1 word-bits)) word-bits))
(define (word-index i) (quotient i word-bits))
(define (bit-offset i) (remainder i word-bits))
(define (bit-mask i) (arithmetic-shift 1 (bit-offset i)))

(define (make-bits n words)
  (unless (exact-nonnegative-integer? n)
    (raise-argument-error 'make-bits "exact-nonnegative-integer?" n))
  (define wc (word-count n))
  (unless (= (length words) wc)
    (raise-arguments-error 'make-bits
                           "wrong word count"
                           "expected" wc
                           "got" (length words)))
  (list 'bits n words))

(define (bits-empty n)
  (make-bits n (make-list (word-count n) 0)))

(define (bits-full n)
  (define wc (word-count n))
  (define last-bits (if (zero? (remainder n word-bits)) word-bits (remainder n word-bits)))
  (define last-mask (sub1 (arithmetic-shift 1 last-bits)))
  (make-bits n
             (for/list ([i (in-range wc)])
               (if (= i (sub1 wc)) last-mask word-mask))))

(define (bits-member? b i)
  (define n (bits-n b))
  (cond
    [(not (exact-nonnegative-integer? i)) #f]
    [(>= i n) #f]
    [else
     (define w (list-ref (bits-words b) (word-index i)))
     (not (zero? (bitwise-and w (bit-mask i))))]))

(define (bits-add b i)
  (define n (bits-n b))
  (unless (and (exact-nonnegative-integer? i) (< i n))
    (raise-arguments-error 'bits-add "index out of range" "index" i "n" n))
  (define wi (word-index i))
  (define bit (bit-mask i))
  (define ws (bits-words b))
  (define old (list-ref ws wi))
  (if (zero? (bitwise-and old bit))
      (make-bits n (list-set ws wi (bitwise-and (bitwise-ior old bit) word-mask)))
      b))

(define (bits-remove b i)
  (define n (bits-n b))
  (unless (and (exact-nonnegative-integer? i) (< i n))
    (raise-arguments-error 'bits-remove "index out of range" "index" i "n" n))
  (define wi (word-index i))
  (define bit (bit-mask i))
  (define ws (bits-words b))
  (define old (list-ref ws wi))
  (define new (bitwise-and old (bitwise-not bit) word-mask))
  (if (= old new)
      b
      (make-bits n (list-set ws wi new))))

(define (same-n a b who)
  (unless (= (bits-n a) (bits-n b))
    (raise-arguments-error who "bitset widths differ"
                           "a" (bits-n a) "b" (bits-n b))))

(define (bits-union a b)
  (same-n a b 'bits-union)
  (make-bits (bits-n a) (map bitwise-ior (bits-words a) (bits-words b))))

(define (bits-diff a b)
  (same-n a b 'bits-diff)
  (make-bits (bits-n a)
             (map (lambda (x y) (bitwise-and x (bitwise-not y) word-mask))
                  (bits-words a) (bits-words b))))

(define (bits-intersect a b)
  (same-n a b 'bits-intersect)
  (make-bits (bits-n a) (map bitwise-and (bits-words a) (bits-words b))))

(define (bits=? a b)
  (and (bits? a) (bits? b) (equal? a b)))

(define (bits-empty? b)
  (for/and ([w (in-list (bits-words b))]) (zero? w)))

(define (word-popcount w)
  (for/fold ([count 0]) ([i (in-range word-bits)])
    (if (zero? (bitwise-and w (arithmetic-shift 1 i)))
        count
        (add1 count))))

(define (bits-count b)
  (for/fold ([n 0]) ([w (in-list (bits-words b))])
    (+ n (word-popcount w))))

(define (bits->ids b)
  (define n (bits-n b))
  (for/list ([i (in-range n)] #:when (bits-member? b i)) i))

(define (ids->bits n ids)
  (for/fold ([b (bits-empty n)]) ([i (in-list ids)])
    (bits-add b i)))
