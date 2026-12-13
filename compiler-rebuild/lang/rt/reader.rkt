#lang racket/base

;; rt language reader.
;;
;; This is an independent reader: it has its own tokenizer and does not call
;; the compiler's default reader.  It normalizes every surface datum directly
;; into core s-exp:
;;
;;   core-datum := nil | symbol | integer | boolean | pair
;;
;; Non-uniform surface forms do not survive:
;;
;;   "abc"   -> (#%bytes 97 98 99)
;;   #\A     -> (#%utf8 A)
;;   #\wow   -> (#%utf8 wow)
;;   #(1 2)  -> (#%vector 1 2)
;;   #u8(1 2)-> (#%bytes 1 2)
;;   #x10    -> 16                 ; integer atom
;;   'x      -> (#%quote x)
;;   '()     -> nil
;;
;; `#%...` forms are explicit compiler-evaluation forms, not macros.  The
;; generic expander leaves them opaque; the core evaluator turns them into
;; atoms.  Character payloads keep the surface name; the language layer decides
;; what a name such as `wow` means.
;;
;; A module form is rewritten before it reaches the expander: the reader
;; injects `(require rt-syntax)` as an ordinary require form.

(provide read-program-string
         read-program-syntax
         rt-reader-spec)

(require racket/list
         racket/port
         "../../common/api.rkt")

;; The language difference is data.  The front end never consults this table.
(struct reader-spec
  (lang quote-head quasiquote-head unquote-head unquote-splicing-head
        char-head string-head bytes-head vector-head inject-requires)
  #:transparent)

(define rt-reader-spec
  (reader-spec 'rt
               '#%quote '#%quasiquote '#%unquote '#%unquote-splicing
               '#%utf8 '#%bytes '#%bytes '#%vector
               '(rt-syntax)))

(struct reader-error exn:fail (srcloc) #:transparent)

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

(define (reader-fail st start fmt . args)
  (raise (reader-error (apply format fmt args)
                       (current-continuation-marks)
                       (r-loc st start))))

;; ---------------------------------------------------------------------------
;; core syntax construction

(define (atom-stx d loc)
  (stx d empty-scope-set loc (hash)))

(define (nil-stx loc)
  (make-syntax-nil empty-scope-set loc))

(define (chain-stx elems tail loc)
  (for/fold ([out tail]) ([x (in-list (reverse elems))])
    (stx (cons x out) empty-scope-set loc (hash))))

(define (form-stx head args loc)
  (chain-stx (cons (atom-stx head loc) args) (nil-stx loc) loc))

(define (self-evaluating-core? d)
  (or (exact-integer? d) (boolean? d) (eq? d 'nil)))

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
       (when (r-eof? st)
         (reader-fail st (- (rstate-pos st) 2) "datum comment at end of input"))
       (void (read-datum st))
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

;; ---------------------------------------------------------------------------
;; datum reader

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
    [(eqv? c #\') (r-next! st) (read-quote-sugar st start (reader-spec-quote-head rt-reader-spec))]
    [(eqv? c #\`) (r-next! st) (read-quote-sugar st start (reader-spec-quasiquote-head rt-reader-spec))]
    [(eqv? c #\,)
     (r-next! st)
     (if (eqv? (r-peek st) #\@)
         (begin (r-next! st)
                (read-quote-sugar st start (reader-spec-unquote-splicing-head rt-reader-spec)))
         (read-quote-sugar st start (reader-spec-unquote-head rt-reader-spec)))]
    [(eqv? c #\") (read-string-datum st start)]
    [(eqv? c #\|) (read-escaped-symbol st start)]
    [(eqv? c #\#) (read-dispatch st start)]
    [else (read-token-datum st start)]))

(define (read-quote-sugar st start head)
  (define d (read-datum st))
  (define loc (r-loc st start))
  (if (and (eq? head (reader-spec-quote-head rt-reader-spec))
           (self-evaluating-core? (stx-e d)))
      d
      (form-stx head (list d) loc)))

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
       (chain-stx (reverse rev) (nil-stx loc) loc)]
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
          (chain-stx (reverse rev) tail loc)]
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
       [(and n (exact-integer? n))
        (unless (fixnum? n)
          (reader-fail st start "integer literal out of fixnum range: ~a" tok))
        (atom-stx n (r-loc st start))]
       [(and n (not (exact-integer? n)))
        (reader-fail st start "only fixnum integer literals are supported: ~a" tok)]
       [else (atom-stx (string->symbol tok) (r-loc st start))])]))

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
       (form-stx (reader-spec-string-head rt-reader-spec)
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
     (form-stx (reader-spec-char-head rt-reader-spec)
               (list (atom-stx name (r-loc st start)))
               (r-loc st start))]
    [else
     (define tok (scan-token st))
     (when (string=? tok "")
       (reader-fail st start "empty character literal"))
     ;; Keep the surface name.  `wow`, `space`, `A`, `x41` are all payloads for
     ;; the language layer; this reader does not call char->integer.
     (form-stx (reader-spec-char-head rt-reader-spec)
               (list (atom-stx (string->symbol tok) (r-loc st start)))
               (r-loc st start))]))

;; ---------------------------------------------------------------------------
;; dispatch

(define (read-dispatch st start)
  ;; Current character is `#`.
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
     (cond [(member tok '("#t" "#true")) (atom-stx #t (r-loc st start))]
           [else (atom-stx (string->symbol tok) (r-loc st start))])]
    [(eqv? c1 #\f)
     (define tok (scan-token st))
     (cond [(member tok '("#f" "#false")) (atom-stx #f (r-loc st start))]
           [else (atom-stx (string->symbol tok) (r-loc st start))])]
    [else
     (define tok (scan-token st))
     (cond
       [(string=? tok "#") (atom-stx (string->symbol "#") (r-loc st start))]
       [else (token->atom st start tok)])]))

(define (read-vector-datum st start)
  ;; Current char is `(`; `#` already consumed.
  (r-next! st)
  (let loop ([acc '()])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (reader-fail st start "unterminated vector")]
      [(eqv? c #\))
       (r-next! st)
       (form-stx (reader-spec-vector-head rt-reader-spec)
                 (reverse acc) (r-loc st start))]
      [(or (eqv? c #\]) (eqv? c #\}))
       (reader-fail st start "mismatched bracket in vector")]
      [else (loop (cons (read-datum st) acc))])))

(define (read-bytevector-datum st start)
  ;; Current char is `(`; `#u8` / `#vu8` already consumed.
  (r-next! st)
  (let loop ([acc '()])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (reader-fail st start "unterminated bytevector")]
      [(eqv? c #\))
       (r-next! st)
       (form-stx (reader-spec-bytes-head rt-reader-spec)
                 (reverse acc) (r-loc st start))]
      [else
       (define d (read-datum st))
       (unless (and (stx? d) (exact-integer? (stx-e d))
                    (<= 0 (stx-e d) 255))
         (reader-fail st start "bytevector element must be an exact integer in 0..255"))
       (loop (cons d acc))])))

;; ---------------------------------------------------------------------------
;; top-level module injection

(define (normalize-top-form s)
  (define elems (syntax-list-elements s))
  (cond
    [(and elems
          (>= (length elems) 4)
          (symbol? (stx-e (car elems)))
          (eq? (stx-e (car elems)) 'module))
     (define loc (stx-srcloc s))
     (define header (take elems 3))
     (define body (drop elems 3))
     (define injected
       (form-stx 'require
                 (for/list ([m (in-list (reader-spec-inject-requires rt-reader-spec))])
                   (atom-stx m loc))
                 loc))
     (chain-stx (append header (list injected) body) (nil-stx loc) loc)]
    [else s]))

(define (read-program-syntax in [name '<rt>])
  (define st (rstate (port->string in) name 0))
  (let loop ([acc '()])
    (skip-space! st)
    (if (r-eof? st)
        (reverse acc)
        (loop (cons (normalize-top-form (read-datum st)) acc)))))

(define (read-program-string str [name '<rt>])
  (read-program-syntax (open-input-string str) name))
