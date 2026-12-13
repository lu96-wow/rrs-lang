#lang racket/base

;; spec/reader/dump.rkt — raw token -> core s-exp, per language.

(require "../../common/api.rkt" "reader.rkt" "example.rkt")

(define (show label raw stx)
  (printf "~a\n  raw:  ~s\n  core: ~s\n\n" label
          (raw->datum raw) (core->datum (stx->datum stx))))

(show "rt   '()" raw-quote-nil rt-quote-nil)
(show "rt   'x" raw-quote-x rt-quote-x)
(show "rt   '(1 2)" raw-quote-list rt-quote-list)
(show "rt   #\\A" raw-char-A rt-char-A)
(show "rt   #\\wow" raw-char-wow rt-char-wow)
(show "rt   \"abc\"" raw-string-abc rt-string-abc)
(show "rt   #(1 2)" raw-vector-12 rt-vector-12)
(show "rt   #u8(1 2)" raw-bytes-12 rt-bytes-12)
(show "sch  #\\A" raw-char-A scheme-char-A)
(show "sch  #\\wow" raw-char-wow scheme-char-wow)
(show "sch  \"abc\"" raw-string-abc scheme-string-abc)
