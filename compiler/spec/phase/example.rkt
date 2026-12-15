#lang racket/base

;; spec/phase/example.rkt — phase data for two modules.
;;
;;   (module p1 rt
;;     (define-syntax twice ...)                 ; form 0, phase 0 macro
;;     (begin-for-syntax (define (f) g)          ; form 1, phase 1 values
;;                       (define g 10))
;;     (define-var (s64 base) 1)                 ; form 2, phase 0 value
;;     (provide twice base)                      ; phase 0
;;     (provide (for-syntax f g)))               ; phase 1
;;
;;   (module p2 rt
;;     (require p1)                              ; form 0, phase 0
;;     (require (for-syntax p1))                 ; form 1, phase 1
;;     (begin-for-syntax (define n (+ g 1)))     ; form 2, phase 1 value
;;     (define-var (s64 x) (twice 1))            ; form 3, phase 0 value
;;     (provide x))
;;
;; One begin-for-syntax form is one letrec phase body: `f` and `g` see each
;; other.  Separate begin-for-syntax forms are sequential (v1).

(provide p1-base p2-base p1-bindings p1-def-reqs p1-phase-body p1-phase-plan
         p1-transformer-defs p1-transformers p1-store p1-exports p1-iface
         p2-bindings p2-def-reqs p2-imports p2-all-bindings
         p2-phase-body p2-phase-plan p2-store p2-transformers
         p2-exports p2-iface
         slv-twice-phase0 slv-twice-phase slv-f-phase
         free-id-twice-same free-id-twice-vs-f-phase free-id-introduced-twice
         phase-mismatch-diags)

(require racket/list
         racket/hash
         "../../common/api.rkt"
         "../legacy/spec.rkt"
         "../legacy/binding.rkt"
         "../legacy/interface.rkt"
         "phase.rkt")

;; ---------------------------------------------------------------------------
;; scopes

(define scope-world (make-scope-world))
(define p1-scope (new-scope scope-world 'module))
(define p2-scope (new-scope scope-world 'module))
(define p1-base (scope-set-add empty-scope-set p1-scope))
(define p2-base (scope-set-add empty-scope-set p2-scope))

(define (base-stx scopes) (stx '|base| scopes #f (hash)))
(define (id sym scopes) (stx sym scopes #f (hash)))
(define (form scopes d) (datum->syntax (base-stx scopes) d))

(define (mk-def phase space sym scopes form-index)
  (def-req phase space (id sym scopes) form-index 'source))

(define (hname-of bindings name phase)
  (binding-event-hname
   (findf (lambda (e) (and (eq? (binding-event-name e) name)
                           (= (binding-event-phase e) phase)))
          bindings)))

(define (mk-require-req spec phase form-index)
  (require-req spec
               (require-spec-paths spec)
               (require-spec-spaces spec)
               phase 'source #f form-index))

;; ---------------------------------------------------------------------------
;; p1

(define p1-def-reqs
  (list (mk-def 0 'macro 'twice p1-base 0)
        (mk-def 1 'value 'f p1-base 1)
        (mk-def 1 'value 'g p1-base 1)
        (mk-def 0 'value 'base p1-base 2)))

(define-values (p1-bindings p1-defined-table)
  (assign-identities p1-def-reqs 'p1 (scope-set-ids p1-base)))

(define p1-phase-body (collect-phase-body 1 p1-def-reqs))

(define p1-phase-plan (plan-phase-body p1-phase-body p1-bindings))

(define p1-transformer-defs (transformer-defs-of p1-bindings))
(define p1-transformers (transformer-defs->hash p1-transformer-defs))

;; Simulated phase-1 evaluation result: the transformer and the two values.
;; Values are opaque; the store is data.
(define p1-store
  (phase-store-set
   (phase-store-set
    (phase-store-set empty-phase-store
                      (hname-of p1-bindings 'twice 0) '<transformer:twice>)
    (hname-of p1-bindings 'f 1) '(closure f))
   (hname-of p1-bindings 'g 1) 10))

(define p1-provide-phase0
  (provide-req 0 (map parse-provide-spec
                       (list (form p1-base 'twice)
                             (form p1-base 'base)))
               'source #f 3))

(define p1-provide-phase
  (for-syntax-provide-req (map parse-provide-spec
                               (list (form p1-base 'f)
                                     (form p1-base 'g)))
                          #f 5))

(define-values (p1-exports p1-diags)
  (resolve-provides (list p1-provide-phase0 p1-provide-phase)
                    p1-bindings '() empty-initial-env))

(define p1-iface (assemble-interface 'p1 'rt p1-exports '()))

;; ---------------------------------------------------------------------------
;; p2

(define p2-def-reqs
  (list (mk-def 1 'value 'n p2-base 2)
        (mk-def 0 'value 'x p2-base 3)))

(define-values (p2-bindings p2-defined-table)
  (assign-identities p2-def-reqs 'p2 (scope-set-ids p2-base)))

(define p2-require-reqs
  (list (mk-require-req (parse-require-spec 'p1) 0 0)
        (for-syntax-require-req (parse-require-spec 'p1) 1)))

(define-values (p2-imports p2-effective-defs p2-import-diags)
  (resolve-imports p2-require-reqs (hash 'p1 p1-iface) p2-bindings
                   (scope-set-ids p2-base) empty-initial-env))

(define p2-all-bindings (append p2-effective-defs p2-imports))

(define p2-phase-body (collect-phase-body 1 p2-def-reqs))
(define p2-phase-plan (plan-phase-body p2-phase-body p2-effective-defs))

;; Imported macros reuse the provider's hname, so merging the provider's
;; transformer table is enough.
(define p2-transformers
  (hash-union p1-transformers (transformer-defs->hash (transformer-defs-of p2-effective-defs))))

(define p2-store
  (phase-store-set p1-store (hname-of p2-effective-defs 'n 1) 11))

(define p2-provide
  (provide-req 0 (list (parse-provide-spec (form p2-base 'x))) 'source #f 4))

(define-values (p2-exports p2-diags)
  (resolve-provides (list p2-provide) p2-effective-defs p2-imports empty-initial-env))

(define p2-iface (assemble-interface 'p2 'rt p2-exports p2-imports))

;; ---------------------------------------------------------------------------
;; phase-indexed queries

(define (slv id phase)
  (call-with-values (lambda () (syntax-local-value id p2-all-bindings p2-transformers phase))
    list))

(define slv-twice-phase0 (slv (id 'twice p2-base) 0))
(define slv-twice-phase (slv (id 'twice p2-base) 1))
(define slv-f-phase (slv (id 'f p2-base) 1))

(define intro (new-scope scope-world 'macro))
(define introduced-twice (stx 'twice (scope-set-add p2-base intro) #f (hash)))

(define free-id-twice-same
  (free-identifier=?-at (id 'twice p2-base) (id 'twice p2-base) p2-all-bindings 0 'macro))
(define free-id-twice-vs-f-phase
  (free-identifier=?-at (id 'twice p2-base) (id 'f p2-base) p2-all-bindings 1 'value))
(define free-id-introduced-twice
  (free-identifier=?-at introduced-twice (id 'twice p2-base) p2-all-bindings 0 'macro))

;; A phase-0 macro is not importable at phase 1.
(define-values (bad-imports bad-defs phase-mismatch-diags)
  (resolve-imports (list (for-syntax-require-req
                          (parse-require-spec '(only-in p1 twice)) 9))
                   (hash 'p1 p1-iface) '()
                   (scope-set-ids p2-base) empty-initial-env))
