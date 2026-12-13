#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../core/api.rkt" "../types/api.rkt" "../driver/api.rkt")






(define src
  "(module rt rt
     (provide underflow)
     (define-fun underflow () void (return)))
   (module m rt
     (require rt)
     (bind-rt-entry main)
     (define-fun main () void (return))
     (provide main))
   (module l layout
     (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
     (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
     (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
     (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
     (entry (m main)))")

(define pa (analyze-program (expand-rt-program (read-syntax-string src))))
(define r (compile-image pa))
(check-true (bytes? (image-result-image r)))
(check-true (> (bytes-length (image-result-image r)) 0))
(check-true (integer? (image-result-entry r)))

(printf "image-test: ok, image=~a bytes, entry=#x~x\n"
        (bytes-length (image-result-image r))
        (image-result-entry r))

;; layout-bind: the pinned variable is excluded from normal data and resolved
;; to the explicit layout symbol address.
(define src2
  "(module rt rt
     (provide underflow)
     (define-fun underflow () void (return)))
   (module m rt
     (require rt)
     (bind-rt-entry main)
     (define-var (b64 uart) 0)
     (layout-bind uart uart)
     (define-fun main () void (return))
     (provide main uart))
   (module l layout
     (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
     (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
     (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
     (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
     (symbol uart (region data) (size 8) (align 8) (kind data) (flags r w))
     (entry (m main)))")

(define r2 (compile-image (analyze-program (expand-rt-program (read-syntax-string src2)))))
(check-true (bytes? (image-result-image r2)))

(printf "image-layout-bind-test: ok\n")

;; asm module: entry labels can come from asm, and asm can jump to an rt
;; procedure label imported from a required module.
(define src3
  "(module rt rt
     (provide underflow)
     (define-fun underflow () void (return)))
   (module m rt
     (require rt)
     (bind-rt-entry main)
     (define-fun main () void (while #t 0))
     (provide main))
   (module boot asm
     (require m)
     (provide start)
     (label start)
     (la s7 (layout-label arena))
     (la s8 (layout-label arena-end))
     (la s10 (layout-label heap))
     (la s9 (layout-label heap-end))
     (j main))
   (module l layout
     (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
     (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
     (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
     (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
     (entry (boot start)))")

(define r3 (compile-image (analyze-program (expand-rt-program (read-syntax-string src3)))))
(check-true (bytes? (image-result-image r3)))
(check-true (integer? (image-result-entry r3)))

;; asm must go through (layout-label …), not spell the internal boot namespace.
(define src3-internal
  (regexp-replace #rx"\\(layout-label arena\\)" src3 "(d arena)"))
(check-exn #rx"must be written as \\(layout-label arena\\)"
           (lambda ()
             (compile-image
              (analyze-program (expand-rt-program (read-syntax-string src3-internal))))))
(check-exn #rx"unknown layout-label: nope"
           (lambda ()
             (define src3-bad
               (regexp-replace #rx"\\(layout-label arena\\)" src3 "(layout-label nope)"))
             (compile-image
              (analyze-program (expand-rt-program (read-syntax-string src3-bad))))))

(printf "image-asm-test: ok\n")

;; layout constants: kind is preserved (addr/end/size/align), and wide layout
;; addresses must not change measured code size.
(define src-layout-const
  "(module rt rt
     (provide underflow)
     (define-fun underflow () void (return)))
   (module m rt
     (require rt)
     (bind-rt-entry main)
     (define-fun main () void
       (define-var (b64 a) (layout-addr uart))
       (define-var (b64 e) (layout-end uart))
       (define-var (b64 s) (layout-size uart))
       (define-var (b64 al) (layout-align uart))
       ;; 这些值必须被用到：优化层的 DCE 会删掉没人用的纯计算（含 layout 常量），
       ;; 而本测试要检查的是“常量进了镜像”。
       (define-var (b64 g) 0)
       (set! g (+ a e))
       (set! g (+ g s))
       (set! g (+ g al))
       (return))
     (provide main))
   (module l layout
     (region text (base #x80000000) (size #x1000) (align 4096) (flags r x))
     (region rodata (base #x80001000) (size #x1000) (align 4096) (flags r))
     (region data (base #x80002000) (size #x10000) (align 4096) (flags r w))
     (region bss (base #x80012000) (size #x1000) (align 4096) (flags r w))
     (symbol uart (at #x123456789AB8) (size 8) (align 8) (kind mmio) (flags r w))
     (entry (m main)))")
(define r4 (compile-image (analyze-program (expand-rt-program (read-syntax-string src-layout-const)))))
(define ops
  (for/list ([k (in-hash-keys (image-result-code-map r4))]
             #:when (and (pair? k) (i-const? (cadr k))))
    (i-const-op (cadr k))))
(for ([kind (in-list '(addr end size align))])
  (check-true (and (member (list 'layout 'uart kind) ops) #t)))
(define sizes4 (image-result-sizes r4))
(define measured-text
  (for/sum ([(k v) (in-hash sizes4)] #:when (eq? (cadr k) 'text)) v))
(define segment-text
  (for/first ([x (in-list (cdr (image-result-build r4)))]
              #:when (and (pair? x)
                          (eq? (car x) 'segment)
                          (eq? (cadr (assq 'name (cdr x))) 'text)))
    (bytes-length (cadr (assq 'bytes (cdr x))))))
(check-equal? measured-text segment-text)
(check-equal? (section-size (layout-section (image-result-layout r4) '(m) 'text))
              (hash-ref sizes4 (list '(m) 'text)))
