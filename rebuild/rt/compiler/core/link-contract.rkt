#lang racket/base

;; L1 symbol-connection contract: printable s-exp shapes for world exports,
;; imports, and their raw code/data ABI descriptors.
;;
;; This layer is deliberately GC- and language-agnostic.  It contains no
;; tagged-value, live-map, boundary-state, conversion, or control-state fields;
;; symbols are only raw code/data addresses with a raw ABI shape.

(provide LINK-ABI-VERSION
         link-label? link-label->chain
         code-abi? make-code-abi
         code-abi-frame-size code-abi-header code-abi-params code-abi-ret
         code-abi-equal?
         code-abi-param? make-code-abi-param
         code-abi-param-index code-abi-param-offset code-abi-param-kind
         code-abi-param-width code-abi-param-align
         code-ret? make-code-ret code-ret-kind code-ret-width
         validate-code-abi
         export? make-code-export make-data-export make-anchor-export
         export-symbol export-kind export-abi export-size export-align
         export-section export-position
         import? make-code-import make-data-import make-anchor-import
         import-symbol import-kind import-abi import-size import-align
         import-section import-position
         validate-export validate-import)

(require racket/list
         "../common/sexp.rkt")

(define LINK-ABI-VERSION 1)

;; ---------------------------------------------------------------------------
;; labels

