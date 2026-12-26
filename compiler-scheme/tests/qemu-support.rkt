#lang racket/base

;; Shared QEMU subprocess + batched scheme image execution helper.
;;
;; Compiling a full scheme+srt image takes several seconds, so compiling one
;; image per QEMU assertion makes the vertical test suites very slow.  Instead,
;; check-scheme-exit records cases; run-scheme-batch! groups them by semispace
;; and compiles one batch program per group.  Each case still runs in its own
;; fresh QEMU process: a small selector immediate patched into the image picks
;; which case module's main to execute.

(provide qemu-available?
         require-qemu!
         check-exit-code
         check-scheme-exit
         run-scheme-batch!
         compile-scheme-source
         current-scheme-semispace-bytes
         burn-def)

(require racket/list
         racket/file
         racket/port
         rackunit
         (only-in "../driver.rkt" compile-scheme-source)
         (only-in "../backend/scheme/pre-emit.rkt"
                  current-scheme-semispace-bytes))

(define qemu (find-executable-path "qemu-system-riscv64"))

(define (qemu-available?)
  (and qemu #t))

(define (require-qemu! label)
  (unless qemu
    (printf "~a: qemu skipped (qemu-system-riscv64 not found)\n" label)
    (exit 0)))

(define (check-exit-code bytes expected who [timeout-seconds 10])
  (define tmp (make-temporary-file "lang-scheme-qemu-~a.bin"))
  (call-with-output-file tmp #:exists 'replace
    (lambda (o) (write-bytes bytes o)))
  (define-values (proc out in err)
    (subprocess #f #f #f qemu
                "-machine" "virt"
                "-bios" "none"
                "-nographic"
                "-monitor" "none"
                "-serial" "none"
                "-smp" "1"
                "-m" "128M"
                "-device" (format "loader,file=~a,addr=0x80000000,cpu-num=0" tmp)))
  (close-output-port in)
  (define done (make-semaphore))
  (thread (lambda ()
            (subprocess-wait proc)
            (semaphore-post done)))
  (define finished (sync/timeout timeout-seconds (semaphore-peek-evt done)))
  (unless finished
    (subprocess-kill proc #t)
    (subprocess-wait proc))
  (close-input-port out)
  (close-input-port err)
  (define status (if finished (subprocess-status proc) 'timeout))
  (delete-file tmp)
  (check-equal? status expected who)
  (void))

(define burn-def
  "(define (burn n)
     (if (= n 0) 0 (begin (cons n n) (burn (- n 1)))))")

;; ---------------------------------------------------------------------------
;; batch compilation + selector patching

(define pending-cases (box '()))

(define (check-scheme-exit name src expected #:semispace [ss #f])
  ;; Record the case; run-scheme-batch! compiles and executes it in a batch.
  (set-box! pending-cases
            (cons (list name src expected ss) (unbox pending-cases))))

(define (read-source-forms src)
  (call-with-input-string src
    (lambda (in)
      (let loop ([acc '()])
        (define d (read in))
        (if (eof-object? d) (reverse acc) (loop (cons d acc)))))))

(define (datum-contains-symbol? d sym)
  (cond
    [(eq? d sym) #t]
    [(pair? d)
     (or (datum-contains-symbol? (car d) sym)
         (datum-contains-symbol? (cdr d) sym))]
    [(vector? d)
     (for/or ([x (in-vector d)]) (datum-contains-symbol? x sym))]
    [else #f]))

(define (transform-case src idx)
  (define forms (read-source-forms src))
  (define mods (filter (lambda (f)
                         (and (pair? f) (eq? (car f) 'module)))
                       forms))
  (define path-map (make-hash))
  (define (prefixed path)
    (cons (string->symbol (format "batch~a" idx))
          (if (list? path) path (list path))))
  (for ([m (in-list mods)])
    (hash-set! path-map (cadr m) (prefixed (cadr m))))
  (define (rewrite-path p) (hash-ref path-map p p))
  (define (rewrite-require-spec spec)
    (cond
      [(and (pair? spec) (eq? (car spec) 'prefix-in))
       (list 'prefix-in (cadr spec) (rewrite-path (caddr spec)))]
      [(and (pair? spec) (memq (car spec) '(only-in except-in rename-in)))
       (list* (car spec) (rewrite-path (cadr spec)) (cddr spec))]
      [(and (pair? spec) (eq? (car spec) 'combine-in))
       (cons 'combine-in
             (map rewrite-require-spec (cdr spec)))]
      [else (rewrite-path spec)]))
  (define (rewrite-module m)
    (define app-module?
      (or (equal? (cadr m) '(app)) (eq? (cadr m) 'app)))
    (define body
      (for/list ([form (cdddr m)])
        (if (and (pair? form) (eq? (car form) 'require))
            (cons 'require
                  (map rewrite-require-spec (cdr form)))
            form)))
    (define has-main-provide?
      (ormap (lambda (f)
               (and (pair? f) (eq? (car f) 'provide)
                    (datum-contains-symbol? (cdr f) 'main)))
             body))
    (define body*
      (if (or (not app-module?) has-main-provide?)
          body
          (append body (list '(provide main)))))
    (list* 'module (rewrite-path (cadr m)) (caddr m) body*))
  (values path-map (map rewrite-module mods)))

(define (prefix-for idx)
  (string->symbol (format "case~a:" idx)))
(define (case-main-ref idx)
  (string->symbol (format "case~a:main" idx)))

(define (make-batch-source case-srcs selector)
  (define n (length case-srcs))
  (define case-forms
    (append*
     (for/list ([src (in-list case-srcs)] [i (in-naturals)])
       (define-values (_pm forms) (transform-case src i))
       forms)))
  (define requires
    (for/list ([i (in-range n)])
      (list 'prefix-in
            (prefix-for i)
            (list (string->symbol (format "batch~a" i)) 'app))))
  (define (dispatch-expr i)
    (if (= i (sub1 n))
        (list (case-main-ref i))
        (list 'if
              (list '= 's i)
              (list (case-main-ref i))
              (dispatch-expr (add1 i)))))
  (define wrapper
    (list 'module '(app) 'scheme
          (cons 'require requires)
          (list 'define 'batch-selector selector)
          (list 'define '(main)
                (list 'let (list (list 's 'batch-selector))
                      (dispatch-expr 0)))
          '(provide main)))
  (with-output-to-string
    (lambda ()
      (for ([f (in-list case-forms)])
        (write f)
        (newline))
      (write wrapper)
      (newline))))

(define (with-semispace ss thunk)
  (if ss
      (parameterize ([current-scheme-semispace-bytes ss])
        (thunk))
      (thunk)))

(define (find-selector-byte img0 img1)
  (define n (bytes-length img0))
  (let loop ([i 0])
    (cond
      [(>= i n)
       (error 'run-scheme-batch!
              "selector literal did not change the compiled image")]
      [(not (= (bytes-ref img0 i) (bytes-ref img1 i))) i]
      [else (loop (add1 i))])))
(define (patch-selector img idx case-index)
  ;; Scheme fixnum immediate: (value << 3) | 1, encoded by the selector
  ;; initialization `addi rd, zero, imm`; IDX points at instruction byte 2.
  (define tagged (bitwise-ior (arithmetic-shift case-index 3) 1))
  (define out (bytes-copy img))
  (bytes-set! out idx
              (bitwise-ior (bitwise-and (bytes-ref img idx) #x0F)
                           (arithmetic-shift (bitwise-and tagged #xF) 4)))
  (bytes-set! out (add1 idx)
              (bitwise-and (arithmetic-shift tagged -4) #xFF))
  out)

(define (cases-by-semispace cases)
  (define table (make-hash))
  (define order '())
  (for ([c (in-list cases)])
    (define ss (cadddr c))
    (unless (hash-has-key? table ss)
      (set! order (cons ss order))
      (hash-set! table ss '()))
    (hash-set! table ss (cons c (hash-ref table ss))))
  (for/list ([ss (in-list (reverse order))])
    (list ss (reverse (hash-ref table ss)))))

(define (run-case-group ss cases)
  (cond
    [(null? cases) (void)]
    [(null? (cdr cases))
     (define c (car cases))
     (define name (car c))
     (define src (cadr c))
     (define expected (caddr c))
     (define img
       (with-semispace ss (lambda () (compile-scheme-source src))))
     (check-exit-code img expected name)]
    [else
     (define srcs (map cadr cases))
     (define src0 (make-batch-source srcs 0))
     (define src1 (make-batch-source srcs 1))
     (define img0
       (with-semispace ss (lambda () (compile-scheme-source src0))))
     (define img1
       (with-semispace ss (lambda () (compile-scheme-source src1))))
     (define idx (find-selector-byte img0 img1))
     (for ([c (in-list cases)] [i (in-naturals)])
       (define name (car c))
       (define expected (caddr c))
       (define img
         (cond
           [(= i 0) img0]
           [(= i 1) img1]
           [else (patch-selector img0 idx i)]))
       (check-exit-code img expected name))]))

(define (run-scheme-batch! _label)
  (define cases (reverse (unbox pending-cases)))
  (set-box! pending-cases '())
  (for ([group (in-list (cases-by-semispace cases))])
    (run-case-group (car group) (cadr group)))
  (void))
