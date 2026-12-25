#lang racket/base

;; S4 prompt/abort tests on top of capture/resume + context prompt chain.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/string
         "../../driver.rkt"
         "../../abi/api.rkt"
         "../../backend/scheme/emit.rkt")

(define qemu (find-executable-path "qemu-system-riscv64"))

(define (exit-code bytes expected who)
  (define tmp (make-temporary-file "lang-scheme-prompt-~a.bin"))
  (call-with-output-file tmp #:exists 'replace
    (lambda (o) (write-bytes bytes o)))
  (define-values (proc out in err)
    (subprocess #f #f #f qemu
                "-machine" "virt" "-bios" "none" "-nographic"
                "-monitor" "none" "-serial" "none"
                "-smp" "1" "-m" "128M"
                "-device" (format "loader,file=~a,addr=0x80000000,cpu-num=0" tmp)))
  (close-output-port in)
  (define done (make-semaphore))
  (thread (lambda ()
            (subprocess-wait proc)
            (semaphore-post done)))
  (define finished (sync/timeout 10 (semaphore-peek-evt done)))
  (unless finished
    (subprocess-kill proc #t)
    (subprocess-wait proc))
  (close-input-port out)
  (close-input-port err)
  (define status (if finished (subprocess-status proc) 'timeout))
  (delete-file tmp)
  (check-equal? status expected who)
  (void))

(define (check-prompt name src expected #:semispace [ss #f])
  (define img
    (if ss
        (parameterize ([current-scheme-semispace-bytes ss])
          (compile-scheme-source src))
        (compile-scheme-source src)))
  (exit-code img expected name))

;; The prompt control module is compiled into every image and new primitives
;; are lowered through LIR; verify a non-empty deterministic image first.
(check-true (> (bytes-length
                (compile-scheme-source
                 "(module (app) scheme
                    (define (main) 42)
                    (provide main))")) 0))

(unless qemu
  (printf "tests/backend/scheme-prompt: host ok; qemu skipped\n")
  (exit 0))

(check-prompt
 "prompt normal return"
 "(module (app) scheme
    (define (main)
      (call-with-continuation-prompt
        (lambda () 42)
        default-continuation-prompt-tag
        (lambda (v) 0)))
    (provide main))"
 42)

(check-prompt
 "prompt abort to default tag"
 "(module (app) scheme
    (define (main)
      (call-with-continuation-prompt
        (lambda () (abort-current-continuation default-continuation-prompt-tag 42))
        default-continuation-prompt-tag
        (lambda (v) v)))
    (provide main))"
 42)

(check-prompt
 "nested prompts select matching tag"
 "(module (app) scheme
    (define (main)
      (let ((t1 (cons 1 1))
            (t2 (cons 2 2)))
        (call-with-continuation-prompt
          (lambda ()
            (call-with-continuation-prompt
              (lambda () (abort-current-continuation t1 41))
              t2
              (lambda (v) 0)))
          t1
          (lambda (v) (+ v 1)))))
    (provide main))"
 42)

(check-prompt
 "abort from deep stack segments"
 "(module (app) scheme
    (define (deep n)
      (if (= n 0)
          (abort-current-continuation default-continuation-prompt-tag 42)
          (+ 0 (deep (- n 1)))))
    (define (main)
      (call-with-continuation-prompt
        (lambda () (deep 10000))
        default-continuation-prompt-tag
        (lambda (v) v)))
    (provide main))"
 42)

(define burn-def
  "(define (burn n)
     (if (= n 0) 0 (begin (cons n n) (burn (- n 1)))))")

(check-prompt
 "prompt/continuation dynamic state survives GC"
 (string-append
  "(module (app) scheme\n"
  burn-def "\n"
  "(define (main)\n"
  "  (call-with-continuation-prompt\n"
  "    (lambda () (begin (burn 3000) (abort-current-continuation default-continuation-prompt-tag 42)))\n"
  "    default-continuation-prompt-tag\n"
  "    (lambda (v) (begin (burn 3000) v))))\n"
  "(provide main))")
 42 #:semispace 16384)

(check-prompt
 "captured continuation restores prompt dynamic state"
 "(module (app) scheme
    (define k #f)
    (define first #t)
    (define (main)
      (call-with-continuation-prompt
        (lambda ()
          (let ((v (%capture-continuation)))
            (if first
                (begin
                  (set! first #f)
                  (set! k v)
                  (abort-current-continuation default-continuation-prompt-tag 0))
                (abort-current-continuation default-continuation-prompt-tag (+ v 1)))))
        default-continuation-prompt-tag
        (lambda (x)
          (if (= x 0)
              (%resume-continuation k 41)
              x))))
    (provide main))"
 42)


(check-prompt
 "captured continuation restores winder dynamic state"
 "(module (app) scheme
    (define k #f)
    (define first #t)
    (define (main)
      (let ((w (%make-winder (cons 1 1) (cons 2 2) (quote ()))))
        (let ((v (%capture-continuation)))
          (if first
              (begin
                (set! first #f)
                (set! k v)
                (%set-current-winders! w)
                (%resume-continuation v 0))
              (if (null? (%get-current-winders)) 42 0)))))
    (provide main))"
 42)

(check-prompt
 "dynamic-wind normal order"
 "(module (app) scheme
    (define state 0)
    (define (rec n) (set! state (+ (* state 10) n)))
    (define (main)
      (let ((r (dynamic-wind
                 (lambda () (rec 1))
                 (lambda () (rec 2) 42)
                 (lambda () (rec 3)))))
        (if (= state 123) r 0)))
    (provide main rec state))"
 42)

(check-prompt
 "abort runs nested winder after thunks before handler"
 "(module (app) scheme
    (define state 0)
    (define (rec n) (set! state (+ (* state 10) n)))
    (define (main)
      (call-with-continuation-prompt
        (lambda ()
          (dynamic-wind
            (lambda () (rec 1))
            (lambda ()
              (dynamic-wind
                (lambda () (rec 2))
                (lambda ()
                  (abort-current-continuation
                   default-continuation-prompt-tag 42))
                (lambda () (rec 3))))
            (lambda () (rec 4))))
        default-continuation-prompt-tag
        (lambda (v) (if (= state 1234) v 0))))
    (provide main rec state))"
 42)

;; S4.1 low-level control objects: prompt/mark/winder typed allocation,
;; accessors, dynamic winders root, and explicit GC scanners all survive a
;; collection that moves every referenced object.
(check-prompt
 "typed prompt/mark/winder objects survive GC"
 (string-append
  "(module (app) scheme\n"
  burn-def "\n"
  "(define (main)\n"
  "  (let* ((k1 (cons 1 1))\n"
  "         (k2 (cons 2 2))\n"
  "         (k3 (cons 3 3))\n"
  "         (w1 (%make-winder k1 k2 '()))\n"
  "         (w2 (%make-winder k2 k3 w1))\n"
  "         (m1 (%make-mark k1 41 '()))\n"
  "         (m2 (%make-mark k2 42 m1))\n"
  "         (p2 (%make-prompt k2 k1 '() m2 w2))\n"
  "         (p1 (%make-prompt k1 k2 p2 m2 w1)))\n"
  "    (begin\n"
  "      (%set-current-winders! w2)\n"
  "      (burn 3000)\n"
  "      (if (and (eq? (%get-current-winders) w2)\n"
  "               (eq? (%prompt-tag p1) k1)\n"
  "               (eq? (%prompt-handler p1) k2)\n"
  "               (eq? (%prompt-parent p1) p2)\n"
  "               (eq? (%prompt-outer-k p1) m2)\n"
  "               (eq? (%prompt-entry-winders p1) w1)\n"
  "               (eq? (%winder-before w2) k2)\n"
  "               (eq? (%winder-after w2) k3)\n"
  "               (eq? (%winder-parent w2) w1)\n"
  "               (= (%winder-depth w1) 1)\n"
  "               (= (%winder-depth w2) 2)\n"
  "               (eq? (%mark-key m2) k2)\n"
  "               (= (%mark-val m2) 42)\n"
  "               (eq? (%mark-next m2) m1)\n"
  "               (= (%mark-val m1) 41))\n"
  "          42 0))))\n"
  "(provide main))")
 42 #:semispace 16384)

(check-prompt
 "abort with no matching prompt tag traps"
 "(module (app) scheme
    (define t (cons 9 9))
    (define (main)
      (begin
        (abort-current-continuation t 42)
        0))
    (provide main t))"
 19)

;; S4.3: root default prompt, default handler, optional prompt args.
(check-prompt
 "root default prompt and default handler"
 "(module (app) scheme
    (define t (cons 1 1))
    (define (main)
      (if (= (abort-current-continuation default-continuation-prompt-tag
                                         (lambda () 42))
             42)
          (if (= (call-with-continuation-prompt
                   (lambda ()
                     (abort-current-continuation
                      default-continuation-prompt-tag
                      (lambda ()
                        (abort-current-continuation
                         default-continuation-prompt-tag
                         (lambda () 7)))))
                   default-continuation-prompt-tag
                   #f)
                 7)
              (if (= (call-with-continuation-prompt
                       (lambda ()
                         (abort-current-continuation
                          t (lambda () 9)))
                       t)
                     9)
                  42 0)
              0)
          0))
    (provide main t))"
 42)

;; S4.3: optional tags for call/cc + composable continuations.
(check-prompt
 "optional tag arguments for call/cc and composable"
 "(module (app) scheme
    (define t (cons 2 2))
    (define k #f)
    (define (main)
      (let ((r (call-with-continuation-prompt
                 (lambda ()
                   (let ((v (call/cc (lambda (c) (set! k c) 0) t)))
                     (if (= v 0) (k 41) v)))
                 t
                 (lambda (x) x))))
        (if (= r 41)
            (let ((r2 (call-with-continuation-prompt
                        (lambda ()
                          (call-with-composable-continuation
                           (lambda (c) (c 42)) t))
                        t
                        (lambda (x) x))))
              (if (= r2 42) 42 0))
            0)))
    (provide main t k))"
 42)

;; S4.3: zero/single/multiple values through call-with-values, call/cc, abort,
;; dynamic-wind and prompt handlers.
(check-prompt
 "multi-value bundles through values call-with-values call/cc abort"
 "(module (app) scheme
    (define t (cons 3 3))
    (define (main)
      (if (and
           (= (call-with-values
                (lambda ()
                  (dynamic-wind
                    (lambda () 0)
                    (lambda () (values 1 2 39))
                    (lambda () 0)))
                (lambda (a b c) (+ a (+ b c))))
               42)
           (= (begin (values 1 2) 42) 42)
           (= (call-with-values (lambda () (values)) (lambda () 1)) 1)
           (= (values 2) 2)
           (= (call-with-values
                (lambda () (call/cc (lambda (k) (k 1 2 39))))
                (lambda (a b c) (+ a (+ b c))))
               42)
           (= (call-with-continuation-prompt
                (lambda () (abort-current-continuation t 10 32))
                t
                (lambda (a b) (+ a b)))
              42)
           (= (call-with-continuation-prompt
                (lambda ()
                  (abort-current-continuation
                   t (lambda () (values 1 2 39))))
                t
                (lambda (thunk)
                  (call-with-values thunk
                    (lambda (a b c) (+ a (+ b c))))))
              42))
          42 0))
    (provide main t))"
 42)

;; S4.3: values and mark set survive GC pressure.
(check-prompt
 "multi-values and mark sets survive GC"
 (string-append
  "(module (app) scheme\n"
  burn-def "\n"
  "(define (main)\n"
  "  (with-continuation-mark 1 42\n"
  "    (call-with-continuation-prompt\n"
  "      (lambda ()\n"
  "        (call-with-values\n"
  "          (lambda ()\n"
  "            (let ((a (cons 1 41)) (b (cons 2 40)))\n"
  "              (burn 3000)\n"
  "              (values a b)))\n"
  "          (lambda (a b)\n"
  "            (begin\n"
  "              (burn 3000)\n"
  "              (let ((ms (current-continuation-marks)))\n"
  "                (if (and (= (+ (cdr a) (cdr b)) 81)\n"
  "                         (= (continuation-mark-set-first ms 1 0) 42))\n"
  "                    42 0))))))\n"
  "      (cons 7 7) (lambda (x) x))))\n"
  "(provide main))")
 42 #:semispace 16384)

;; S4.3: mark-set list/first queries and barrier crossing.
(check-prompt
 "mark set first/list queries and cross-tag scan"
 "(module (app) scheme
    (define t2 (cons 2 2))
    (define (main)
      (with-continuation-mark 1 10
        (call-with-continuation-prompt
          (lambda ()
            (with-continuation-mark 2 7
              (let ((ms (current-continuation-marks)))
                (let ((xs (continuation-mark-set->list ms 1)))
                  (if (= (continuation-mark-set-first ms 1 0) 10)
                      (if (= (continuation-mark-set-first ms 2 0) 7)
                          (if (pair? xs)
                              (if (= (car xs) 10) 42 0)
                              0)
                          0)
                      0)))))
          t2 (lambda (x) x))))
    (provide main t2))"
 42)

;; S4.3 negative paths: unknown call/cc tag, consumer arity mismatch, bad
;; values-ref index.
(check-prompt
 "call/cc unknown tag without matching prompt traps"
 "(module (app) scheme
    (define t (cons 8 8))
    (define (main) (call/cc (lambda (k) 42) t))
    (provide main t))"
 19)

(check-prompt
 "call-with-values consumer arity mismatch traps"
 "(module (app) scheme
    (define (main)
      (call-with-values (lambda () (values 1 2)) (lambda (a) a)))
    (provide main))"
 13)

(check-prompt
 "let binding of multiple values traps result arity"
 "(module (app) scheme
    (define (main)
      (let ((x (values 1 2))) x))
    (provide main))"
 20)

(check-prompt
 "if test with multiple values traps result arity"
 "(module (app) scheme
    (define (main)
      (if (values #t #t) 1 0))
    (provide main))"
 20)

(check-prompt
 "function argument with multiple values traps result arity"
 "(module (app) scheme
    (define (main)
      (+ (values 1 2) 0))
    (provide main))"
 20)

(check-prompt
 "zero values in let binding traps result arity"
 "(module (app) scheme
    (define (main)
      (let ((x (values))) x))
    (provide main))"
 20)

(check-prompt
 "main returning multiple values traps result arity"
 "(module (app) scheme
    (define (main) (values 1 2))
    (provide main))"
 20)


;; S4.2 delimited slice capture: slice excludes boundary barrier, clones
;; relative prompt/winder chains, and cut snapshots survive GC.
(check-prompt
 "abort truncates marks above barrier and runs handler outside prompt"
 "(module (app) scheme
    (define (main)
      (with-continuation-mark 1 10
        (call-with-continuation-prompt
          (lambda ()
            (with-continuation-mark 1 42
              (abort-current-continuation
               default-continuation-prompt-tag 7)))
          default-continuation-prompt-tag
          (lambda (v)
            (if (and (= v 7)
                     (= (%current-mark-set-first 1 0) 10))
                42 0)))))
    (provide main))"
 42)

