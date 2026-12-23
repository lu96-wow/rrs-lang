#lang racket/base

;; Scheme-side consumer view over rt-interface artifacts.
;;
;; This module only resolves/validates raw rt exports and builds a module-init
;; order.  Scheme value conversion, GC and wrapper generation are separate
;; scheme compiler concerns and are intentionally not encoded here.

(provide (struct-out scheme-rt-import-index)
         (struct-out scheme-rt-function-binding)
         (struct-out scheme-rt-global-binding)
         (struct-out scheme-rt-init-step)
         make-scheme-rt-import-index
         scheme-rt-import-lookup
         scheme-rt-import-init-order)

(require racket/list
         "../../../compiler/common/api.rkt"
         "../../../compiler/lang/rt/interface.rkt")

(struct scheme-rt-function-binding
  (export-name module-path binding-id function)
  #:transparent)

(struct scheme-rt-global-binding
  (export-name module-path binding-id global)
  #:transparent)

(struct scheme-rt-init-step
  (module-path init-label dependencies)
  #:transparent)

(struct scheme-rt-import-index
  (interface
   modules-by-key
   functions-by-id
   globals-by-id)
  #:transparent)

(define (make-scheme-rt-import-index iface)
  (unless (rt-interface? iface)
    (raise-argument-error 'make-scheme-rt-import-index "rt-interface?" iface))
  (scheme-rt-import-index
   iface
   (for/hash ([m (in-vector (rt-interface-modules iface))])
     (values (module-path-key (rt-interface-module-path m)) m))
   (for/hash ([f (in-vector (rt-interface-functions iface))])
     (values (rt-interface-function-binding-id f) f))
   (for/hash ([g (in-vector (rt-interface-globals iface))])
     (values (rt-interface-global-binding-id g) g))))

(define (scheme-rt-import-lookup index module-path export-name)
  (unless (scheme-rt-import-index? index)
    (raise-argument-error 'scheme-rt-import-lookup
                          "scheme-rt-import-index?" index))
  (define mod
    (hash-ref (scheme-rt-import-index-modules-by-key index)
              (module-path-key module-path)
              (lambda ()
                (error 'scheme-rt-import-lookup
                       "rt module not present in interface: ~a"
                       (module-path->datum module-path)))))
  (define exp
    (for/first ([e (in-vector (rt-interface-module-exports mod))]
                #:when (eq? (rt-interface-export-name e) export-name))
      e))
  (unless exp
    (error 'scheme-rt-import-lookup
           "rt module ~a has no export ~a"
           (module-path->datum module-path) export-name))
  (define id (rt-interface-export-binding-id exp))
  (case (rt-interface-export-kind exp)
    [(function)
     (define fn
       (hash-ref (scheme-rt-import-index-functions-by-id index) id
                 (lambda ()
                   (error 'scheme-rt-import-lookup
                          "rt export ~a references missing function ~a"
                          export-name id))))
     (scheme-rt-function-binding export-name module-path id fn)]
    [(global)
     (define g
       (hash-ref (scheme-rt-import-index-globals-by-id index) id
                 (lambda ()
                   (error 'scheme-rt-import-lookup
                          "rt export ~a references missing global ~a"
                          export-name id))))
     (scheme-rt-global-binding export-name module-path id g)]
    [else
     (error 'scheme-rt-import-lookup
            "unsupported rt export kind ~s" (rt-interface-export-kind exp))]))

;; Provider-first init order for the requested rt modules (including their
;; dependencies present in the interface).  Returns a vector of init steps.
(define (scheme-rt-import-init-order index requested-paths)
  (unless (scheme-rt-import-index? index)
    (raise-argument-error 'scheme-rt-import-init-order
                          "scheme-rt-import-index?" index))
  (define modules-by-key (scheme-rt-import-index-modules-by-key index))
  (define visited (make-hash))
  (define visiting (make-hash))
  (define out-rev '())
  (define (visit path chain)
    (define key (module-path-key path))
    (cond
      [(hash-has-key? visited key) (void)]
      [(hash-has-key? visiting key)
       (error 'scheme-rt-import-init-order
              "rt module dependency cycle: ~a"
              (map module-path->datum (reverse (cons path chain))))]
      [else
       (define mod (hash-ref modules-by-key key
                             (lambda ()
                               (error 'scheme-rt-import-init-order
                                      "rt module not present in interface: ~a"
                                      (module-path->datum path)))))
       (hash-set! visiting key #t)
       (for ([dep (in-vector (rt-interface-module-dependencies mod))])
         (visit dep (cons path chain)))
       (hash-remove! visiting key)
       (hash-set! visited key #t)
       (set! out-rev
             (cons (scheme-rt-init-step
                    (rt-interface-module-path mod)
                    (rt-interface-module-init-label mod)
                    (rt-interface-module-dependencies mod))
                   out-rev))]))
  (for ([p (in-list requested-paths)]) (visit p '()))
  (list->vector (reverse out-rev)))
