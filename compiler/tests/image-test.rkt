#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../core/api.rkt" "../types/api.rkt" "../driver/api.rkt")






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
  (for*/list ([mc (in-list (machine-module-codes (image-result-machine r4)))]
              [b (in-list (bir-code-blocks (machine-code-code mc)))]
              [i (in-list (bir-block-instrs b))]
              #:when (i-const? i))
    (i-const-op i)))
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
