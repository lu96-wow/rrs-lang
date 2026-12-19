#lang racket/base

;; Compiler-managed scheme -> rt boundary smoke test.
;;
;; The scheme compiler builds the rt callee frame directly from the rt
;; frame-layout, converts scheme values according to the boundary manifest,
;; switches x23..x27 through the fixed world-context, and jumps to the resolved
;; rt entry.  There is no boundary-args mailbox or runtime entry-descriptor
;; trampoline.  The rt return address is the scheme call-site return label,
;; which restores the scheme world before storing x10.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         racket/runtime-path
         racket/string
         "../../common/api.rkt"
         "../../macro/api.rkt"
         "../../core/api.rkt"
         "../../flow/api.rkt"
         "../../scheme-driver.rkt"
         "../../lang/scheme/api.rkt"
         (only-in "../../lang/rt/api.rkt" compile-rt-module)
         (prefix-in frontend-reader: "../../frontend/reader.rkt")
         (only-in "../../lang/rt/program.rkt"
                  analyze-rt-runtime-program-analysis
                  rt-program-analysis-modules
                  rt-program-analysis-core-module)
         (prefix-in rt-reader: "../../lang/rt/reader.rkt"))

(define-runtime-path repo-root "../../..")

(define (repo-file . parts)
  (apply build-path repo-root parts))

(define runtime-support-sources
  (map file->string
       (list (repo-file "runtime/rt/mem.rt")
             (repo-file "runtime/rt/rt.rt")
             (repo-file "runtime/rt/object.rt")
             (repo-file "runtime/scheme/abi.rt")
             (repo-file "runtime/scheme/meta.rt")
             (repo-file "runtime/scheme/trap.rt")
             (repo-file "runtime/scheme/gc.rt")
             (repo-file "runtime/scheme/objects.rt")
             (repo-file "runtime/scheme/numbers.rt")
             (repo-file "runtime/scheme/hash.rt")
             (repo-file "runtime/scheme/world_init.rt"))))

(define rt-demo
  "(module rt.demo rt
     (require scheme.abi scheme.gc scheme.trap)
     (provide inc id diff1 flip collect)
     (define (inc (b64 x)) b64 (return (+ x 1)))
     (define (id (b64 x)) b64
       (let (((b64 lm) (load b64 bstate (bs-live-map)))
             ((b64 ctx) (load b64 bstate (bs-ctx)))
             ((b64 seg) (load b64 bstate (bs-scheme-seg)))
             ((b64 slim) (load b64 bstate (bs-scheme-slim)))
             ((b64 sfp) (load b64 bstate (bs-scheme-sfp)))
             ((b64 hlim) (load b64 bstate (bs-scheme-heap-lim)))
             ((b64 hap) (load b64 bstate (bs-scheme-heap-ap))))
         (if (land (!= lm 0)
                   (land (!= ctx 0)
                         (land (!= seg 0)
                               (land (!= slim 0)
                                     (land (!= sfp 0)
                                           (land (!= hlim 0)
                                                 (!= hap 0)))))))
             (return x)
             (return 0))))
     (define (diff1 (b64 x) (b64 y)) b64 (return (- x y)))
     (define (flip (b64 x)) b64
       (let (((b64 r) 0))
         (if (= x 0) (set! r 1) (set! r 0))
         (return r)))
     (define (collect) void
       ;; Use the full boundary collector so this also exercises moving the
       ;; active fixed stack block and updating boundary-state stack fields.
       (let (((b64 old-seg) (load b64 bstate (bs-scheme-seg))))
         (gc-collect-boundary bstate)
         (let (((b64 new-seg) (load b64 bstate (bs-scheme-seg))))
           (when (= old-seg new-seg)
             (scheme-runtime-trap))
           (return))))
     (boundary-export inc (fixnum) fixnum (leaf))
     (boundary-export id (fixnum) fixnum (may-gc?))
     (boundary-export diff1 (fixnum fixnum) fixnum (leaf))
     (boundary-export flip (boolean) boolean (leaf))
     (boundary-export collect () void (may-gc?)))")