;; Force the prompt wrapper's barrier frame to overflow into a fresh stack
;; segment at some recursion depth: the proc frame is made wide enough that
;; the remaining space window exceeds one recursion frame step.
(define big-proc-lambda
  (let* ([nvars 40]
         [binds
          (string-join
           (for/list ([i (in-range nvars)])
             (format "(x~a (cons 1 1))" i))
           " ")]
         [uses
          (for/fold ([expr "(car x0)"])
                    ([i (in-range 1 nvars)])
            (format "(+ ~a (car x~a))" expr i))])
    (format "(lambda ()
               (let (~a)
                 (begin
                   (abort-current-continuation
                    default-continuation-prompt-tag 1)
                   ~a)))"
            binds uses)))

(check-prompt
 "abort barrier in overflow segment returns through parent segment"
 (format "(module (app) scheme
    (define (deep n)
      (if (= n 0)
          (call-with-continuation-prompt
            ~a
            default-continuation-prompt-tag
            (lambda (v) v))
          (+ 0 (deep (- n 1)))))
    (define (loop n acc)
      (if (= n 0)
          (if (= acc 700) 42 0)
          (loop (- n 1)
                (+ acc (deep n)))))
    (define (main) (loop 700 0))
    (provide main))"
         big-proc-lambda)
 42)

