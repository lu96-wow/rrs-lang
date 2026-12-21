#lang racket/base

;; Info model/store/view registry determinism and basic entity/srcloc checks.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/set
         (prefix-in ci: "../../core/info/api.rkt")
         "../../driver/session.rkt")

;; ---------------------------------------------------------------------------
;; srcloc / source-id

(define sid (ci:path-source-id "/tmp/example.rt"))
(define loc (ci:srcloc sid 10 20))
(check-true (ci:srcloc? loc))
(check-true (ci:srcloc-valid? loc))
(check-equal? (ci:srcloc->datum loc) '(srcloc "/tmp/example.rt" 10 20))
(check-equal? (ci:source-id->display sid) "/tmp/example.rt")
(define vsid (ci:virtual-source-id "virtual.rt"))
(check-equal? (ci:source-id-kind vsid) 'virtual)
(check-equal? (ci:source-id->display vsid) "virtual.rt")
(check-true (ci:origin? (ci:source-origin loc)))
(check-equal? (ci:origin-kind (ci:source-origin loc)) 'source)
(check-equal? (ci:origin-srcloc (ci:source-origin loc)) loc)

;; ---------------------------------------------------------------------------
;; entity IDs and hygienic identity

(define mid (ci:module-id 'm 'rt))
(check-true (ci:module-id? mid))
(check-equal? (ci:entity-id->datum mid) '(module-id m rt))
(check-true (ci:module-id=? mid (ci:module-id 'm 'rt)))
(check-false (ci:module-id=? mid (ci:module-id 'm 'scheme)))

(define h1 (ci:make-hname 'value (ci:make-module-key '(m) 'runtime 'x) "display-a"))
(define h2 (ci:make-hname 'value (ci:make-module-key '(m) 'runtime 'x) "display-b"))
(define h3 (ci:make-hname 'value (ci:make-module-key '(m) 'runtime 'y) "display-a"))
(check-true (ci:hname=? h1 h2))   ; spelling does not affect identity
(check-false (ci:hname=? h1 h3))

(define s1 (ci:make-scope 1 'module))
(define s2 (ci:make-scope 2 'local))
(define ss (ci:scope-set-add (ci:scope-set-add ci:empty-scope-set s1) s2))
(check-true (ci:scope-set-member? ss s1))
(check-true (ci:scope-set-member? ss s2))
(check-equal? (ci:scope-set-count ss) 2)
(check-true (ci:scope-set-subset? (ci:scope-set-add ci:empty-scope-set s1) ss))
(check-false (ci:scope-set-subset? ss (ci:scope-set-add ci:empty-scope-set s1)))
(check-equal? (ci:scope-set-ids ss) '(2 1))

(define sym (ci:make-symbol-id mid 'value 'runtime 'main))
(define fid (ci:make-function-id mid sym))
(define gid (ci:make-global-id mid sym))
(define pid (ci:make-program-id 'm))
(define wid (ci:make-world-id 'rt))
(define iid (ci:make-image-id 'rt))
(check-equal? (ci:entity-id->datum fid)
              '(function-id (module-id m rt)
                            (symbol-id (module-id m rt) value runtime main)))
(check-equal? (ci:entity-id->datum gid)
              '(global-id (module-id m rt)
                          (symbol-id (module-id m rt) value runtime main)))
(check-equal? (ci:entity-id->datum pid) '(program-id m))
(check-equal? (ci:entity-id->datum wid) '(world-id rt))
(check-equal? (ci:entity-id->datum iid) '(image-id rt))

;; ---------------------------------------------------------------------------
;; store / schema / view registry

(define session (make-compile-session))
(define store (session-store session))
(define registry (session-registry session))

(ci:register-schema!
 store
 (ci:make-facet-schema 'test/value 'module 'single 'test-value
                       #:producer 'test-producer
                       #:views '(sexp summary)))
(session-register-view!
 session 'sexp 'test/value 'module
 (lambda (v _store) (list 'test-sexp v)))
(session-register-view!
 session 'summary 'test/value 'module
 (lambda (v _store) (list 'test-summary (length v))))

(ci:store-put! store (ci:info-key mid 'test/value) '(a b c))
(check-true (ci:store-has? store mid 'test/value))
(check-equal? (ci:store-get store mid 'test/value) '(a b c))
(check-equal? (ci:store-deps store mid 'test/value) '())
(check-equal? (ci:info-key->datum (ci:info-key mid 'test/value))
              '(info-key (module-id m rt) test/value))

(define rendered1
  (ci:render-view-datum store mid 'test/value 'sexp #:registry registry))
(define rendered2
  (ci:render-view-datum store mid 'test/value 'sexp #:registry registry))
(check-equal? rendered1 rendered2)
(check-equal? rendered1
              '(view sexp test/value (module-id m rt) (test-sexp (a b c))))
(check-equal?
 (ci:render-view-datum store mid 'test/value 'summary #:registry registry)
 '(view summary test/value (module-id m rt) (test-summary 3)))

;; summary fallback for a facet without explicit view uses deterministic shape.
(ci:register-schema!
 store
 (ci:make-facet-schema 'test/fallback 'module 'single 'test-value
                       #:producer 'test-producer))
(ci:store-put! store (ci:info-key mid 'test/fallback) '(1 2))
(check-equal?
 (ci:render-view-datum store mid 'test/fallback 'summary #:registry registry)
 '(view summary test/fallback (module-id m rt) (summary (list-count 2))))
(check-equal?
 (ci:render-view-datum store mid 'test/fallback 'sexp #:registry registry)
 '(view sexp test/fallback (module-id m rt) (1 2)))

;; deterministic hash/set printing
(check-equal? (ci:printable-value (hash 'b 2 'a 1))
              '(hash (a 1) (b 2)))
(check-equal? (ci:printable-value (set 3 1 2))
              '(set 1 2 3))

;; entry ordering is deterministic insertion order for store-list
(define mid2 (ci:module-id 'n 'rt))
(ci:store-put! store (ci:info-key mid2 'test/value) '(x))
(check-equal? (map car (ci:store-list store 'test/value))
              (list mid mid2))

;; diagnostics are stored in id order
(ci:store-add-diagnostic!
 store (ci:make-diagnostic 'test 'error mid loc #f 'test-code "first" '() #f))
(ci:store-add-diagnostic!
 store (ci:make-diagnostic 'test 'error mid loc #f 'test-code "second" '() #f))
(define ds (ci:store-diagnostics store))
(check-equal? (length ds) 2)
(check-equal? (map ci:diagnostic-message ds) '("first" "second"))
(check-true (< (ci:diagnostic-id-index (ci:diagnostic-diag-id (car ds)))
               (ci:diagnostic-id-index (ci:diagnostic-diag-id (cadr ds)))))

(printf "tests/info/store-view: ok\n")