(define scheme-program
  "(module m scheme
     (require rt.demo)
     (define (make-adder n) (lambda (x) (+ x n)))
     (define (sum n)
       (if (zero? n)
           0
           (+ 1 (id (sum (- n 1))))))
     (define (main)
       (let ((f (make-adder 1))
             (b (box 40))
             (g (lambda (x) (+ x 2))))
         (begin
           ;; Two explicit rt GC flips while f/b/g are live across the call.
           (collect)
           (collect)
           (let ((a (inc (f (unbox b))))
                 (c (id 41))
                 (d (diff1 41 40))
                 (s (sum 20))
                 (bl (flip #f)))
             (if (= a 42)
                 (if (= c 41)
                     (if (= d 1)
                         (if (= s 20)
                             (if bl
                                 (if (= (g 0) 2) 42 0)
                                 0)
                             0)
                         0)
                     0)
                 0))))))")

(define c (compile-scheme-source scheme-program 'm
                                 #:runtime-sources (cons rt-demo runtime-support-sources)
                                 #:expected (scheme-tag-fixnum 42)))

(define core (scheme-compilation-core-module c))
(define funs (core-module-funs core))
(check-not-false (member '(m main) (map core-fun-label funs)))
(check-not-false (member '(rt.demo inc) (map core-fun-label funs)))

;; main contains the compiler-managed boundary-call op, not a generic app.
(define main-fun
  (findf (lambda (f) (equal? '(m main) (core-fun-label f))) funs))
(define boundary-instrs
  (for/list ([i (in-list (core-fun-instrs main-fun))]
             #:when (eq? (core-instr-op i) 'boundary-call))
    i))
(check-true (>= (length boundary-instrs) 4))
(check-not-false
 (ormap (lambda (i)
          (equal? '(rt.demo inc) (core-operand-code-label (cadr (core-instr-args i)))))
        boundary-instrs))

;; rt ABI exports are generated as printable compiler metadata.
(define rt-abi (scheme-compilation-rt-abi c))
(define boundary-names
  '(rt.demo/diff1 rt.demo/flip rt.demo/id rt.demo/inc rt.demo/collect))
(for ([n (in-list boundary-names)])
  (check-not-false (member n (map rt-abi-export-name rt-abi))))
(for ([e (in-list rt-abi)]
      #:when (member (rt-abi-export-name e) boundary-names))
  (check-true (rt-abi-export? e))
  (check-true (>= (rt-abi-export-frame-size e) 24))
  (for ([p (in-list (rt-abi-export-params e))])
    (check-equal? (tagged-field p 'kind) 'raw))
  (check-not-false (memq (tagged-field (rt-abi-export-ret e) 'kind)
                         '(raw void)))
  ;; every boundary entry carries a trailing hidden raw 8-byte state pointer.
  (define last-param (last (rt-abi-export-params e)))
  (check-equal? (tagged-field last-param 'kind) 'raw)
  (check-equal? (tagged-field last-param 'width) 8))

;; Manifest flags are attached to the generated ABI exports.
(define export-by-name
  (for/hash ([e (in-list rt-abi)])
    (values (rt-abi-export-name e) e)))
(check-equal? (rt-abi-export-flags (hash-ref export-by-name 'rt.demo/inc))
              '(leaf))
(check-equal? (rt-abi-export-flags (hash-ref export-by-name 'rt.demo/id))
              '(may-gc?))

;; The final module keeps both worlds in one shared backend instance.
(define image (scheme-compilation-image c))
(define symbols (map car (image-symbols image)))
(check-false (member '(boundary-args) symbols))
(check-not-false (member '(world-context) symbols))
(define asm-datum (asm->datum (scheme-compilation-asm c)))
(define asm-str (format "~a" asm-datum))
;; The per-call state captures the current process context from fixed x22 and
;; restores it on return; boundary code no longer references a static
;; world-context label directly.
(check-true (regexp-match? #rx"sd x22 x29 8" asm-str))
(check-true (regexp-match? #rx"ld x22 x29 8" asm-str))
(check-false (regexp-match? #rx"world-context" asm-str))
;; Per-call boundary state lives in raw scheme frame slots, not in the global
;; world-context: no call site writes ctx.scheme-live-map (+40).
(check-equal? (length (regexp-match* #rx"sd x[0-9]+ x31 40" asm-str)) 0)
;; Only the may-gc? call sites (main and sum) reference a return-point live-map
;; label; leaf calls skip the live-map field.
(check-equal? (length (regexp-match* #rx"live-map ret" asm-str)) 8)
(define (boundary-state-slot-count fun)
  (for/sum ([sl (in-list (core-fun-slots fun))])
    (if (and (equal? (core-slot-name sl) "boundary-state")
             (eq? (core-slot-kind sl) 'raw))
        1
        0)))
(check-equal? (boundary-state-slot-count main-fun) 6)
(define sum-fun
  (findf (lambda (f) (equal? '(m sum) (core-fun-label f))) funs))
(check-equal? (boundary-state-slot-count sum-fun) 1)

;; Independently compiled rt world metadata can drive scheme emission even when
;; the scheme module contains no rt functions at all.
(define ext-rt-modules
  (rt-reader:read-program-string
   (string-join (cons rt-demo runtime-support-sources) "\n")
   'rt-demo))
(define ext-rt-world (make-scope-world))
(define ext-rt-prog (expand-program ext-rt-modules #:scope-world ext-rt-world))
(define-values (ext-rt-analysis ext-rt-diags)
  (analyze-rt-runtime-program-analysis ext-rt-prog
                                       #:image-init? #f
                                       #:scope-world ext-rt-world))
(check-equal? (map diagnostic->datum ext-rt-diags) '())
(define ext-rt-core (rt-program-analysis-core-module ext-rt-analysis))
(define-values (ext-rt-backend ext-rtb-diags)
  (run-backend-module-flow ext-rt-core))
(check-equal? (map diagnostic->datum ext-rtb-diags) '())
(define ext-rt-abi
  (rt-abi-exports (flow-result-ref ext-rt-backend 'final-module)
                  (flow-result-ref ext-rt-backend 'frame-map)))
(define ext-rt-providers
  (for/hash ([mr (in-list (rt-program-analysis-modules ext-rt-analysis))])
    (define path (car mr))
    (define analysis (cadr mr))
    (values path (tagged-field analysis 'declarations))))
(define ext-scm-forms
  ;; Expansion only needs the cross-world dependency edge; the actual rt
  ;; declarations come from ext-rt-providers above.
  (frontend-reader:read-program-string
   (string-append
    "(module rt.demo rt
       (define (inc (b64 x)) b64 (return (+ x 1)))
       (boundary-export inc (fixnum) fixnum (leaf))
       (provide inc))\n"
    "(module m scheme (require rt.demo) (define (main) (inc 41)))")
   'm))
(define ext-scm-world (make-scope-world))
(define ext-scm-prog (expand-program ext-scm-forms #:scope-world ext-scm-world))
(define-values (ext-scm-analysis ext-scm-diags)
  (analyze-scheme-program ext-scm-prog
                          (entry-module 'm)
                          #:rt-providers ext-rt-providers
                          #:scope-world ext-scm-world))
(check-equal? (map diagnostic->datum ext-scm-diags) '())
(define-values (ext-scm-backend ext-scmb-diags)
  (run-backend-module-flow
   (scheme-program-analysis-core-module ext-scm-analysis)
   #:boundary-abi ext-rt-abi))
(check-equal? (map diagnostic->datum ext-scmb-diags) '())
(define ext-scm-asm-str
  (format "~a" (asm->datum (flow-result-ref ext-scm-backend 'asm))))
(check-true (regexp-match? #rx"rt.demo inc" ext-scm-asm-str))
(check-true (regexp-match? #rx"sd x22 x29 8" ext-scm-asm-str))

(define (run-qemu img)
  (define path
    (build-path (find-system-path 'temp-dir) "rt-compiler-scheme-boundary.bin"))
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes img) out)))
  (define qemu-exe
    (or (find-executable-path "qemu-system-riscv64")
        (error 'qemu "qemu-system-riscv64 not found")))
  (define-values (proc stdout stdin stderr)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f
                  qemu-exe
                  "-machine" "virt"
                  "-nographic"
                  "-bios" "none"
                  "-kernel" (path->string path))))
  (close-output-port stdin)
  (define out-box (box ""))
  (define done (make-semaphore))
  (thread (lambda ()
            (with-handlers ([exn? (lambda (_e) (void))])
              (let loop ()
                (define ch (read-char stdout))
                (unless (eof-object? ch)
                  (set-box! out-box (string-append (unbox out-box) (string ch)))
                  (loop))))
            (semaphore-post done)))
  (let loop ([n 0])
    (define o (unbox out-box))
    (unless (or (regexp-match? #rx"OK" o)
                (regexp-match? #rx"TRAP" o)
                (>= n 40))
      (sleep 0.05)
      (loop (add1 n))))
  (when (eq? 'running (subprocess-status proc))
    (subprocess-kill proc #t))
  (subprocess-wait proc)
  (sync/timeout 5 (semaphore-peek-evt done))
  (unbox out-box))

(define output (run-qemu image))
(check-regexp-match #rx"AOK" output)

;; Missing boundary declaration is a compile-time diagnostic.
(check-exn exn:fail?
 (lambda ()
   (compile-scheme-source
    "(module m scheme (require rt.demo) (define (main) (missing 1)))"
    'm #:runtime-sources (cons rt-demo runtime-support-sources))))

;; boundary-export arity is validated in the rt frontend.
(check-exn #rx"boundary-export inc declares 0 params but function inc has 1 formals"
 (lambda ()
   (compile-scheme-source
    "(module rt.bad rt
       (define (inc (s64 x)) s64 (return x))
       (boundary-export inc () fixnum (leaf))
       (provide inc))
     (module m scheme
       (require rt.bad)
       (define (main) 42))"
    'm)))

;; Unknown rt entry is rejected by scheme name resolution.
(check-exn exn:fail?
 (lambda ()
   (compile-scheme-source
    "(module rt.bad rt
       (define (inc (s64 x)) s64 (return x))
       (provide inc))
     (module m scheme
       (require rt.bad)
       (define (main) (inc 1)))"
    'm)))

(printf "tests/scheme/boundary-qemu: ok\n")