(check-prompt
 "repeated deep abort reclaims stack segments"
 "(module (app) scheme
    (define (deep n)
      (if (= n 0)
          (abort-current-continuation
           default-continuation-prompt-tag 1)
          (+ 0 (deep (- n 1)))))
    (define (loop n acc)
      (if (= n 0)
          (if (= acc 100) 42 0)
          (loop (- n 1)
                (+ acc (call-with-continuation-prompt
                         (lambda () (deep 6000))
                         default-continuation-prompt-tag
                         (lambda (v) v))))))
    (define (main) (loop 100 0))
    (provide main))"
 42)

(check-prompt
 "abort in winder after reentrantly transfers to outer prompt"
 "(module (app) scheme
    (define t1 (cons 1 1))
    (define t2 (cons 2 2))
    (define after-count 0)
    (define (main)
      (call-with-continuation-prompt
        (lambda ()
          (call-with-continuation-prompt
            (lambda ()
              (dynamic-wind
                (lambda () 0)
                (lambda ()
                  (abort-current-continuation t2 1))
                (lambda ()
                  (set! after-count (+ after-count 1))
                  (abort-current-continuation t1 42))))
            t2 (lambda (v) 0)))
        t1
        (lambda (v)
          (if (and (= v 42) (= after-count 1)) v 0))))
    (provide main t1 t2 after-count))"
 42)

