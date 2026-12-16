#lang racket/base

;; rt surface datum reader: cursor, comments, tokens, literals, and dispatch.

(provide read-datum
         read-datum-forms
         current-reader-allow-quote?)

(require (for-syntax racket/base "../../../common/compiler-site.rkt")
         racket/list
         racket/port
         "../../../common/api.rkt"
         "../../../common/compiler-site.rkt"
         "error.rkt"
         "syntax.rkt")

;; ---------------------------------------------------------------------------
;; cursor

(struct rstate (src name pos) #:mutable)

(define (r-peek st [k 0])
  (define p (+ (rstate-pos st) k))
  (and (< p (string-length (rstate-src st)))
       (string-ref (rstate-src st) p)))

(define (r-next! st)
  (define c (r-peek st))
  (when (char? c) (set-rstate-pos! st (add1 (rstate-pos st))))
  c)

(define (r-eof? st) (>= (rstate-pos st) (string-length (rstate-src st))))

(define (r-loc st start)
  (srcloc (rstate-name st) start (rstate-pos st)))

(define (reader-fail* st start fmt args site)
  (raise-reader-error* (apply format fmt args) (r-loc st start) site))

(define-syntax (reader-fail stx)
  (syntax-case stx ()
    [(_ st start fmt arg ...)
     #`(reader-fail* st start fmt (list arg ...)
                     (quote #,(syntax->compiler-site stx)))]))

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
         (reader-fail st (- (rstate-pos st) 2) "datum comment at end of input"))
       (void (read-datum st))
       (loop)]
      [else (void)])))

(define (skip-block-comment! st start depth)
  (cond
    [(r-eof? st) (reader-fail st start "unterminated block comment")]
    [else
     (define a (r-next! st))
     (define b (r-peek st))
     (cond
       [(and (eqv? a #\|) (eqv? b #\#))
        (r-next! st)
        (unless (= depth 1) (skip-block-comment! st start (sub1 depth)))]
       [(and (eqv? a #\#) (eqv? b #\|))
        (r-next! st)
        (skip-block-comment! st start (add1 depth))]
       [else (skip-block-comment! st start depth)])]))

;; ---------------------------------------------------------------------------
;; datum reader

;; Reader policy knob: rt keeps quote/quasiquote rejected; scheme enables it.
(define current-reader-allow-quote? (make-parameter #f))

(define (read-quoted-datum st start c)
  (r-next! st)
  (define head
    (case c
      [(#\') 'quote]
      [(#\`) 'quasiquote]
      [(#\,)
       (if (eqv? (r-peek st) #\@)
           (begin (r-next! st) 'unquote-splicing)
           'unquote)]
      [else (reader-fail st start "bad quote prefix: ~a" c)]))
  (define d (read-datum st))
  (form-stx head (list d) (r-loc st start)))

(define (read-datum st)
  (skip-space! st)
  (define start (rstate-pos st))
  (define c (r-peek st))
  (cond
    [(not c) (reader-fail st start "unexpected end of input")]
    [(or (eqv? c #\() (eqv? c #\[) (eqv? c #\{))
     (read-list-datum st start)]
    [(or (eqv? c #\)) (eqv? c #\]) (eqv? c #\}))
     (reader-fail st start "unexpected closing bracket")]
    [(memv c '(#\' #\` #\,))
     (if (current-reader-allow-quote?)
         (read-quoted-datum st start c)
         (reader-fail st start
                      "rt does not support quote/quasiquote syntax: ~a" c))]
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
      [else (reader-fail st start "expected opening bracket, got ~a" open-ch)]))
  (let loop ([rev '()])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (reader-fail st start "unterminated list")]
      [(eqv? c close-ch)
       (r-next! st)
       (define loc (r-loc st start))
       (spine-stx rev (nil-stx loc) loc)]
      [(or (eqv? c #\)) (eqv? c #\]) (eqv? c #\}))
       (reader-fail st (rstate-pos st) "mismatched closing bracket: expected ~a, got ~a"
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
            (reader-fail st (rstate-pos st)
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
    [(string=? tok "") (reader-fail st start "unexpected character")]
    [(string=? tok ".") (atom-stx '|.| (r-loc st start))]
    [else
     (define n (string->number tok))
     (cond
       [(not n) (atom-stx (string->symbol tok) (r-loc st start))]
       [(not (exact-integer? n))
        (reader-fail st start "only fixnum integer literals are supported: ~a" tok)]
       [(not (fixnum? n))
        (reader-fail st start "integer literal out of fixnum range: ~a" tok)]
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
      [(not c) (reader-fail st start "unterminated string")]
      [(eqv? c #\")
       (define bs (string->bytes/utf-8 (list->string (reverse acc))))
       (form-stx string-head
                 (for/list ([b (in-bytes bs)]) (atom-stx b (r-loc st start)))
                 (r-loc st start))]
      [(eqv? c #\\)
       (define e (r-next! st))
       (unless e (reader-fail st start "unterminated string escape"))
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
           [else (reader-fail st start "unknown string escape: \\~a" e)]))
       (loop (cons decoded acc))]
      [else (loop (cons c acc))])))

(define (read-escaped-symbol st start)
  (r-next! st)
  (let loop ([acc '()])
    (define c (r-next! st))
    (cond
      [(not c) (reader-fail st start "unterminated |symbol|")]
      [(eqv? c #\|)
       (atom-stx (string->symbol (list->string (reverse acc))) (r-loc st start))]
      [(eqv? c #\\)
       (define e (r-next! st))
       (unless e (reader-fail st start "unterminated |symbol|"))
       (loop (cons e acc))]
      [else (loop (cons c acc))])))

(define (char-form-stx name loc)
  (form-stx char-head (list (atom-stx name loc)) loc))

(define (read-char-datum st start)
  ;; Current position is just after `#\`.
  (define c (r-peek st))
  (cond
    [(not c) (reader-fail st start "unterminated character literal")]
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
       (reader-fail st start "empty character literal"))
     ;; Keep the surface name.  `wow`, `space`, `A`, `x41` are all payloads for
     ;; the language layer; this reader does not call char->integer.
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
  ;; Current character is `#`.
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
  ;; Current char is `(`; the `#<prefix>` part was already consumed.
  (r-next! st)
  (let loop ([rev '()])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (reader-fail st start "unterminated ~a" what)]
      [(eqv? c #\))
       (r-next! st)
       (form-stx head (reverse rev) (r-loc st start))]
      [(or (eqv? c #\]) (eqv? c #\}))
       (reader-fail st start "mismatched bracket in ~a" what)]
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
       (reader-fail st start
                    "bytevector element must be an exact integer in 0..255")))))

(define (read-datum-forms in name)
  (define st (rstate (port->string in) name 0))
  (let loop ([acc '()])
    (skip-space! st)
    (if (r-eof? st)
        (reverse acc)
        (loop (cons (read-datum st) acc)))))
