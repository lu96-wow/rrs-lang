#lang racket/base

;; rt-interface artifact tests: raw compiler-to-compiler metadata only.
;; No scheme conversion/GC semantics may appear in the interface.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/string
         racket/list
         racket/vector
         "../../common/api.rkt"
         "../../driver.rkt"
         "../../lang/rt/interface.rkt"
         "../../lang/rt/interface-io.rkt")

(define source
  "(module (base) rt
     (define (s64 g1) 10)
     (define (s64 g0) 0)
     (define (add (s64 x) (bool y)) s64 (return (+ x 1)))
     (provide (rename-out [add plus]) g1 g0))
   (module (app) rt
     (require (base))
     (define (main) s64 (return (plus 1 #t)))
     (provide main))")

(define-values (image iface)
  (compile-rt-source/interface source '<iface-test>))

(check-true (bytes? image))
(check-true (> (bytes-length image) 0))
(check-true (rt-interface? iface))
(check-equal? (rt-interface-format-version iface) 'rt-interface-v1)
(check-equal? (rt-interface-abi-version iface) 'rv64-raw-abi-v1)
(check-equal? (rt-interface-entry iface) 'app__main)

(define platform (rt-interface-target-profile iface))
(check-equal? (rt-interface-platform-profile platform) 'rv64gc-raw)
(check-equal? (rt-interface-platform-word-bytes platform) 8)
(check-true (> (rt-interface-platform-frame-header-bytes platform) 0))
(check-true (positive? (rt-interface-platform-frame-alignment platform)))

;; modules: deterministic order, init labels, provider dependencies, exports
(define modules (rt-interface-modules iface))
(check-equal? (length (vector->list modules)) 2)
(define base-mod (vector-ref modules 0))
(define app-mod (vector-ref modules 1))
(check-equal? (module-path->datum (rt-interface-module-path base-mod)) '(base))
(check-equal? (rt-interface-module-init-label base-mod)
              'rt_fn_rt_module_init_base)
(check-equal? (rt-interface-module-dependencies base-mod) #())
(check-equal? (module-path->datum (rt-interface-module-path app-mod)) '(app))
(check-equal? (rt-interface-module-init-label app-mod)
              'rt_fn_rt_module_init_app)
(check-equal? (for/list ([d (in-vector (rt-interface-module-dependencies app-mod))])
                (module-path->datum d))
              '((base)))

(define base-exports
  (for/list ([e (in-vector (rt-interface-module-exports base-mod))])
    (list (rt-interface-export-name e)
          (rt-interface-export-binding-id e)
          (rt-interface-export-kind e))))
(check-equal? base-exports
              '((g0 base__g0 global)
                (g1 base__g1 global)
                (plus base__add function)))

;; function descriptors carry raw ABI info, not scheme conversion rules
(define fn-by-id
  (for/hash ([f (in-vector (rt-interface-functions iface))])
    (values (rt-interface-function-binding-id f) f)))
(define add-fn (hash-ref fn-by-id 'base__add))
(check-equal? (rt-interface-function-link-label add-fn) 'rt_fn_base__add)
(define iface-datum (rt-interface->datum iface))
(for ([forbidden (in-list '(scheme fixnum may-gc? state-param boundary-manifest))])
  (check-false (member forbidden iface-datum equal?)
               (format "interface must not contain scheme-specific token ~a"
                       forbidden)))
(define add-params (rt-interface-function-params add-fn))
(check-equal? (length (vector->list add-params)) 2)
(define p0 (vector-ref add-params 0))
(define p1 (vector-ref add-params 1))
(check-equal? (rt-interface-param-name p0) 'x)
(check-equal? (rt-interface-param-type p0) 's64)
(check-equal? (rt-interface-param-width p0) 8)
(check-equal? (rt-interface-param-slot-offset p0) 16)
(check-equal? (rt-interface-param-name p1) 'y)
(check-equal? (rt-interface-param-type p1) 'bool)
(check-equal? (rt-interface-param-width p1) 1)
(check-equal? (rt-interface-param-slot-offset p1) 24)
(check-equal? (rt-interface-param-slot-width p1) 8)
(define add-ret (rt-interface-function-ret add-fn))
(check-equal? (rt-interface-return-class add-ret) 'raw)
(check-equal? (rt-interface-return-type add-ret) 's64)
(check-equal? (rt-interface-return-width add-ret) 8)
(check-true (> (rt-interface-function-frame-size add-fn) 0))
(check-equal? (modulo (rt-interface-function-frame-size add-fn)
                      (rt-interface-function-frame-align add-fn))
              0)

;; globals: static nonzero -> data, zero/runtime init -> bss
(define globals
  (for/hash ([g (in-vector (rt-interface-globals iface))])
    (values (rt-interface-global-binding-id g) g)))
(check-equal? (rt-interface-global-section (hash-ref globals 'base__g1)) 'data)
(check-equal? (rt-interface-global-section (hash-ref globals 'base__g0)) 'bss)
(check-equal? (rt-interface-global-link-label (hash-ref globals 'base__g1))
              '(rt_global base__g1))
(check-true (rt-interface-global-mutable? (hash-ref globals 'base__g1)))

;; deterministic artifact view
(define-values (_img2 iface2)
  (compile-rt-source/interface source '<iface-test>))
(check-equal? (rt-interface->datum iface)
              (rt-interface->datum iface2))

;; versioned serialization roundtrip + deterministic bytes
(define bytes1 (rt-interface->bytes iface))
(define bytes2 (rt-interface->bytes iface2))
(check-true (bytes=? bytes1 bytes2))
(define decoded (bytes->rt-interface bytes1 'test-decode))
(check-equal? (rt-interface->datum decoded) (rt-interface->datum iface))
(define tmp (make-temporary-file "rt-interface-~a.bin"))
(dynamic-wind
  (lambda () (void))
  (lambda ()
    (write-rt-interface iface tmp)
    (define loaded (read-rt-interface tmp))
    (check-equal? (rt-interface->datum loaded) (rt-interface->datum iface)))
  (lambda () (when (file-exists? tmp) (delete-file tmp))))
;; unknown version token is rejected at the serialization boundary
(define bad-version
  (string->bytes/utf-8
   (string-replace (bytes->string/utf-8 bytes1)
                   "rt-interface-v1" "rt-interface-v9")))
(check-exn
 (lambda (e) (regexp-match? #rx"unsupported rt-interface version"
                            (exn-message e)))
 (lambda () (bytes->rt-interface bad-version 'test-decode)))

(printf "tests/lang/rt-interface: ok\n")