(check-prompt
 "delimited continuation applies at matching prompt barrier"
 "(module (app) scheme
    (define t (cons 1 1))
    (define k #f)
    (define first #t)
    (define (inside)
      (let ((v (%capture-delimited-continuation t)))
        (if first
            (begin
              (set! first #f)
              (set! k v)
              (abort-current-continuation t 0))
            (+ v 1))))
    (define (main)
      (let ((r (call-with-continuation-prompt inside t (lambda (x) x))))
        (if (= r 0)
            (call-with-continuation-prompt
              (lambda () (%resume-delimited-continuation k 41))
              t (lambda (x) x))
            (if (= r 42) 42 0))))
    (provide main t))"
 42)

(check-prompt
 "delimited continuation shared top frame cutoff preserves frame"
 "(module (app) scheme
    (define t (cons 1 1))
    (define first #t)
    (define (main)
      (call-with-continuation-prompt
        (lambda ()
          (let ((v (%capture-delimited-continuation t)))
            (if first
                (begin
                  (set! first #f)
                  (%resume-delimited-continuation v 42))
                v)))
        t (lambda (x) x)))
    (provide main t))"
 42)

(check-prompt
 "composable continuation splices above caller and returns to caller"
 "(module (app) scheme
    (define t (cons 1 1))
    (define k #f)
    (define first #t)
    (define (inside)
      (let ((v (%capture-delimited-continuation t)))
        (if first
            (begin (set! first #f) (set! k v) 10)
            v)))
    (define (main)
      (let ((r (call-with-continuation-prompt inside t (lambda (x) x))))
        (if (= r 10)
            (call-with-continuation-prompt
              (lambda ()
                (let ((x ((lambda (arg)
                            (%resume-composable-continuation k arg)
                            999)
                          42)))
                  (+ x 0)))
              t (lambda (x) x))
            (if (= r 42) 42 0))))
    (provide main t))"
 42)

(check-prompt
 "public call/cc captures and invokes delimited continuation"
 "(module (app) scheme
    (define k #f)
    (define (main)
      (call-with-continuation-prompt
        (lambda ()
          (let ((v (call/cc (lambda (c) (set! k c) 0))))
            (if (= v 0)
                (k 42)
                v)))
        default-continuation-prompt-tag
        (lambda (x) x)))
    (provide main k))"
 42)

(check-prompt
 "public composable continuation returns result to caller"
 "(module (app) scheme
    (define k #f)
    (define (main)
      (let ((r (call-with-continuation-prompt
                 (lambda ()
                   (call-with-composable-continuation
                     (lambda (c) (set! k c) 10)
                     default-continuation-prompt-tag))
                 default-continuation-prompt-tag
                 (lambda (x) x))))
        (if (= r 10)
            (call-with-continuation-prompt
              (lambda ()
                (let ((x (k 42)))
                  (+ x 0)))
              default-continuation-prompt-tag
              (lambda (x) x))
            0)))
    (provide main k))"
 42)

(check-prompt
 "composable apply splices relative prompt/winder chains and transitions"
 "(module (app) scheme
    (define t1 (cons 1 1))
    (define t2 (cons 2 2))
    (define k #f)
    (define state 0)
    (define (rec n) (set! state (+ (* state 10) n)))
    (define (main)
      (let ((r (call-with-continuation-prompt
                 (lambda ()
                   (dynamic-wind
                     (lambda () (rec 1))
                     (lambda ()
                       (call-with-continuation-prompt
                         (lambda ()
                           (let ((v (call-with-composable-continuation
                                      (lambda (c) (set! k c) 10)
                                      t1)))
                             (if (= v 10)
                                 10
                                 (abort-current-continuation t2 77))))
                         t2 (lambda (x) (+ x 100))))
                     (lambda () (rec 3))))
                 t1 (lambda (x) x))))
        (if (and (= r 10) (= state 13))
            (call-with-continuation-prompt
              (lambda ()
                (let ((x (k 42)))
                  (if (and (= x 177) (= state 1313)) 42 0)))
              t1 (lambda (x) x))
            0)))
    (provide main t1 t2 k state rec))"
 42)

(check-prompt
 "call/cc works at top level without explicit user prompt"
 "(module (app) scheme
    (define k #f)
    (define (main)
      (let ((v (call/cc (lambda (c) (set! k c) 0))))
        (if (= v 0)
            (k 42)
            v)))
    (provide main k))"
 42)

(check-prompt
 "call/ec escapes from nested computation"
 "(module (app) scheme
    (define (main)
      (+ 1 (call/ec (lambda (k) (+ 10 (k 41))))))
    (provide main))"
 42)

(check-prompt
 "escape continuation outside dynamic extent traps"
 "(module (app) scheme
    (define k #f)
    (define (main)
      (begin
        (call/ec (lambda (c) (set! k c) 0))
        (k 42)
        0))
    (provide main k))"
 19)

(check-prompt
 "delimited capture clones relative prompt and winder chains across GC"
 (string-append
  "(module (app) scheme\n"
  burn-def "\n"
  "(define t1 (cons 1 1))\n"
  "(define t2 (cons 2 2))\n"
  "(define (main)\n"
  "  (call-with-continuation-prompt\n"
  "    (lambda ()\n"
  "      (dynamic-wind\n"
  "        (lambda () 0)\n"
  "        (lambda ()\n"
  "          (call-with-continuation-prompt\n"
  "            (lambda ()\n"
  "              (let ((v (%capture-delimited-continuation t1)))\n"
  "                (burn 3000)\n"
  "                (if (and (eq? (%continuation-boundary-tag v) t1)\n"
  "                         (not (null? (%continuation-prompt-chain v)))\n"
  "                         (eq? (%prompt-tag (%continuation-prompt-chain v)) t2)\n"
  "                         (null? (%prompt-parent (%continuation-prompt-chain v)))\n"
  "                         (not (null? (%continuation-winders v)))\n"
  "                         (eq? (%prompt-entry-winders (%continuation-prompt-chain v))\n"
  "                              (%continuation-winders v))\n"
  "                         (= (%winder-depth (%continuation-winders v)) 1)\n"
  "                         (null? (%winder-parent (%continuation-winders v))))\n"
  "                    42 0)))\n"
  "            t2 (lambda (x) x)))\n"
  "        (lambda () 0)))\n"
  "    t1 (lambda (x) x)))\n"
  "(provide main t1 t2))")
 42 #:semispace 16384)

(check-prompt
 "delimited capture at inner prompt has empty relative chains"
 "(module (app) scheme
    (define t1 (cons 1 1))
    (define t2 (cons 2 2))
    (define (main)
      (call-with-continuation-prompt
        (lambda ()
          (dynamic-wind
            (lambda () 0)
            (lambda ()
              (call-with-continuation-prompt
                (lambda ()
                  (let ((v (%capture-delimited-continuation t2)))
                    (if (and (eq? (%continuation-boundary-tag v) t2)
                             (null? (%continuation-prompt-chain v))
                             (null? (%continuation-winders v)))
                        42 0)))
                t2 (lambda (x) x)))
            (lambda () 0)))
        t1 (lambda (x) x)))
    (provide main t1 t2))"
 42)

(check-prompt
 "delimited capture with no matching prompt traps"
 "(module (app) scheme
    (define (main)
      (begin
        (%capture-delimited-continuation (cons 1 1))
        0))
    (provide main))"
 19)

(printf "tests/backend/scheme-prompt: ok\n")
