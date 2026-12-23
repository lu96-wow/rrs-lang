#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/port
         racket/vector
         "../../common/api.rkt"
         "../../common/diagnostics.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/declarations.rkt"
         "../../lang/rt/frontend.rkt"
         "../../lang/rt/interface.rkt"
         "../../lang/rt/interface-io.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/frame.rkt"
         "../../backend/rt/compile.rkt")

(define src
  "(module (base) rt
     (struct Pair ((s64 a) (s64 b)))
     (define (s64 c) 5)
     (define (mk (s64 x)) Pair (make Pair (a x) (b (+ x 1))))
     (define (sum (Pair p)) s64 (+ (field-ref p a) (field-ref p b)))
     (provide Pair c mk sum))
   (module (app) rt
     (require (base))
     (define (recv (bool b)) s64 (if b 10 20))
     (lambda-ptr recvptr recv)
     (define (main) s64 (return (+ c (sum (mk 20)))))
     (provide recv recvptr main)
     (entry main))")

(define-values (declared typed diags)
  (compile-rt-source/stages src '<interface-test>))
(check-equal? diags '())
(check-not-false declared)
(check-not-false typed)

(define iface (compile-rt-typed-interface typed declared))
(check-true (rt-interface? iface))
(check-equal? (rt-interface-format-version iface) 'rt-interface-v1)
(check-equal? (rt-interface-abi-version iface) 'rv64-raw-abi-v1)
(check-equal? (rt-interface-entry iface)
              (declared-program-entry-function declared))

(define platform (rt-interface-target-profile iface))
(check-equal? (rt-interface-platform-word-bytes platform) 8)
(check-equal? (rt-interface-platform-frame-header-bytes platform) 16)
(check-equal? (rt-interface-platform-frame-alignment platform) 16)

(define funcs (rt-interface-functions iface))
(define (fn-by-label lbl)
  (or (for/first ([f (in-vector funcs)]
                  #:when (equal? (rt-interface-function-link-label f) lbl))
        f)
      (error 'test "missing function ~a" lbl)))
(define mk (fn-by-label "rt_fn_rel_base__runtime__mk"))
(define mk-ret (rt-interface-function-ret mk))
(check-equal? (rt-interface-return-class mk-ret) 'sret)
(check-true (struct-type? (rt-interface-return-type mk-ret)))
(check-equal? (vector-length (rt-interface-function-params mk)) 2)
(define mk-p0 (vector-ref (rt-interface-function-params mk) 0))
(define mk-sret (vector-ref (rt-interface-function-params mk) 1))
(check-equal? (rt-interface-param-kind mk-p0) 'raw)
(check-equal? (rt-interface-param-index mk-p0) 0)
(check-equal? (rt-interface-param-width mk-p0) 8)
(check-equal? (rt-interface-param-kind mk-sret) 'sret)
(check-equal? (rt-interface-param-index mk-sret) 1)
(check-equal? (rt-interface-param-name mk-sret) 'sret)
(check-equal? (rt-interface-param-width mk-sret) 8)
(check-true (ptr-type? (rt-interface-param-type mk-sret)))
(check-true (>= (rt-interface-function-frame-size mk) 16))
(check-equal? (modulo (rt-interface-function-frame-size mk) 16) 0)

(define sum (fn-by-label "rt_fn_rel_base__runtime__sum"))
(check-equal? (vector-length (rt-interface-function-params sum)) 1)
(define sum-p0 (vector-ref (rt-interface-function-params sum) 0))
(check-equal? (rt-interface-param-kind sum-p0) 'aggregate)
(check-equal? (rt-interface-param-width sum-p0) 16)

(define globals (rt-interface-globals iface))
(define (global-by-label lbl)
  (or (for/first ([g (in-vector globals)]
                  #:when (equal? (rt-interface-global-link-label g) lbl))
        g)
      (error 'test "missing global ~a" lbl)))
(define cg (global-by-label "rt_global_rel_base__runtime__c"))
(check-equal? (rt-interface-global-section cg) 'data)
(check-equal? (rt-interface-global-size cg) 8)
(check-equal? (rt-interface-global-align cg) 8)
(define recvptr-g (global-by-label "rt_global_rel_app__runtime__recvptr"))
(check-equal? (rt-interface-global-section recvptr-g) 'bss)
(check-true (lambda-ptr-type? (rt-interface-global-type recvptr-g)))

(define mods (rt-interface-modules iface))
(check-equal? (vector-length mods) 2)
(define app-mod
  (for/first ([m (in-vector mods)]
              #:when (module-path=? (rt-interface-module-path m) '(app)))
    m))
(check-true (> (vector-length (rt-interface-module-dependencies app-mod)) 0))
(check-true (for/or ([d (in-vector (rt-interface-module-dependencies app-mod))])
              (module-path=? d '(base))))
(check-true (> (vector-length (rt-interface-module-exports app-mod)) 0))

;; deterministic datum + serialization roundtrip
(define d1 (rt-interface->datum iface))
(define d2 (rt-interface->datum (compile-rt-typed-interface typed declared)))
(check-equal? d1 d2)
(define b1 (rt-interface->bytes iface))
(check-equal? b1 (rt-interface->bytes iface))
(define decoded (bytes->rt-interface b1))
(check-equal? (rt-interface->datum decoded) d1)
(define tmp (make-temporary-file "lang-rt-iface-~a.datum"))
(write-rt-interface iface tmp)
(check-equal? (rt-interface->datum (read-rt-interface tmp)) d1)
(delete-file tmp)

;; negative validation: version, duplicate function id, unknown module dep
(define (datum->bytes d)
  (with-output-to-bytes (lambda () (write d))))

(define (replace-field datum tag new-value)
  (for/list ([x (in-list datum)])
    (if (and (pair? x) (eq? (car x) tag))
        (list tag new-value)
        x)))
(define bad-version
  (replace-field d1 'version 'rt-interface-v999))
(check-exn exn:fail?
           (lambda () (bytes->rt-interface (datum->bytes bad-version))))

(define fn-row (cadr (for/first ([x (in-list d1)]
                                 #:when (and (pair? x) (eq? (car x) 'functions)))
                        x)))
(check-exn exn:fail?
           (lambda ()
             (bytes->rt-interface
              (datum->bytes
               (replace-field d1 'functions (list* (car fn-row)
                                                   (car fn-row)
                                                   (cdr fn-row)))))))

(define mod-row
  (for/first ([x (in-list (cadr (for/first ([y (in-list d1)]
                                             #:when (and (pair? y) (eq? (car y) 'modules)))
                                  y)))]
              #:when (equal? (cadr x) '(app)))
    x))
(define fields (cdr mod-row))
(define bad-mod-row
  (list 'module (car fields) (cadr fields)
        (append (caddr fields) '((missing)))
        (cadddr fields)))
(define bad-mods
  (for/list ([x (in-list (cadr (for/first ([y (in-list d1)]
                                           #:when (and (pair? y) (eq? (car y) 'modules)))
                                y)))])
    (if (equal? x mod-row) bad-mod-row x)))
(check-exn exn:fail?
           (lambda ()
             (bytes->rt-interface
              (datum->bytes (replace-field d1 'modules bad-mods)))))

(printf "tests/interface/rt-interface: ok\n")
