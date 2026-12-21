#lang racket/base

;; Shared datum reader driven by an explicit reader policy.
;;
;; The policy controls quote syntax and integer range; syntax construction and
;; normalization heads are shared.

(provide read-datum read-datum-forms
         source-datum-spans read-leading-datum)

(require racket/list
         racket/port
         "../common/api.rkt"
         "policy.rkt"
         "syntax.rkt"
         "error.rkt")

;; ---------------------------------------------------------------------------
;; cursor

(struct rstate (policy src name pos base) #:mutable)

(define (r-peek st [k 0])
  (define p (+ (rstate-pos st) k))
  (and (< p (string-length (rstate-src st)))
       (string-ref (rstate-src st) p)))

(define (r-next! st)
  (define c (r-peek st))
  (when (char? c) (set-rstate-pos! st (add1 (rstate-pos st))))
  c)

(define (r-eof? st) (>= (rstate-pos st) (string-length (rstate-src st))))

(define (r-abs st pos)
  (+ (rstate-base st) pos))

(define (r-loc st start)
  (srcloc (rstate-name st) (r-abs st start) (r-abs st (rstate-pos st))))

(define (fail! st start fmt . args)
  (raise-reader-error (apply format fmt args) (r-loc st start)))

;; ---------------------------------------------------------------------------
;; whitespace and comments

(define (delimiter? c)
  (or (not (char? c))
      (char-whitespace? c)
      (memv c '(#\( #\) #\[ #\] #\{ #\} #\" #\' #\` #\, #\;))))

(define (skip-space! st)
  (let loop ()
    (define c (r-peek st))
    (cond
      [(not c) (void)]
      [(char-whitespace? c) (r-next! st) (loop)]
      [(eqv? c #\;) ; line comment
       (let skip ()
         (define d (r-next! st))
         (cond [(not d) (void)]
               [(eqv? d #\newline) (loop)]
               [else (skip)]))]
      [(and (eqv? c #\#) (eqv? (r-peek st 1) #\|))
       (define start (rstate-pos st))
       (r-next! st) (r-next! st)
       (skip-block-comment! st start 1)
       (loop)]
      [(and (eqv? c #\#) (eqv? (r-peek st 1) #\;))
       (r-next! st) (r-next! st)
       (skip-space! st)
       (when (r-eof? st)
         (raise-reader-error "datum comment at end of input"
                             (srcloc (rstate-name st)
                                     (r-abs st (- (rstate-pos st) 2))
                                     (r-abs st (rstate-pos st)))))
       (void (read-datum st))
       (loop)]
      [else (void)])))

(define (skip-block-comment! st start depth)
  (cond
    [(r-eof? st)
     (raise-reader-error "unterminated block comment"
                         (srcloc (rstate-name st) (r-abs st start) (r-abs st (rstate-pos st))))]
    [else
     (define a (r-next! st))
     (define b (r-peek st))
     (cond
       [(and (eqv? a #\|) (eqv? b #\#))
        (r-next! st)
        (unless (= depth 1)
          (skip-block-comment! st start (sub1 depth)))]
       [(and (eqv? a #\#) (eqv? b #\|))
        (r-next! st)
        (skip-block-comment! st start (add1 depth))]
       [else (skip-block-comment! st start depth)])]))

;; ---------------------------------------------------------------------------
;; datum reader

(define (read-quoted-datum st start c)
  (unless (reader-policy-allow-quote? (rstate-policy st))
    (raise-reader-error
     (format "~a does not support quote/quasiquote syntax: ~a"
             (reader-policy-language (rstate-policy st)) c)
     (srcloc (rstate-name st) (r-abs st start) (r-abs st (add1 start)))))
  (r-next! st)
  (define head
    (case c
      [(#\') 'quote]
      [(#\`) 'quasiquote]
      [(#\,)
       (if (eqv? (r-peek st) #\@)
           (begin (r-next! st) 'unquote-splicing)
           'unquote)]
      [else (fail! st start "bad quote prefix: ~a" c)]))
  (define d (read-datum st))
  (form-stx head (list d) (r-loc st start)))

(define (read-datum st)
  (skip-space! st)
  (define start (rstate-pos st))
  (define c (r-peek st))
  (cond
    [(not c) (raise-reader-error "unexpected end of input"
                                 (srcloc (rstate-name st) (r-abs st start) (r-abs st start)))]
    [(or (eqv? c #\() (eqv? c #\[) (eqv? c #\{))
     (read-list-datum st start)]
    [(or (eqv? c #\)) (eqv? c #\]) (eqv? c #\}))
     (fail! st start "unexpected closing bracket")]
    [(memv c '(#\' #\` #\,)) (read-quoted-datum st start c)]
    [(eqv? c #\") (read-string-datum st start)]
    [(eqv? c #\|) (read-escaped-symbol st start)]
    [(eqv? c #\#) (read-dispatch st start)]
    [else (read-token-datum st start)]))

(define (read-list-datum st start)
  (define open-ch (r-next! st))
  (define close-ch
    (case open-ch
      [(#\() #\)]
      [(#\[) #\]]
      [(#\{) #\}]
      [else (fail! st start "expected opening bracket, got ~a" open-ch)]))
  (let loop ([rev '()])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (fail! st start "unterminated list")]
      [(eqv? c close-ch)
       (r-next! st)
       (define loc (r-loc st start))
       (spine-stx rev (nil-stx loc) loc)]
      [(or (eqv? c #\)) (eqv? c #\]) (eqv? c #\}))
       (fail! st (rstate-pos st)
              "mismatched closing bracket: expected ~a, got ~a"
              close-ch c)]
      [else
       (define d (read-datum st))
       (cond
         [(and (stx? d) (eq? (stx-e d) '|.|))
          (skip-space! st)
          (define tail (read-datum st))
          (skip-space! st)
          (define tail-close (r-peek st))
          (unless (eqv? tail-close close-ch)
            (fail! st (rstate-pos st)
                   "expected ~a after dotted tail, got ~a"
                   close-ch (if tail-close tail-close 'eof)))
          (r-next! st)
          (define loc (r-loc st start))
          (spine-stx rev tail loc)]
         [else (loop (cons d rev))])])))

;; ---------------------------------------------------------------------------
;; atoms

(define (read-token-datum st start)
  (define tok (scan-token st))
  (token->atom st start tok))

(define (token->atom st start tok)
  (cond
    [(string=? tok "") (fail! st start "unexpected character")]
    [(string=? tok ".") (atom-stx '|.| (r-loc st start))]
    [else
     (define n (string->number tok))
     (cond
       [(not n) (atom-stx (string->symbol tok) (r-loc st start))]
       [(not (exact-integer? n))
        (fail! st start "only integer literals are supported: ~a" tok)]
       [(and (eq? (reader-policy-integer-mode (rstate-policy st)) 'fixnum)
             (not (fixnum? n)))
        (fail! st start "integer literal out of fixnum range: ~a" tok)]
       [else (atom-stx n (r-loc st start))])]))

(define (scan-token st)
  (let loop ([acc '()])
    (define c (r-peek st))
    (if (delimiter? c)
        (list->string (reverse acc))
        (begin (r-next! st) (loop (cons c acc))))))

;; ---------------------------------------------------------------------------
;; strings / chars

(define (read-string-datum st start)
  (r-next! st)
  (let loop ([acc '()])
    (define c (r-next! st))
    (cond
      [(not c) (fail! st start "unterminated string")]
      [(eqv? c #\")
       (define bs (string->bytes/utf-8 (list->string (reverse acc))))
       (form-stx string-head
                 (for/list ([b (in-bytes bs)])
                   (atom-stx b (r-loc st start)))
                 (r-loc st start))]
      [(eqv? c #\\)
       (define e (r-next! st))
       (unless e (fail! st start "unterminated string escape"))
       (define decoded
         (case e
           [(#\n) #\newline]
           [(#\t) #\tab]
           [(#\r) #\return]
           [(#\a) #\u0007]
           [(#\b) #\u0008]
           [(#\v) #\u000b]
           [(#\f) #\u000c]
           [(#\0) #\nul]
           [(#\") #\"]
           [(#\\) #\\]
           [else (fail! st start "unknown string escape: \\~a" e)]))
       (loop (cons decoded acc))]
      [else (loop (cons c acc))])))

(define (read-escaped-symbol st start)
  (r-next! st)
  (let loop ([acc '()])
    (define c (r-next! st))
    (cond
      [(not c) (fail! st start "unterminated |symbol|")]
      [(eqv? c #\|)
       (atom-stx (string->symbol (list->string (reverse acc))) (r-loc st start))]
      [(eqv? c #\\)
       (define e (r-next! st))
       (unless e (fail! st start "unterminated |symbol|"))
       (loop (cons e acc))]
      [else (loop (cons c acc))])))

(define (char-form-stx name loc)
  (form-stx char-head (list (atom-stx name loc)) loc))

(define (read-char-datum st start)
  (define c (r-peek st))
  (cond
    [(not c) (fail! st start "unterminated character literal")]
    [(or (char-whitespace? c) (delimiter? c))
     (r-next! st)
     (define name
       (cond
         [(char=? c #\space) 'space]
         [(char=? c #\newline) 'newline]
         [(char=? c #\tab) 'tab]
         [else (string->symbol (string c))]))
     (char-form-stx name (r-loc st start))]
    [else
     (define tok (scan-token st))
     (when (string=? tok "")
       (fail! st start "empty character literal"))
     (char-form-stx (string->symbol tok) (r-loc st start))]))

;; ---------------------------------------------------------------------------
;; dispatch

(define (starts-with? st s)
  (for/and ([c (in-string s)] [k (in-naturals)])
    (eqv? c (r-peek st k))))

(define (skip-string! st s)
  (for ([_ (in-string s)]) (r-next! st)))

(define (read-boolean-or-token st start)
  (define tok (scan-token st))
  (cond
    [(member tok '("#t" "#true")) (atom-stx #t (r-loc st start))]
    [(member tok '("#f" "#false")) (atom-stx #f (r-loc st start))]
    [(string=? tok "#") (atom-stx (string->symbol "#") (r-loc st start))]
    [else (token->atom st start tok)]))

(define (read-dispatch st start)
  (define c1 (r-peek st 1))
  (cond
    [(eqv? c1 #\() (r-next! st) (read-vector-datum st start)]
    [(starts-with? st "#u8(")
     (skip-string! st "#u8")
     (read-bytevector-datum st start)]
    [(starts-with? st "#vu8(")
     (skip-string! st "#vu8")
     (read-bytevector-datum st start)]
    [(eqv? c1 #\\) (r-next! st) (r-next! st) (read-char-datum st start)]
    [(or (eqv? c1 #\t) (eqv? c1 #\f))
     (read-boolean-or-token st start)]
    [else (read-boolean-or-token st start)]))

(define (read-sharp-sequence st start head what check-element)
  (r-next! st)
  (let loop ([rev '()])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (fail! st start "unterminated ~a" what)]
      [(eqv? c #\))
       (r-next! st)
       (form-stx head (reverse rev) (r-loc st start))]
      [(or (eqv? c #\]) (eqv? c #\}))
       (fail! st start "mismatched bracket in ~a" what)]
      [else
       (define d (read-datum st))
       (check-element d)
       (loop (cons d rev))])))

(define (read-vector-datum st start)
  (read-sharp-sequence st start vector-head "vector" (lambda (_d) (void))))

(define (read-bytevector-datum st start)
  (read-sharp-sequence
   st start bytes-head "bytevector"
   (lambda (d)
     (unless (and (stx? d) (exact-integer? (stx-e d))
                  (<= 0 (stx-e d) 255))
       (fail! st start "bytevector element must be an exact integer in 0..255")))))

(define (read-datum-forms in name policy #:start-offset [start-offset 0])
  (define st (rstate policy (port->string in) name 0 start-offset))
  (let loop ([acc '()])
    (skip-space! st)
    (if (r-eof? st)
        (reverse acc)
        (loop (cons (read-datum st) acc)))))

;; ---------------------------------------------------------------------------
;; policy-independent source scanning
;;
;; Mixed-language dispatch needs to split/read headers before selecting the
;; concrete language reader.  These helpers reuse the same lexer/parser rather
;; than maintaining a second hand-written scanner.

(define scanning-policy (reader-policy 'scan #t 'exact-integer))

(define (source-datum-spans src name)
  (define st (rstate scanning-policy src name 0 0))
  (let loop ([acc '()])
    (skip-space! st)
    (define start (rstate-pos st))
    (if (r-eof? st)
        (reverse acc)
        (begin
          (read-datum st)
          (loop (cons (cons start (rstate-pos st)) acc))))))

(define (read-leading-datum src name [start-offset 0])
  (define st (rstate scanning-policy src name 0 start-offset))
  (skip-space! st)
  (and (not (r-eof? st))
       (read-datum st)))
