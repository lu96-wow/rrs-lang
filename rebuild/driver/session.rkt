#lang racket/base

;; Compile session: a compilation-local store, view registry, diagnostics and
;; explicit translator-private state (legacy scope-world/caches only).

(provide (struct-out compile-session)
         make-compile-session
         session-store session-registry session-legacy-ref session-legacy-set!
         session-legacy-box session-diagnostics raise-session-diagnostics!
         session-register-view!)

(require "../core/info/api.rkt")

(struct compile-session (store registry legacy) #:transparent)

(define (make-compile-session
         #:registry [registry default-view-registry]
         #:store [store (make-compile-store)])
  (compile-session store registry (make-hash)))

(define (session-store s) (compile-session-store s))
(define (session-registry s) (compile-session-registry s))

(define (session-legacy-ref s key [default #f])
  (hash-ref (compile-session-legacy s) key default))

(define (session-legacy-set! s key value)
  (hash-set! (compile-session-legacy s) key value)
  value)

(define (session-legacy-box s key maker)
  (hash-ref! (compile-session-legacy s) key maker))

(define (session-diagnostics s)
  (store-diagnostics (session-store s)))

(define (raise-session-diagnostics! s [debug? #f])
  (define ds (session-diagnostics s))
  (when (pair? ds)
    (error 'compiler "~a" (diagnostics->text ds debug?))))

(define (session-register-view! s id facet entity-kind run
                                #:deterministic? [det #t])
  (register-view! id facet entity-kind run
                  #:deterministic? det
                  #:registry (session-registry s)))
