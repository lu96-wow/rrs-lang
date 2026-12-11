#lang racket/base
(require "../types/api.rkt")

;; 01 §2: a source reader producing syntax objects with exact srcloc.
;;
;; The reader is deliberately self-contained (it does not rely on Racket's
;; syntax objects).  It accepts the v1 datum domain: symbols, exact integers,
;; strings, chars, booleans, bytes, proper/improper lists, vectors, quote
;; sugar, line/block/datum comments.

(provide
 read-syntax-all
 read-syntax-string
 read-syntax-port
 read-syntax-file
 (struct-out reader-error))

(require racket/port
         "../common/api.rkt"
         "../common/api.rkt")

(struct reader-error exn:fail (srcloc) #:transparent)

(struct rstate (src name pos) #:mutable)

;; ---------------------------------------------------------------------------
;; public entry points

(define (read-syntax-string str [name '<string>])
  (read-syntax-all (rstate str name 0)))

(define (read-syntax-port in [name '<port>])
  (read-syntax-all (rstate (port->string in) name 0)))

(define (read-syntax-file path)
  (define p (if (path? path) path (string->path path)))
  (call-with-input-file p
    (lambda (in) (read-syntax-port in (path->string p)))))

(define (read-syntax-all st)
  (let loop ([acc '()])
    (define d (read-datum st #:allow-eof? #t))
    (if (eof-object? d)
        (reverse acc)
        (loop (cons d acc)))))

;; ---------------------------------------------------------------------------
;; input cursor

(define (r-peek st [k 0])
  (define p (+ (rstate-pos st) k))
  (and (< p (string-length (rstate-src st)))
       (string-ref (rstate-src st) p)))

(define (r-next! st)
  (define c (r-peek st))
  (when (char? c) (set-rstate-pos! st (add1 (rstate-pos st))))
  c)

(define (r-eof? st) (>= (rstate-pos st) (string-length (rstate-src st))))

(define (r-loc st start [source-name (rstate-name st)])
  (srcloc source-name start (rstate-pos st)))

(define (reader-fail st start fmt . args)
  (raise (reader-error (apply format fmt args)
                       (current-continuation-marks)
                       (r-loc st start))))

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
       (r-next! st) (r-next! st)
       (skip-block-comment! st 1)
       (loop)]
      [(and (eqv? c #\#) (eqv? (r-peek st 1) #\;))
       (r-next! st) (r-next! st)
       (skip-space! st)
       (when (eof-object? (read-datum st #:allow-eof? #t))
         (reader-fail st (- (rstate-pos st) 2) "datum comment at end of input"))
       (loop)]
      [else (void)])))

(define (skip-block-comment! st depth)
  (cond
    [(r-eof? st) (reader-fail st 0 "unterminated block comment")]
    [else
     (define a (r-next! st))
     (define b (r-peek st))
     (cond
       [(and (eqv? a #\|) (eqv? b #\#))
        (r-next! st)
        (unless (= depth 1) (skip-block-comment! st (sub1 depth)))]
       [(and (eqv? a #\#) (eqv? b #\|))
        (r-next! st)
        (skip-block-comment! st (add1 depth))]
       [else (skip-block-comment! st depth)])]))

;; read-datum : rstate #:allow-eof? boolean -> syntax | eof
;; ---------------------------------------------------------------------------
;; datum reader trunk

(define (read-datum st #:allow-eof? [allow-eof? #f])
  (skip-space! st)
  (define start (rstate-pos st))
  (define c (r-peek st))
  (cond
    [(not c)
     (if allow-eof?
         eof
         (reader-fail st start "unexpected end of input"))]
    [(or (eqv? c #\() (eqv? c #\[) (eqv? c #\{))
     (read-list-datum st start)]
    [(or (eqv? c #\)) (eqv? c #\]) (eqv? c #\}))
     (reader-fail st start "unexpected closing bracket")]
    [(eqv? c #\') (r-next! st) (read-quote-sugar st start 'quote)]
    [(eqv? c #\`) (r-next! st) (read-quote-sugar st start 'quasiquote)]
    [(eqv? c #\,)
     (r-next! st)
     (if (eqv? (r-peek st) #\@)
         (begin (r-next! st) (read-quote-sugar st start 'unquote-splicing))
         (read-quote-sugar st start 'unquote))]
    [(eqv? c #\") (read-string-datum st start)]
    [(eqv? c #\|) (read-escaped-symbol st start)]
    [(eqv? c #\#) (read-dispatch st start)]
    [else (read-token-datum st start)]))

;; ---------------------------------------------------------------------------
;; composite readers

(define (read-quote-sugar st start sym)
  (define d (read-datum st))
  (define loc (r-loc st start))
  (define qid (stx sym (stx-scopes d) loc '()))
  (define nil (stx '() (stx-scopes d) loc '()))
  (define tail (stx (cons d nil) (stx-scopes d) loc '()))
  (stx (cons qid tail) (stx-scopes d) loc '()))

(define (read-list-datum st start)
  (define open-ch (r-next! st)) ; opening bracket
  (define close-ch
    (case open-ch
      [(#\() #\)]
      [(#\[) #\]]
      [(#\{) #\}]
      [else (reader-fail st start "expected opening bracket, got ~a" open-ch)]))
  (let loop ([rev '()] [last-loc start])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (reader-fail st start "unterminated list")]
      [(eqv? c close-ch)
       (r-next! st)
       (define loc (r-loc st start))
       (build-list-syntax rev (stx '() empty-scope-set loc '()) loc)]
      [(or (eqv? c #\)) (eqv? c #\]) (eqv? c #\})) ; wrong closer
       (reader-fail st (rstate-pos st) "mismatched closing bracket: expected ~a, got ~a"
                    close-ch c)]
      [else
       (define d (read-datum st))
       (cond
         ;; A bare dot introduces an improper tail.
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
          (build-list-syntax rev tail loc)]
         [else (loop (cons d rev) (stx-srcloc d))])])))

(define (build-list-syntax rev tail loc)
  (for/fold ([out tail]) ([x (in-list rev)])
    (stx (cons x out) (stx-scopes x) loc '())))

(define (read-string-datum st start)
  (r-next! st)
  (define chars '())
  (let loop ([acc '()])
    (define c (r-next! st))
    (cond
      [(not c) (reader-fail st start "unterminated string")]
      [(eqv? c #\")
       (define loc (r-loc st start))
       (stx (list->string (reverse acc)) empty-scope-set loc '())]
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
       (stx (string->symbol (list->string (reverse acc)))
            empty-scope-set (r-loc st start) '())]
      [(eqv? c #\\)
       (define e (r-next! st))
       (unless e (reader-fail st start "unterminated |symbol|"))
       (loop (cons e acc))]
      [else (loop (cons c acc))])))

;; ---------------------------------------------------------------------------
;; atomic / dispatch readers

(define (read-token-datum st start)
  (define tok (scan-token st))
  (cond
    [(string=? tok ".") (stx '|.| empty-scope-set (r-loc st start) '())]
    [(string=? tok "") (reader-fail st start "unexpected character")]
    [else
     (define n (string->number tok))
     (cond
       [(and n (exact-integer? n))
        (unless (fixnum? n)
          (reader-fail st start "integer literal out of fixnum range: ~a" tok))
        (stx n empty-scope-set (r-loc st start) '())]
       [(and n (not (exact-integer? n)))
        (reader-fail st start "v1 only supports fixnum literals: ~a" tok)]
       [else (stx (string->symbol tok) empty-scope-set (r-loc st start) '())])]))

(define (scan-token st)
  (let loop ([acc '()])
    (define c (r-peek st))
    (if (delimiter? c)
        (list->string (reverse acc))
        (begin (r-next! st) (loop (cons c acc))))))

(define (read-dispatch st start)
  ;; At `start`, the current char is #.
  (define c1 (r-peek st 1))
  (cond
    [(eqv? c1 #\() (r-next! st) (read-vector-datum st start)]
    [(and (eqv? c1 #\u)
          (eqv? (r-peek st 2) #\8)
          (eqv? (r-peek st 3) #\())
     (r-next! st) (r-next! st) (r-next! st)
     (read-bytevector-datum st start)]
    [(and (eqv? c1 #\v)
          (eqv? (r-peek st 2) #\u)
          (eqv? (r-peek st 3) #\8)
          (eqv? (r-peek st 4) #\())
     (r-next! st) (r-next! st) (r-next! st) (r-next! st)
     (read-bytevector-datum st start)]
    [(eqv? c1 #\\) (r-next! st) (r-next! st) (read-char-datum st start)]
    [(eqv? c1 #\t)
     (define tok (scan-token st))
     (cond [(member tok '("#t" "#true")) (stx #t empty-scope-set (r-loc st start) '())]
           [else (stx (string->symbol tok) empty-scope-set (r-loc st start) '())])]
    [(eqv? c1 #\f)
     (define tok (scan-token st))
     (cond [(member tok '("#f" "#false")) (stx #f empty-scope-set (r-loc st start) '())]
           [else (stx (string->symbol tok) empty-scope-set (r-loc st start) '())])]
    [else
     (define tok (scan-token st))
     (define n (string->number tok))
     (cond
       [(and n (exact-integer? n))
        (unless (fixnum? n)
          (reader-fail st start "integer literal out of fixnum range: ~a" tok))
        (stx n empty-scope-set (r-loc st start) '())]
       [(and n (not (exact-integer? n)))
        (reader-fail st start "v1 only supports fixnum literals: ~a" tok)]
       [else (stx (string->symbol tok) empty-scope-set (r-loc st start) '())])]))

(define (read-vector-datum st start)
  ;; Current char is `(` (already consumed `#`).
  (r-next! st)
  (define elems
    (let loop ([acc '()])
      (skip-space! st)
      (define c (r-peek st))
      (cond
        [(not c) (reader-fail st start "unterminated vector")]
        [(eqv? c #\))
         (r-next! st)
         (reverse acc)]
        [(or (eqv? c #\]) (eqv? c #\}))
         (reader-fail st start "mismatched bracket in vector")]
        [else (loop (cons (read-datum st) acc))])))
  (stx (list->vector elems) empty-scope-set (r-loc st start) '()))

(define (read-bytevector-datum st start)
  ;; Current char is `(` (already consumed `#u8`/`#vu8`).
  (r-next! st)
  (define elems
    (let loop ([acc '()])
      (skip-space! st)
      (define c (r-peek st))
      (cond
        [(not c) (reader-fail st start "unterminated bytevector")]
        [(eqv? c #\))
         (r-next! st)
         (reverse acc)]
        [else
         (define d (read-datum st))
         (unless (and (stx? d) (exact-integer? (stx-e d))
                      (<= 0 (stx-e d) 255))
           (reader-fail st start "bytevector element must be an exact integer in 0..255"))
         (loop (cons (stx-e d) acc))])))
  (stx (list->bytes elems) empty-scope-set (r-loc st start) '()))

(define (read-char-datum st start)
  ;; Current position is just after `#\`.
  (define c (r-peek st))
  (cond
    [(not c) (reader-fail st start "unterminated character literal")]
    [(and (delimiter? c) (not (char-whitespace? c)))
     (r-next! st)
     (stx c empty-scope-set (r-loc st start) '())]
    [else
     (define tok (scan-token st))
     (define ch
       (cond
         [(string=? tok "space") #\space]
         [(string=? tok "newline") #\newline]
         [(string=? tok "tab") #\tab]
         [(string=? tok "return") #\return]
         [(string=? tok "nul") #\nul]
         [(string=? tok "null") #\nul]
         [(string=? tok "altmode") #\u001b]
         [(string=? tok "backspace") #\backspace]
         [(string=? tok "delete") #\u007f]
         [(string=? tok "escape") #\u001b]
         [(string=? tok "alarm") #\u0007]
         [(string=? tok "vtab") #\u000b]
         [(string=? tok "page") #\u000c]
         [(and (> (string-length tok) 1) (eqv? (string-ref tok 0) #\u)
               (string->number (substring tok 1) 16))
          => (lambda (n) (integer->char n))]
         [(= (string-length tok) 1) (string-ref tok 0)]
         [else (reader-fail st start "unknown character name: #\\~a" tok)]))
     (stx ch empty-scope-set (r-loc st start) '())]))
