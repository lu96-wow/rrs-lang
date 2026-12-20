#lang racket/base

;; spec/reader/example.rkt — rt and scheme reader specs over the same raw tokens.

(provide rt-reader-spec scheme-reader-spec
         raw-quote-nil raw-quote-x raw-quote-list
         raw-char-A raw-char-wow raw-string-abc
         raw-vector-12 raw-bytes-12
         rt-quote-nil rt-quote-x rt-quote-list
         rt-char-A rt-char-wow rt-string-abc
         rt-vector-12 rt-bytes-12
         scheme-quote-nil scheme-char-A scheme-char-wow scheme-string-abc)

(require "../../common/api.rkt"
         "reader.rkt")

;; ---------------------------------------------------------------------------
;; raw tokens (what a language tokenizer would hand over)

(define loc-nil (srcloc "sample" 0 2))
(define loc-x (srcloc "sample" 4 6))
(define loc-list (srcloc "sample" 4 9))
(define loc-char (srcloc "sample" 8 10))
(define loc-char-wow (srcloc "sample" 8 14))
(define loc-string (srcloc "sample" 12 17))
(define loc-vector (srcloc "sample" 19 23))
(define loc-bytes (srcloc "sample" 25 31))

(define raw-quote-nil (raw 'quote (raw 'nil #f loc-nil) loc-nil))
(define raw-quote-x (raw 'quote (raw 'symbol 'x loc-x) loc-x))
(define raw-quote-list
  (raw 'quote
       (raw 'list (list (raw 'integer 1 loc-list)
                        (raw 'integer 2 loc-list))
            loc-list)
       loc-list))
;; The tokenizer preserves the character surface name.  It does not decide a
;; code point; that is language-specific.
(define raw-char-A (raw 'char 'A loc-char))
(define raw-char-wow (raw 'char 'wow loc-char-wow))
;; "abc" is already encoded by the tokenizer: rt uses UTF-8 byte payloads
;; under #%string, distinct from numeric #%bytes; scheme may use codepoints.
(define raw-string-abc (raw 'string (list 97 98 99) loc-string))
(define raw-vector-12 (raw 'vector (list (raw 'integer 1 loc-vector)
                                         (raw 'integer 2 loc-vector))
                           loc-vector))
(define raw-bytes-12 (raw 'bytes (list 1 2) loc-bytes))

;; ---------------------------------------------------------------------------
;; the only language difference is this table

(define rt-reader-spec
  (reader-spec 'rt
               '#%quote '#%quasiquote '#%unquote '#%unquote-splicing
               '#%utf8 '#%string '#%bytes '#%vector
               '(rt-syntax)))

(define scheme-reader-spec
  (reader-spec 'scheme
               '#%quote '#%quasiquote '#%unquote '#%unquote-splicing
               '#%char '#%string '#%bytes '#%vector
               '(scheme-syntax)))

;; ---------------------------------------------------------------------------
;; normalized products

(define rt-quote-nil (normalize raw-quote-nil rt-reader-spec))
(define rt-quote-x (normalize raw-quote-x rt-reader-spec))
(define rt-quote-list (normalize raw-quote-list rt-reader-spec))
(define rt-char-A (normalize raw-char-A rt-reader-spec))
(define rt-char-wow (normalize raw-char-wow rt-reader-spec))
(define rt-string-abc (normalize raw-string-abc rt-reader-spec))
(define rt-vector-12 (normalize raw-vector-12 rt-reader-spec))
(define rt-bytes-12 (normalize raw-bytes-12 rt-reader-spec))

(define scheme-quote-nil (normalize raw-quote-nil scheme-reader-spec))
(define scheme-char-A (normalize raw-char-A scheme-reader-spec))
(define scheme-char-wow (normalize raw-char-wow scheme-reader-spec))
(define scheme-string-abc (normalize raw-string-abc scheme-reader-spec))
