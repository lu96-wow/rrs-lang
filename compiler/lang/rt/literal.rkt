#lang racket/base

;; Compiler evaluation of reader `#%...` forms into literal atoms.
;;
;; The generic macro expander keeps `#%...` opaque.  rt evaluates them here:
;;
;;   (#%utf8 spec)    -> (char n)
;;   (#%string b ...) -> (string b ...)     ; valid UTF-8 bytes
;;   (#%bytes b ...)  -> (bytes b ...)      ; 0..255
;;   (#%vector e ...) -> handled by parse as vector-literal
;;
;; There is no `#%quote` / `#%quasiquote` evaluation form: quote syntax is not
;; part of rt and is rejected by the rt reader as a syntax error.
;;
;; The result is printable s-exp; no Racket char/string/bytes object crosses
;; the pass boundary.

(provide compiler-form?
         eval-char-form
         eval-string-form
         eval-bytes-form
         char-form?
         string-form?
         bytes-form?
         vector-form?)

(require racket/list
         racket/string
         "../../common/api.rkt"
         "errors.rkt")

(define (compiler-form? s)
  (define h (and (pair? (stx-e s)) (car (stx-e s))))
  (and (identifier? h)
       (string-prefix? (symbol->string (stx-e h)) "#%")))

(define (head-is? s name)
  (define es (and (stx? s) (syntax-list-elements s)))
  (and es (identifier? (car es)) (eq? (stx-e (car es)) name)))

(define (char-form? s) (head-is? s '#%utf8))
(define (string-form? s) (head-is? s '#%string))
(define (bytes-form? s) (head-is? s '#%bytes))
(define (vector-form? s) (head-is? s '#%vector))

(define (form-elements s expected src)
  (define es (syntax-list-elements s))
  (unless (and es (identifier? (car es)) (eq? (stx-e (car es)) expected))
    (rt-fail 'rt-literal
             (format "expected (~a ...)" expected)
             (stx->datum s) src))
  es)

;; ---------------------------------------------------------------------------
;; character names

(define named-chars
  (list (cons 'space 32) (cons 'newline 10) (cons 'tab 9)
        (cons 'return 13) (cons 'nul 0) (cons 'null 0)
        (cons 'altmode 27) (cons 'backspace 8) (cons 'delete 127)
        (cons 'escape 27) (cons 'alarm 7) (cons 'vtab 11)
        (cons 'page 12)))

(define (valid-codepoint? n)
  (and (exact-integer? n) (<= 0 n #x10ffff)
       (not (<= #xd800 n #xdfff))))

(define (hex-string? s)
  (and (>= (string-length s) 2)
       (for/and ([c (in-string (substring s 1))])
         (or (char-numeric? c)
             (let ([l (char-downcase c)])
               (and (char>=? l #\a) (char<=? l #\f)))))))

(define (resolve-char-spec spec src)
  (cond
    [(exact-integer? spec)
     (if (valid-codepoint? spec)
         spec
         (rt-fail 'rt-literal (format "invalid character code point: ~a" spec) spec src))]
    [(symbol? spec)
     (define s (symbol->string spec))
     (cond
       [(assq spec named-chars) => cdr]
       [(and (hex-string? s)
             (string->number (substring s 1) 16))
        => (lambda (n)
             (if (valid-codepoint? n)
                 n
                 (rt-fail 'rt-literal
                          (format "invalid character code point: ~a" s) spec src)))]
       [(= 1 (string-length s)) (char->integer (string-ref s 0))]
       [else
        (rt-fail 'rt-literal
                 (format "unknown character name: #\\~a" s) spec src)])]
    [else (rt-fail 'rt-literal "bad #%utf8 payload" spec src)]))

(define (eval-char-form s src)
  (define es (form-elements s '#%utf8 src))
  (unless (= 2 (length es))
    (rt-fail 'rt-literal "expected (#%utf8 spec)" (stx->datum s) src))
  (list 'char (resolve-char-spec (stx-e (cadr es)) src)))

(define (byte-payloads es src)
  (for/list ([x (in-list es)])
    (define d (stx->datum x))
    (unless (and (exact-integer? d) (<= 0 d 255))
      (rt-fail 'rt-literal "byte payload must be an exact integer in 0..255" d src))
    d))

(define (eval-string-form s src)
  (define es (form-elements s '#%string src))
  (define bs (byte-payloads (cdr es) src))
  ;; A string literal is immutable UTF-8.  Reject invalid byte sequences at
  ;; the literal boundary rather than deferring an encoding error.
  (with-handlers ([exn:fail?
                   (lambda (_e)
                     (rt-fail 'rt-literal "invalid UTF-8 string literal" bs src))])
    (bytes->string/utf-8 (list->bytes bs)))
  (cons 'string bs))

(define (eval-bytes-form s src)
  (define es (form-elements s '#%bytes src))
  (cons 'bytes (byte-payloads (cdr es) src)))
