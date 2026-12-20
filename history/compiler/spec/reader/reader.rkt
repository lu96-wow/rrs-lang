#lang racket/base

;; spec/reader.rkt — language reader normalization to core s-exp.
;;
;; REFERENCE MODEL, not a shared library.  The compiler ships no shared
;; default reader; each language reader is written independently and does not
;; have to call anything here.  This file fixes the
;; target shape and the normalization table so different languages agree on
;; what "core s-exp" means.
;;
;; The reader layer is per language.  It consumes raw tokens (the tokenizer is
;; language-specific too) and produces syntax whose datum is ONLY:
;;
;;   core-datum := nil | symbol | integer | boolean | (core-datum . core-datum)
;;
;; Standard Lisp: `nil` is the empty list, and every list (code and data) is a
;; pair chain terminated by `nil`.  So `(1 2)` is `(1 . (2 . nil))`, and `'()`
;; normalizes to `nil` directly (not `(#%quote nil)`).  There is no separate
;; host `'()`: the reader never produces it.  `core->datum` is only a display
;; view that renders a nil-terminated chain as a proper list.  Strings,
;; characters, bytes, vectors and quote sugar are gone: every one of them
;; becomes a form headed by a reserved `#%` name.  Those `#%...` forms are
;; explicit compiler-evaluation forms, not macros; evaluating them produces
;; atoms (char / string / bytevector / vector / quoted datum).
;;
;; `#%`-prefixed names are reserved: reader-introduced heads cannot be
;; shadowed by user bindings.  Core sugar heads are fixed (#%quote,
;; #%quasiquote, ...); language-specific heads (chars, strings, vectors) are
;; data in `reader-spec`, so two languages can normalize the same source
;; differently without touching the expander.
;;
;; A reader spec also lists the modules the reader injects into the module
;; header.  Those modules provide language macros such as `cond`; the
;; `#%...` forms themselves are evaluated by the core, not provided as macros.
;;
;; `reader-spec` is a design table, not a required input: a language reader can
;; hard-code its own choices.
;;
;; The syntax spine is nil-terminated, and `common/syntax.rkt` now has
;; `syntax-nil?` / `syntax-end?` / `make-syntax-nil`; list traversal uses
;; `syntax-end?`, construction uses `make-syntax-list` (nil tail).  `stx->datum`
;; is a host view: it renders nil-terminated chains as proper host lists.

(provide (struct-out raw)
         (struct-out reader-spec)
         core-datum?
         core->datum
         normalize
         raw->datum
         reader-spec->datum)

(require "../../common/api.rkt")

;; ---------------------------------------------------------------------------
;; raw tokens (the tokenizer's output; deliberately language-neutral data)

(struct raw (kind payload loc) #:transparent)
;; kind    : symbol | integer | boolean | nil | list
;;         | quote | quasiquote | unquote | unquote-splicing
;;         | char | string | bytes | vector
;; payload :
;;   symbol                    -> symbol
;;   integer                   -> integer
;;   boolean                   -> boolean
;;   nil                       -> #f
;;   list                      -> (listof raw)
;;   quote/...                 -> raw
;;   char                      -> char-spec
;;   string                    -> (listof byte)   ; already encoded
;;   bytes                     -> (listof byte)
;;   vector                    -> (listof raw)
;; loc     : srcloc | #f
;;
;; char-spec : symbol | integer
;;   A language tokenizer decides how much of a character literal it resolves.
;;   It may pass the surface name through (`wow`, `space`, `A`), or it may
;;   already encode a numeric code point.  The reader must NOT call
;;   char->integer: character semantics are language-specific.

(define (raw->datum r)
  (define k (raw-kind r))
  (define p (raw-payload r))
  (case k
    [(symbol) p]
    [(integer) p]
    [(boolean) p]
    [(nil) 'nil]
    [(list) (foldr cons 'nil (map raw->datum p))]
    [(quote) (list 'quote (raw->datum p))]
    [(quasiquote) (list 'quasiquote (raw->datum p))]
    [(unquote) (list 'unquote (raw->datum p))]
    [(unquote-splicing) (list 'unquote-splicing (raw->datum p))]
    [(char) (list 'char p)]
    [(string) (list 'string p)]
    [(bytes) (list 'bytes p)]
    [(vector) (cons 'vector (map raw->datum p))]
    [else (error 'raw->datum "unknown raw kind: ~a" k)]))

;; ---------------------------------------------------------------------------
;; reader spec (the language difference is data)

(struct reader-spec
  (lang
   quote-head quasiquote-head unquote-head unquote-splicing-head
   char-head string-head bytes-head vector-head
   inject-requires)
  #:transparent)
;; heads          : symbols; `#%`-prefixed by convention
;; inject-requires: (listof module-path)

(define (reader-spec->datum s)
  (list 'reader-spec
        (reader-spec-lang s)
        (list 'heads
              (reader-spec-quote-head s)
              (reader-spec-quasiquote-head s)
              (reader-spec-unquote-head s)
              (reader-spec-unquote-splicing-head s)
              (reader-spec-char-head s)
              (reader-spec-string-head s)
              (reader-spec-bytes-head s)
              (reader-spec-vector-head s))
        (list 'inject-requires (reader-spec-inject-requires s))))

;; ---------------------------------------------------------------------------
;; core datum

;; `nil` is a symbol and the terminator of every list.  A host `'()` is not a
;; core datum: the reader never produces it.
(define (core-datum? d)
  (cond
    [(symbol? d) #t]
    [(integer? d) #t]
    [(boolean? d) #t]
    [(pair? d) (and (core-datum? (car d)) (core-datum? (cdr d)))]
    [else #f]))

;; Display view: render a nil-terminated chain as a proper list.  The syntax
;; representation uses the host empty list as its terminator; `nil` remains an
;; ordinary datum symbol.
(define (core->datum d)
  (cond
    [(eq? d 'nil) 'nil]
    [(null? d) '()]
    [(pair? d)
     (let loop ([d d] [acc '()])
       (cond
         [(or (eq? d 'nil) (null? d)) (reverse acc)]
         [(pair? d) (loop (cdr d) (cons (core->datum (car d)) acc))]
         [else
          (let build ([acc acc] [tail (core->datum d)])
            (if (null? acc)
                tail
                (build (cdr acc) (cons (car acc) tail))))]))]
    [else d]))

;; ---------------------------------------------------------------------------
;; normalization

(define (atom-stx d loc)
  (stx d empty-scope-set loc (hash)))

(define (nil-stx loc)
  (atom-stx '() loc))

;; Build a Lisp list: elems in order, then `tail` (normally nil-stx).
(define (chain-stx elems tail loc)
  (for/fold ([out tail]) ([x (in-list (reverse elems))])
    (stx (cons x out) empty-scope-set loc (hash))))

(define (form-stx head args loc)
  (chain-stx (cons (atom-stx head loc) args) (nil-stx loc) loc))

(define (self-evaluating-core? d)
  (or (integer? d) (boolean? d) (null? d) (eq? d 'nil)))

(define (normalize r spec)
  (define loc (raw-loc r))
  (define payload (raw-payload r))
  (case (raw-kind r)
    [(symbol) (atom-stx payload loc)]
    [(integer) (atom-stx payload loc)]
    [(boolean) (atom-stx payload loc)]
    [(nil) (nil-stx loc)]
    [(list) (chain-stx (map (lambda (x) (normalize x spec)) payload)
                       (nil-stx loc) loc)]
    [(quote)
     ;; '() / '5 / '#t / 'nil are already values; only symbols and pairs need
     ;; a quote form.
     (define d (normalize payload spec))
     (if (self-evaluating-core? (stx-e d))
         d
         (form-stx (reader-spec-quote-head spec) (list d) loc))]
    [(quasiquote) (form-stx (reader-spec-quasiquote-head spec)
                            (list (normalize payload spec)) loc)]
    [(unquote) (form-stx (reader-spec-unquote-head spec)
                         (list (normalize payload spec)) loc)]
    [(unquote-splicing) (form-stx (reader-spec-unquote-splicing-head spec)
                                  (list (normalize payload spec)) loc)]
    [(char) (form-stx (reader-spec-char-head spec)
                      (list (atom-stx payload loc)) loc)]
    [(string) (form-stx (reader-spec-string-head spec)
                        (map (lambda (b) (atom-stx b loc)) payload) loc)]
    [(bytes) (form-stx (reader-spec-bytes-head spec)
                       (map (lambda (b) (atom-stx b loc)) payload) loc)]
    [(vector) (form-stx (reader-spec-vector-head spec)
                        (map (lambda (x) (normalize x spec)) payload) loc)]
    [else (error 'normalize "unknown raw kind: ~a" (raw-kind r))]))