(define (link-label? x)
  (cond
    [(or (symbol? x) (string? x) (exact-integer? x)) #t]
    [(list? x) (andmap link-label? x)]
    [else #f]))

(define (link-label->chain x)
  (cond
    [(or (symbol? x) (string? x) (exact-integer? x)) (list x)]
    [(list? x) (append* (map link-label->chain x))]
    [else
     (raise-arguments-error 'link-contract
                            "invalid link symbol/label"
                            "label" x)]))

;; ---------------------------------------------------------------------------
;; raw code ABI

;; (code-abi
;;   (frame-size <bytes>) (header <bytes>)
;;   (params (<code-abi-param> ...))
;;   (ret <code-ret>))
(define (make-code-abi frame-size header params ret)
  (list 'code-abi
        (list 'frame-size frame-size)
        (list 'header header)
        (list 'params params)
        (list 'ret ret)))
(define (code-abi? x) (tagged-list? x 'code-abi))
(define (code-abi-frame-size a) (tagged-field a 'frame-size))
(define (code-abi-header a) (tagged-field a 'header))
(define (code-abi-params a) (tagged-field a 'params))
(define (code-abi-ret a) (tagged-field a 'ret))

;; (param (index <n>) (offset <bytes>) (kind raw|sret)
;;        (width <bytes>) (align <bytes>))
(define (make-code-abi-param index offset kind width align)
  (list 'param
        (list 'index index)
        (list 'offset offset)
        (list 'kind kind)
        (list 'width width)
        (list 'align align)))
(define (code-abi-param? x) (tagged-list? x 'param))
(define (code-abi-param-index p) (tagged-field p 'index))
(define (code-abi-param-offset p) (tagged-field p 'offset))
(define (code-abi-param-kind p) (tagged-field p 'kind))
(define (code-abi-param-width p) (tagged-field p 'width))
(define (code-abi-param-align p) (tagged-field p 'align))

;; (ret (kind void)) | (ret (kind raw) (width <bytes>))
(define (make-code-ret kind [width #f])
  (if (eq? kind 'void)
      (list 'ret (list 'kind 'void))
      (list 'ret (list 'kind kind) (list 'width width))))
(define (code-ret? x) (tagged-list? x 'ret))
(define (code-ret-kind r) (tagged-field r 'kind))
(define (code-ret-width r)
  (define p (assq 'width (cdr r))) (and p (cadr p)))

(define (positive-integer? n) (and (exact-integer? n) (> n 0)))
(define (nonnegative-integer? n) (and (exact-integer? n) (>= n 0)))

(define (validate-code-abi a)
  (unless (code-abi? a)
    (raise-arguments-error 'link-contract "not a code-abi" "abi" a))
  (unless (positive-integer? (code-abi-frame-size a))
    (raise-arguments-error 'link-contract "bad frame-size" "abi" a))
  (unless (positive-integer? (code-abi-header a))
    (raise-arguments-error 'link-contract "bad header" "abi" a))
  (define params (code-abi-params a))
  (unless (list? params)
    (raise-arguments-error 'link-contract "params must be a list" "abi" a))
  (for ([p (in-list params)] [expected (in-naturals)])
    (unless (code-abi-param? p)
      (raise-arguments-error 'link-contract "bad param" "param" p))
    (unless (equal? (code-abi-param-index p) expected)
      (raise-arguments-error 'link-contract
                             "param indices must be dense 0..n-1 in order"
                             "abi" a))
    (unless (nonnegative-integer? (code-abi-param-offset p))
      (raise-arguments-error 'link-contract "bad param offset" "param" p))
    (unless (memq (code-abi-param-kind p) '(raw sret))
      (raise-arguments-error 'link-contract "bad param kind" "param" p))
    (unless (positive-integer? (code-abi-param-width p))
      (raise-arguments-error 'link-contract "bad param width" "param" p))
    (unless (positive-integer? (code-abi-param-align p))
      (raise-arguments-error 'link-contract "bad param align" "param" p)))
  (define r (code-abi-ret a))
  (unless (code-ret? r)
    (raise-arguments-error 'link-contract "bad ret descriptor" "ret" r))
  (case (code-ret-kind r)
    [(void) (void)]
    [(raw)
     (unless (positive-integer? (code-ret-width r))
       (raise-arguments-error 'link-contract "raw ret needs width" "ret" r))]
    [else
     (raise-arguments-error 'link-contract "bad ret kind" "ret" r)])
  a)

(define (param-shape p)
  (list (code-abi-param-index p)
        (code-abi-param-offset p)
        (code-abi-param-kind p)
        (code-abi-param-width p)
        (code-abi-param-align p)))

(define (code-abi-equal? a b)
  (validate-code-abi a)
  (validate-code-abi b)
  (and (= (code-abi-frame-size a) (code-abi-frame-size b))
       (= (code-abi-header a) (code-abi-header b))
       (equal? (map param-shape (code-abi-params a))
               (map param-shape (code-abi-params b)))
       (equal? (code-ret-kind (code-abi-ret a))
               (code-ret-kind (code-abi-ret b)))
       (equal? (code-ret-width (code-abi-ret a))
               (code-ret-width (code-abi-ret b)))))

;; ---------------------------------------------------------------------------
;; exports / imports

(define (export? x) (tagged-list? x 'export))
(define (import? x) (tagged-list? x 'import))

(define (make-code-export label abi)
  (list 'export (list 'symbol label) (list 'kind 'code) (list 'abi abi)))
(define (make-data-export label size align)
  (list 'export (list 'symbol label) (list 'kind 'data)
        (list 'size size) (list 'align align)))
(define (make-anchor-export label section position)
  (list 'export (list 'symbol label) (list 'kind 'section-anchor)
        (list 'section section) (list 'position position)))

(define (make-code-import label abi)
  (list 'import (list 'symbol label) (list 'kind 'code) (list 'abi abi)))
(define (make-data-import label size align)
  (list 'import (list 'symbol label) (list 'kind 'data)
        (list 'size size) (list 'align align)))
(define (make-anchor-import label section position)
  (list 'import (list 'symbol label) (list 'kind 'section-anchor)
        (list 'section section) (list 'position position)))

(define (entry-symbol e) (tagged-field e 'symbol))
(define (entry-kind e) (tagged-field e 'kind))
(define (entry-field e key)
  (let ([p (assq key (cdr e))]) (and p (cadr p))))

(define export-symbol entry-symbol)
(define export-kind entry-kind)
(define (export-abi e) (entry-field e 'abi))
(define (export-size e) (entry-field e 'size))
(define (export-align e) (entry-field e 'align))
(define (export-section e) (entry-field e 'section))
(define (export-position e) (entry-field e 'position))

(define import-symbol entry-symbol)
(define import-kind entry-kind)
(define (import-abi e) (entry-field e 'abi))
(define (import-size e) (entry-field e 'size))
(define (import-align e) (entry-field e 'align))
(define (import-section e) (entry-field e 'section))
(define (import-position e) (entry-field e 'position))

(define (validate-symbol-entry who e)
  (define label (entry-symbol e))
  (unless (link-label? label)
    (raise-arguments-error who "bad symbol label" "entry" e))
  (case (entry-kind e)
    [(code)
     (unless (code-abi? (entry-field e 'abi))
       (raise-arguments-error who "code entry needs abi" "entry" e))
     (validate-code-abi (entry-field e 'abi))]
    [(data)
     (unless (positive-integer? (entry-field e 'size))
       (raise-arguments-error who "data entry needs positive size" "entry" e))
     (unless (positive-integer? (entry-field e 'align))
       (raise-arguments-error who "data entry needs positive align" "entry" e))]
    [(section-anchor)
     (unless (symbol? (entry-field e 'section))
       (raise-arguments-error who "section-anchor needs section name"
                              "entry" e))
     (unless (memq (entry-field e 'position) '(start end))
       (raise-arguments-error who "section-anchor position must be start|end"
                              "entry" e))]
    [else
     (raise-arguments-error who "unknown symbol kind" "entry" e)])
  e)

(define (validate-export e)
  (unless (export? e)
    (raise-arguments-error 'link-contract "not an export" "export" e))
  (validate-symbol-entry 'link-contract e))

(define (validate-import e)
  (unless (import? e)
    (raise-arguments-error 'link-contract "not an import" "import" e))
  (validate-symbol-entry 'link-contract e))
