#lang racket/base

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../common/module-graph.rkt"
         (except-in "../../macro/api.rkt" module-syntax)
         "../../lang/rt/reader.rkt"
         "../../lang/rt/syntax.rkt")

;; Make any rackunit failure abort the test process.
(current-check-handler (lambda (ci) (raise ci)))

;; Macro-frontend tests read rt syntax without the default syntax modules.
(define (read-syntax-string str [name '<rt>])
  (read-program-string str name #:default-module-paths '()))

;; Tests focus on the language-facing body.  Module protocol forms are kept in
;; the macro program for the language core, but are not part of these macro
;; expansion assertions.
(define (protocol-form? f)
  (define e (syntax-list-elements f))
  (and e (memq (stx-e (car e)) '(require provide replace layout-bind bind-rt-entry))))

(define (module-syntax m)
  (for/list ([f (in-list (macro-module-syntax m))]
             #:unless (protocol-form? f))
    f))

(define (module-export mod name)
  (findf (lambda (e) (eq? (macro-export-name e) name))
         (macro-interface-exports (module-iface mod))))

;; ---------------------------------------------------------------------------
;; reader

(check-equal?
 (map stx->datum (read-syntax-string "(a (b . c) #(1 2) #u8(1 2) #\\a #t 12 \"x\")"))
 '((a (b . c) (#%vector 1 2) (#%bytes 1 2) (#%utf8 a) #t 12 (#%string 120))))

(check-true
 (srcloc? (stx-srcloc (car (read-syntax-string "(x)")))))

;; ---------------------------------------------------------------------------
;; scope sets and resolution

(define scope-world (make-scope-world))
(define test-module-scope (new-scope scope-world 'module))
(define outer (new-scope scope-world 'local))
(define inner (new-scope scope-world 'local))
(define base (scope-set-add empty-scope-set test-module-scope))
(define outer-ss (scope-set-add base outer))
(define inner-ss (scope-set-add outer-ss inner))

(define k-outer (make-key scope-world 'a))
(define k-inner (make-key scope-world 'a))
(void (add-binding! scope-world outer-ss 'value 'a
              (make-binding 'variable k-outer (hname 'value k-outer 'a))))
(void (add-binding! scope-world inner-ss 'value 'a
              (make-binding 'variable k-inner (hname 'value k-inner 'a))))

(define user-id (stx 'a outer-ss #f (hash)))
(define inner-id (stx 'a inner-ss #f (hash)))
(check-equal? (binding-payload (resolve scope-world user-id phase-runtime 'value #f)) k-outer)
(check-equal? (binding-payload (resolve scope-world inner-id phase-runtime 'value #f)) k-inner)
(check-true (free-identifier=? scope-world user-id user-id))
(check-false (free-identifier=? scope-world user-id inner-id))
(check-false (bound-identifier=? user-id inner-id))

;; ---------------------------------------------------------------------------
;; phase-indexed bindings

(define phase-scopes (scope-set-add empty-scope-set (new-scope scope-world 'local)))
(define k-runtime (make-key scope-world 'p))
(define k-syntax (make-key scope-world 'p))
(void (add-binding! scope-world phase-scopes 'value 'p
                    (make-binding 'variable k-runtime)
                    phase-runtime))
(void (add-binding! scope-world phase-scopes 'value 'p
                    (make-binding 'variable k-syntax)
                    phase-syntax))
(define phase-id (stx 'p phase-scopes #f (hash)))
(check-equal? (binding-payload (resolve scope-world phase-id phase-runtime 'value #f))
              k-runtime)
(check-equal? (binding-payload (resolve scope-world phase-id phase-syntax 'value #f))
              k-syntax)
(check-equal? (resolve-value-hname scope-world phase-id)
              (binding-hname (resolve scope-world phase-id phase-runtime 'value #f)))

(define k-label (make-key scope-world 'l))
(void (add-binding! scope-world phase-scopes 'label 'l
                    (make-binding 'label k-label)
                    phase-runtime))
(define label-id (stx 'l phase-scopes #f (hash)))
(check-equal? (binding-payload (resolve scope-world label-id phase-runtime 'label #f))
              k-label)
(check-true (free-identifier=? scope-world label-id label-id phase-runtime 'label))

;; ---------------------------------------------------------------------------
;; macro-introduced binding hygiene

(define intro (new-scope scope-world 'macro))
(define h-local (new-scope scope-world 'local))
(define user-scopes (scope-set-add base h-local))
(define macro-scopes (scope-set-add user-scopes intro))
(define k-user (make-key scope-world 'a))
(define k-macro (make-key scope-world 'a))
(void (add-binding! scope-world user-scopes 'value 'a
              (make-binding 'variable k-user (hname 'value k-user 'a))))
(void (add-binding! scope-world macro-scopes 'value 'a
              (make-binding 'variable k-macro (hname 'value k-macro 'a))))
(define user-ref (stx 'a user-scopes #f (hash)))
(define macro-ref (stx 'a macro-scopes #f (hash)))
(check-equal? (binding-payload (resolve scope-world user-ref phase-runtime 'value #f)) k-user)
(check-equal? (binding-payload (resolve scope-world macro-ref phase-runtime 'value #f)) k-macro)
(check-false (hname=? (binding-hname (resolve scope-world user-ref phase-runtime 'value #f))
                      (binding-hname (resolve scope-world macro-ref phase-runtime 'value #f))))

;; Macro-introduced identifiers carry a distinct introduction scope even when
;; a language binder later adds the same local scope to both.
(define pe-hyg
  (expand-program
   (read-syntax-string
    "(module h rt
       (define-syntax wow (syntax-rules () ((_ ) (define a 0))))
       (block (define a 1) (wow)))")))
(define (collect-a-ids s)
  (define acc '())
  (define (walk x)
    (cond
      [(identifier? x)
       (when (eq? (stx-e x) 'a) (set! acc (cons x acc)))]
      [(stx? x)
       (define e (stx-e x))
       (cond
         [(pair? e) (walk (car e)) (walk (cdr e))]
         [(vector? e) (for ([y (in-vector e)]) (walk y))]
         [else (void)])]))
  (walk s)
  acc)
(define a-ids (collect-a-ids (car (module-syntax (program-module pe-hyg 'h)))))
(check-equal? (length a-ids) 2)
(check-false (scope-set=? (stx-scopes (car a-ids)) (stx-scopes (cadr a-ids))))

;; ---------------------------------------------------------------------------
;; module expansion and macro graph

(define (expand-src src)
  (expand-program (read-syntax-string src)))

(define pe
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide inc))
    (module app rt
      (require lib)
      (define-var (s64 x) (inc 1))
      (provide x))"))

(check-equal? (program-expand-order pe) '(lib app))
(define app (program-module pe 'app))
(check-equal? (map stx->datum (module-syntax app))
              '((define-var (s64 x) (+ 1 1))))
(check-true (and (module-export (program-module pe 'lib) 'inc) #t))

;; Macro-generated require participates in the graph.
(define pe2
  (expand-src
   "(module a rt
      (define-syntax req (syntax-rules () ((_ p) (require p))))
      (req b)
      (define-var (s64 x) 1)
      (provide x))
    (module b rt
      (define-var (s64 y) 2)
      (provide y))"))
(check-equal? (program-expand-order pe2) '(b a))

;; Value-only require creates a runtime edge but not a macro-expansion edge.
(define pe3
  (expand-src
   "(module a rt
      (require (only-in b (value x)))
      (provide y))
    (module b rt
      (define-var (s64 x) 1)
      (provide x))"))
(check-equal? (program-expand-order pe3) '(a b))

;; Macro require cycle is rejected.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module a rt (require b) (provide x))
               (module b rt (require a) (provide y))")))

;; Actual DFS expansion order is recorded, not recomputed by a post-hoc sort.
(define pe-order
  (expand-src
   "(module app rt (require lib) (provide x))
    (module util rt (provide y))
    (module lib rt
      (define-syntax m (syntax-rules () ((_ ) 1)))
      (provide m))"))
(check-equal? (macro-program-source-order pe-order) '(app util lib))
(check-equal? (macro-program-expansion-order pe-order) '(lib app util))
(check-equal? (program-expand-order pe-order) '(lib app util))

;; Every require target, including a value-only one, must resolve to a
;; module-graph node.  On-demand loading registers it and expands it later.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module a rt
                 (require (only-in missing (value x)))
                 (provide y))")))

(define value-load-log '())
(define pe-value-load
  (expand-program
   (read-syntax-string
    "(module app rt
       (require (only-in lib (value x)))
       (provide y))")
   #:load-module
   (lambda (p)
     (set! value-load-log (cons p value-load-log))
     (datum->syntax #f
                    '(module lib rt
                       (define-var (s64 x) 1)
                       (provide x))))))
(check-equal? value-load-log '(lib))
(check-equal? (program-expand-order pe-value-load) '(app lib))
(check-true (and (program-module pe-value-load 'lib) #t))
(check-true (module-graph-has-node? (program-module-graph pe-value-load) 'lib))
(check-equal?
 (map require-edge->datum
      (module-graph-require-edges (program-module-graph pe-value-load)))
 '((require-edge app lib (require (only-in lib (value x)))
                 (only-in lib (value x)) runtime source #f 0)))

;; Host modules are graph nodes even though they are not program roots.
(define pe-host
  (expand-program
   (read-syntax-string
    "(module m rt
       (require rt-syntax)
       (define-var (s64 x) (cond [#t 1] [else 2]))
       (provide x))")
   #:host-modules (hash 'rt-syntax rt-syntax-host-module)))
(check-true (module-graph-has-node? (program-module-graph pe-host) 'rt-syntax))
(check-equal? (program-expand-order pe-host) '(m))
(check-equal? (module-graph-order (program-module-graph pe-host)) '(rt-syntax m))

;; Require form indices are per importer, not one global counter.
(define pe-local-index
  (expand-src
   "(module lib rt (require util) (provide m))
    (module util rt (provide y))
    (module app rt (require lib) (provide x))"))
(define local-index-graph (program-module-graph pe-local-index))
(check-equal?
 (map require-edge-form-index
      (module-graph-require-edges/from local-index-graph 'lib))
 '(0))
(check-equal?
 (map require-edge-form-index
      (module-graph-require-edges/from local-index-graph 'app))
 '(0))

;; syntax-rules ellipsis and literal matching.
(define pe4
  (expand-src
   "(module m rt
      (define-syntax mk (syntax-rules () ((_ x ...) (list x ...))))
      (define-syntax lit (syntax-rules (else) ((_ else) 1) ((_ x) 2)))
      (define-var (s64 a) (mk 1 2 3))
      (define-var (s64 b) (lit else))
      (define-var (s64 c) (lit nope))
      (provide a b c))"))
(define m4 (program-module pe4 'm))
(check-equal? (map stx->datum (module-syntax m4))
              '((define-var (s64 a) (list 1 2 3))
                (define-var (s64 b) 1)
                (define-var (s64 c) 2)))

;; Phase prelude and begin-for-syntax.
(define pe5
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define n (let* ((x 1) (y (+ x 1)))
                    (cond ((= y 2) 10) (else 20)))))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-var (s64 a) (get))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe5 'm)))
              '((define-var (s64 a) 10)))

;; Provide selectors preserve the exported binding identity.
(define pe6
  (expand-src
   "(module l rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (define-syntax b (syntax-rules () ((_ ) 2)))
      (provide (rename-out [a c]) (prefix-out p: b)))"))
(define l6 (program-module pe6 'l))
(check-true (and (module-export l6 'c) #t))
(check-true (and (module-export l6 'p:b) #t))
(check-false (module-export l6 'a))

;; Each require/provide form records only its own macro projection.
(define pe-protocol
  (expand-src
   "(module lib rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (define-syntax b (syntax-rules () ((_ ) 2)))
      (provide a b))
    (module m rt
      (require (only-in lib a))
      (require (only-in lib b))
      (provide a)
      (provide b))"))
(define m-protocol (program-module pe-protocol 'm))
(check-equal?
 (map (lambda (r) (map macro-import-name (macro-require-imports r)))
      (macro-protocol-requires (macro-module-protocol m-protocol)))
 '((a) (b)))
(check-equal?
 (map (lambda (r) (map macro-export-name (macro-provide-exports r)))
      (macro-protocol-provides (macro-module-protocol m-protocol)))
 '((a) (b)))

;; syntax-case / with-syntax.
(define pe7
  (expand-src
   "(module m rt
      (define-syntax m
        (lambda (stx)
          (syntax-case stx (=>)
            ((_ x => y) (syntax (list x y)))
            ((_ x ...) (with-syntax ((n 9))
                         (syntax (list x ... n)))))))
      (define-var (s64 a) (m 1 => 2))
      (define-var (s64 b) (m 1 2 3))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe7 'm)))
              '((define-var (s64 a) (list 1 2))
                (define-var (s64 b) (list 1 2 3 9))))

;; A macro-generated local macro does not overwrite a user macro with the
;; same spelling; scope resolution picks the user macro.
(define pe8
  (expand-src
   "(module m rt
      (define-syntax wow
        (syntax-rules ()
          ((_ ) (define-syntax x (syntax-rules () ((_ ) 1))))))
      (define-syntax x (syntax-rules () ((_ ) 2)))
      (wow)
      (define-var (s64 a) (x))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe8 'm)))
              '((define-var (s64 a) 2)))

;; Conflicting macro exports are rejected unless overridden.
(check-exn syntax-exn?
           (lambda ()
             (expand-src
              "(module l rt
                 (define-syntax a (syntax-rules () ((_ ) 1)))
                 (define-syntax b (syntax-rules () ((_ ) 2)))
                 (provide (rename-out [a x] [b x])))")))
(check-true
 (and (expand-src
       "(module l rt
          (define-syntax a (syntax-rules () ((_ ) 1)))
          (define-syntax b (syntax-rules () ((_ ) 2)))
          (replace (provide (rename-out [a x] [b x]))))")
      #t))

;; A provide wrapped in replace is still node data in the shared module graph.
(define pe-provide-replace
  (expand-src
   "(module m rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (define-syntax b (syntax-rules () ((_ ) 2)))
      (replace (provide (rename-out [a x] [b x]))))"))
(check-equal?
 (module-node->datum
  (module-graph-node (program-module-graph pe-provide-replace) 'm))
 '(module-node m rt ()
               ((provide (rename-out [a x] [b x])))))

;; Protocol forms are only valid at module top level.
(check-exn syntax-exn?
           (lambda ()
             (expand-src
              "(module m rt (language-form (require lib)) (provide x))")))

;; Custom syntax-rules ellipsis.
(define pe9
  (expand-src
   "(module m rt
      (define-syntax mk
        (syntax-rules ::: ()
          ((_ x :::) (list x :::))))
      (define-var (s64 a) (mk 1 2 3))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe9 'm)))
              '((define-var (s64 a) (list 1 2 3))))

;; syntax-case fenders.
(define pe10
  (expand-src
   "(module m rt
      (define-syntax m
        (lambda (stx)
          (syntax-case stx ()
            ((_ x) (number? (syntax->datum (syntax x))) (syntax 1))
            ((_ x) (syntax 2)))))
      (define-var (s64 a) (m 3))
      (define-var (s64 b) (m z))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe10 'm)))
              '((define-var (s64 a) 1) (define-var (s64 b) 2)))

;; phase case and begin0.
(define pe11
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define n (case 2 ((1) 10) ((2 3) 20) (else 30)))
        (define k (begin0 1 2 3)))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-syntax getk (lambda (stx) (datum->syntax stx k)))
      (define-var (s64 a) (get))
      (define-var (s64 b) (getk))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe11 'm)))
              '((define-var (s64 a) 20) (define-var (s64 b) 1)))

;; Macro entries carry a macro type.
(define pe12
  (expand-src
   "(module m rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (provide a))"))
(define a-entry
  (module-export (program-module pe12 'm) 'a))
(check-true (eq? (macro-export-kind a-entry) 'transformer))

;; (... ...) escape produces a literal ellipsis.
(define pe13
  (expand-src
   "(module m rt
      (define-syntax mk
        (syntax-rules () ((_ ) (quote (... ...)))))
      (define-var (s64 a) (mk))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe13 'm)))
              '((define-var (s64 a) (quote (...)))))

;; Nested ellipsis in patterns and templates.
(define pe14
  (expand-src
   "(module m rt
      (define-syntax m
        (syntax-rules ()
          ((_ (x ...) ...) (list (list x ...) ...))))
      (define-var (s64 a) (m (1 2) (3 4)))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe14 'm)))
              '((define-var (s64 a) (list (list 1 2) (list 3 4)))))

;; Macro import spec selectors.
(define (expand-import spec use)
  (expand-src
   (format "(module lib rt
              (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
              (provide inc))
            (module app rt
              (require ~a)
              (define-var (s64 x) (~a 1))
              (provide x))"
           spec use)))
(check-equal? (map stx->datum
                   (module-syntax (program-module (expand-import "(only-in lib inc)" "inc") 'app)))
              '((define-var (s64 x) (+ 1 1))))
(check-equal? (map stx->datum
                   (module-syntax (program-module (expand-import "(rename-in lib [inc plus1])" "plus1") 'app)))
              '((define-var (s64 x) (+ 1 1))))
(check-equal? (map stx->datum
                   (module-syntax (program-module (expand-import "(prefix-in l: lib)" "l:inc") 'app)))
              '((define-var (s64 x) (+ 1 1))))

;; Module-local macro names are letrec: a macro can be used before its
;; definition, and a macro transformer may refer to a later macro.
(define pe16a
  (expand-src
   "(module m rt
      (define-var (s64 x) (a 1))
      (define-syntax a (syntax-rules () ((_ n) (b n))))
      (define-syntax b (syntax-rules () ((_ n) (+ n 1))))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe16a 'm)))
              '((define-var (s64 x) (+ 1 1))))

;; All begin-for-syntax forms of a module form one phase letrec body.
(define pe16b
  (expand-src
   "(module m rt
      (begin-for-syntax (define a (lambda () b)))
      (begin-for-syntax (define b 2))
      (define-syntax get (lambda (stx) (datum->syntax stx (a))))
      (define-var (s64 x) (get))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe16b 'm)))
              '((define-var (s64 x) 2)))

;; begin-for-syntax is letrec.
(define pe16
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define a (lambda () b))
        (define b 2))
      (define-syntax get (lambda (stx) (datum->syntax stx (a))))
      (define-var (s64 x) (get))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe16 'm)))
              '((define-var (s64 x) 2)))

;; all-from-out re-exports the original macro identity through an
;; intermediate module.
(define pe17
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide inc))
    (module mid rt
      (require lib)
      (provide (all-from-out lib)))
    (module app rt
      (require mid)
      (define-var (s64 x) (inc 1))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe17 'app)))
              '((define-var (s64 x) (+ 1 1))))

;; A macro-generated require installs a macro binding at module-scope; a later
;; explicit provide can re-export it with the provider's identity.
(define pe17b
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide inc))
    (module mid rt
      (define-syntax req (syntax-rules () ((_ p) (require p))))
      (req lib)
      (provide inc))
    (module app rt
      (require mid)
      (define-var (s64 x) (inc 1))
      (provide x))"))
(check-equal? (hname->datum
               (macro-export-hname
                (module-export (program-module pe17b 'mid) 'inc)))
              '(module-ref lib runtime inc))
(check-equal? (map stx->datum (module-syntax (program-module pe17b 'app)))
              '((define-var (s64 x) (+ 1 1))))

;; Selector composition across modules: prefix-in + rename-in on the require
;; side, rename-out + prefix-out on the provide side.  Macro identity stays
;; with lib.
(define pe17c
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (define-syntax dec (syntax-rules () ((_ x) (- x 1))))
      (provide inc dec))
    (module mid rt
      (require (prefix-in l: (rename-in lib [inc plus] [dec minus])))
      (provide (rename-out [l:plus add])
               (prefix-out p: l:minus)))
    (module app rt
      (require mid)
      (define-var (s64 a) (add 1))
      (define-var (s64 b) (p:l:minus 2))
      (provide a b))"))
(check-equal? (hname->datum
               (macro-export-hname
                (module-export (program-module pe17c 'mid) 'add)))
              '(module-ref lib runtime inc))
(check-equal? (hname->datum
               (macro-export-hname
                (module-export (program-module pe17c 'mid) 'p:l:minus)))
              '(module-ref lib runtime dec))
(check-equal? (map stx->datum (module-syntax (program-module pe17c 'app)))
              '((define-var (s64 a) (+ 1 1))
                (define-var (s64 b) (- 2 1))))

;; except-out works on macro definitions, and all-defined-out excludes imports.
(define pe17d
  (expand-src
   "(module lib rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (provide a))
    (module mid rt
      (require lib)
      (define-syntax b (syntax-rules () ((_ ) 2)))
      (define-syntax c (syntax-rules () ((_ ) 3)))
      (provide (all-from-out lib)
               (except-out (all-defined-out) c)))"))
(define mid17d (program-module pe17d 'mid))
(check-true (and (module-export mid17d 'a) #t))
(check-true (and (module-export mid17d 'b) #t))
(check-false (module-export mid17d 'c))

;; require selectors: except-in and bare-name only-in.
(define pe17d2
  (expand-src
   "(module lib rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (define-syntax b (syntax-rules () ((_ ) 2)))
      (provide a b))
    (module m rt
      (require (except-in lib a))
      (define-var (s64 x) (b))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe17d2 'm)))
              '((define-var (s64 x) 2)))

(define pe17d3
  (expand-src
   "(module lib rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (provide a))
    (module m rt
      (require (only-in lib a))
      (define-var (s64 x) (a))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe17d3 'm)))
              '((define-var (s64 x) 1)))

;; Host modules use the same require selectors.
(define rt-prefixed-pe
  (expand-program
   (read-program-string
    "(module m rt
       (require (prefix-in r: rt-syntax))
       (define-var (s64 x) (r:cond [#t 1] [else 2]))
       (provide x))")
   #:host-modules (hash 'rt-syntax rt-syntax-host-module)))
(check-equal? (map stx->datum (module-syntax (program-module rt-prefixed-pe 'm)))
              '((define-var (s64 x) (if #t 1 2))))

;; (replace (require lib)) replaces a conflicting local macro definition; the
;; local definition is removed from printable module data.
(define pe17e
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide inc))
    (module m rt
      (define-syntax inc (syntax-rules () ((_ x) 999)))
      (replace (require lib))
      (provide inc))
    (module app rt
      (require m)
      (define-var (s64 x) (inc 1))
      (provide x))"))
(define m17e (program-module pe17e 'm))
(check-equal? (module-definitions m17e) '())
(check-equal? (map (lambda (be) (macro-binding-origin be))
                   (module-bindings m17e))
              '())
(check-equal? (map (lambda (be) (macro-binding-origin be))
                   (module-import-bindings m17e))
              '(imported))
(check-equal? (map stx->datum (module-syntax (program-module pe17e 'app)))
              '((define-var (s64 x) (+ 1 1))))

;; A replacing require supersedes old macro-import data for the names it
;; installs; the old provider cannot be re-exported afterwards.
(define pe17e2
  (expand-src
   "(module lib1 rt
      (define-syntax inc (syntax-rules () ((_ x) 1)))
      (provide inc))
    (module lib2 rt
      (define-syntax inc (syntax-rules () ((_ x) 2)))
      (provide inc))
    (module m rt
      (require lib1)
      (replace (require lib2))
      (provide inc))
    (module app rt
      (require m)
      (define-var (s64 x) (inc 1))
      (provide x))"))
(define m17e2 (program-module pe17e2 'm))
(check-equal?
 (map (lambda (be) (hname->datum (macro-binding-hname be)))
      (module-import-bindings m17e2))
 '((module-ref lib2 runtime inc)))
(check-equal? (hname->datum
               (macro-export-hname (module-export m17e2 'inc)))
              '(module-ref lib2 runtime inc))
(check-equal? (map stx->datum (module-syntax (program-module pe17e2 'app)))
              '((define-var (s64 x) 2)))

;; Requiring the same binding twice is idempotent; import data is not duplicated.
(define pe17e3
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide inc))
    (module m rt
      (require lib)
      (require lib)
      (provide inc))
    (module app rt
      (require m)
      (define-var (s64 x) (inc 1))
      (provide x))"))
(define m17e3 (program-module pe17e3 'm))
(check-equal?
 (map (lambda (be) (hname->datum (macro-binding-hname be)))
      (module-import-bindings m17e3))
 '((module-ref lib runtime inc)))
(check-equal? (map stx->datum (module-syntax (program-module pe17e3 'app)))
              '((define-var (s64 x) (+ 1 1))))

;; A local macro definition wrapped in replace replaces an imported macro.
(define pe17f
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide inc))
    (module m rt
      (require lib)
      (replace (define-syntax inc (syntax-rules () ((_ x) 999))))
      (provide inc))
    (module app rt
      (require m)
      (define-var (s64 x) (inc 1))
      (provide x))"))
(define m17f (program-module pe17f 'm))
(check-equal? (map (lambda (be) (macro-binding-origin be))
                   (module-import-bindings m17f))
              '())
(check-equal? (hname->datum
               (macro-export-hname (module-export m17f 'inc)))
              '(module-ref m runtime inc))
(check-equal? (map stx->datum (module-syntax (program-module pe17f 'app)))
              '((define-var (s64 x) 999)))

;; Local conflicts are errors; only an explicit (replace ...) may supersede.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module m rt
                 (define-syntax a (syntax-rules () ((_ ) 1)))
                 (define-syntax a (syntax-rules () ((_ ) 2)))
                 (provide a))")))

(define pe17g
  (expand-src
   "(module m rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (replace (define-syntax a (syntax-rules () ((_ ) 2))))
      (define-var (s64 x) (a))
      (provide x))"))
(check-equal? (map stx->datum (module-syntax (program-module pe17g 'm)))
              '((define-var (s64 x) 2)))

;; A begin under replace is rebuilt from language-facing children only; pure
;; macro definitions stay in the macro environment.
(define pe-replace-begin
  (expand-src
   "(module m rt
      (replace (begin
                 (define-syntax a (syntax-rules () ((_ ) 1)))
                 (define-var (s64 x) 1)))
      (provide a x))"))
(check-equal? (map stx->datum
                   (macro-module-syntax (program-module pe-replace-begin 'm)))
              '((replace (begin (define-var (s64 x) 1)))
                (provide a x)))

(define pe-replace-begin-macro-only
  (expand-src
   "(module m rt
      (replace (begin (define-syntax a (syntax-rules () ((_ ) 1)))))
      (provide a))"))
(check-equal? (map stx->datum
                   (macro-module-syntax
                    (program-module pe-replace-begin-macro-only 'm)))
              '((provide a)))

;; Import vs local definition is an error unless the require is replaced.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module lib rt
                 (define-syntax a (syntax-rules () ((_ ) 1)))
                 (provide a))
               (module m rt
                 (define-syntax a (syntax-rules () ((_ ) 2)))
                 (require lib)
                 (provide a))")))

;; Duplicate / unknown modules are rejected.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module a rt (provide x))
               (module a rt (provide y))")))
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module a rt (require missing) (provide x))")))

;; quasiquote family.
(define pe18
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define n (quasiquote (1 (unquote (+ 1 1))
                                (unquote-splicing (list 3 4)))))
        (define v (quasiquote #(1 (unquote (+ 1 1))
                                  (unquote-splicing (list 3 4)))))
        (define d (quasiquote (a . b))))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-syntax getv (lambda (stx) (datum->syntax stx v)))
      (define-syntax getd (lambda (stx) (datum->syntax stx d)))
      (define-var (s64 a) (get))
      (define-var (s64 b) (getv))
      (define-var (s64 c) (getd))
      (provide a b c))"))
(check-equal? (map stx->datum (module-syntax (program-module pe18 'm)))
              '((define-var (s64 a) (1 2 3 4))
                (define-var (s64 b) (#%vector 1 2 3 4))
                (define-var (s64 c) (a . b))))

;; Nested quasiquote preserves the inner form and lowers one unquote level.
(define pe19
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define n (quasiquote (a (quasiquote (b (unquote (unquote (+ 1 2)))))))))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-var (s64 a) (get))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe19 'm)))
              '((define-var (s64 a) (a (quasiquote (b (unquote 3)))))))

;; Language built-in macros are ordinary modules.  A language reader injects a
;; normal `require` into the module body; the expander has no prelude table.
(define pe20
  (expand-src
   "(module rt-syntax rt
       (define-syntax prelude-form (syntax-rules () ((_ x) x)))
       (provide prelude-form))
     (module m rt
       (require rt-syntax)
       (define-var (s64 a) (prelude-form 1))
       (provide a))"))
(check-eq? (scope-kind (scope-set-max (module-scope (program-module pe20 'm)))) 'module)
(check-equal? (map stx->datum (module-syntax (program-module pe20 'm)))
              '((define-var (s64 a) 1)))

;; Custom ellipsis inside nested patterns.
(define pe21
  (expand-src
   "(module m rt
      (define-syntax m
        (syntax-rules ::: ()
          ((_ (x :::) :::) (list (list x :::) :::))))
      (define-var (s64 a) (m (1 2) (3)))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe21 'm)))
              '((define-var (s64 a) (list (list 1 2) (list 3)))))

;; Cross-kind dependency cycle is legal.  This internal graph test uses
;; explicit space selectors to isolate edge kinds; user surface uses bare names.
(define pe22
  (expand-src
   "(module a rt
      (require (only-in b (macro m)))
      (define-var (s64 x) (m 1))
      (provide x))
    (module b rt
      (require (only-in a (value x)))
      (define-syntax m (syntax-rules () ((_ y) (+ y 1))))
      (provide m x))"))
(check-equal? (program-expand-order pe22) '(b a))

;; `or` evaluates its test expression once.
(define pe23
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define b (box 0))
        (define n (or (begin (set-box! b (+ (unbox b) 1)) #t) #f))
        (define c (unbox b)))
      (define-syntax getn (lambda (stx) (datum->syntax stx n)))
      (define-syntax getc (lambda (stx) (datum->syntax stx c)))
      (define-var (s64 a) (getn))
      (define-var (s64 b) (getc))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe23 'm)))
              '((define-var (s64 a) #t) (define-var (s64 b) 1)))

;; Phase internal definitions use letrec semantics.
(define pe24
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define f (lambda ()
                    (define x (lambda () y))
                    (define y 1)
                    (+ (x) 2)))
        (define n (f)))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-var (s64 a) (get))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe24 'm)))
              '((define-var (s64 a) 3)))

;; A definition in an expression position is rejected.
(check-exn syntax-exn?
           (lambda ()
             (expand-src
              "(module m rt
                 (begin-for-syntax
                   (define n (if #t (define x 1) 2)))
                 (provide n))")))

;; Local macros are intentionally rejected.
(check-exn syntax-exn?
           (lambda ()
             (expand-src
              "(module m rt
                 (define-var (s64 a)
                   ((lambda ()
                      (define-syntax local (syntax-rules () ((_ ) 1)))
                      (local))))
                 (provide a))")))

;; Self-recursive macros.
(define pe25
  (expand-src
   "(module m rt
      (define-syntax my-or
        (syntax-rules ()
          ((_ ) #f)
          ((_ e) e)
          ((_ e rest ...) (if e e (my-or rest ...)))))
      (define-var (s64 a) (my-or 1 2 3))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe25 'm)))
              '((define-var (s64 a) (if 1 1 (if 2 2 3)))))

;; Mutually recursive macros, including a value binding with the same
;; spelling as a macro.  Non-operator macro names are not expanded.
(define pe26
  (expand-src
   "(module m rt
      (define-syntax a (syntax-rules () ((_ x) (b x))))
      (define-syntax b (syntax-rules () ((_ x) (+ x 1))))
      (define-var (s64 a) (a 1))
      (provide a))"))
(check-equal? (map stx->datum (module-syntax (program-module pe26 'm)))
              '((define-var (s64 a) (+ 1 1))))

(define pe27
  (expand-src
   "(module m rt
      (define-syntax m (syntax-rules () ((_ x) (+ x 1))))
      (define-var (s64 m) 5)
      (define-var (s64 z) (m m))
      (provide z))"))
(check-equal? (map stx->datum (module-syntax (program-module pe27 'm)))
              '((define-var (s64 m) 5)
                (define-var (s64 z) (+ m 1))))

;; Decision (a): macro positions are all non-barrier positions.  quote and
;; quote-syntax stop expansion; every other position is walked.  Language
;; forms with datum positions must quote them.
(define pe28
  (expand-src
   "(module m rt
      (define-syntax q (syntax-rules () ((_ ) 1)))
      (define-var (s64 a) (quote (q)))
      (define-var (s64 b) (list (q)))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe28 'm)))
              '((define-var (s64 a) (quote (q)))
                (define-var (s64 b) (list 1))))

;; syntax errors are real exceptions (exn:fail subtype), not bare structs
(check-true
 (with-handlers ([exn:fail? (lambda (e) (syntax-exn? e))])
   (raise-syntax-error 'who "msg" #f)
   #f))

;; The macro frontend does not track value bindings.  A module value named
;; `begin` is opaque language syntax; the language core decides shadowing.
(define pe29
  (expand-src
   "(module m rt
      (#%define-values (begin) 1)
      (begin 1 2))"))
(check-equal? (map stx->datum (module-syntax (program-module pe29 'm)))
              '((#%define-values (begin) 1) 1 2))

;; Unshadowed `begin` at module top still splices.
(define pe30
  (expand-src "(module m rt (begin 1 2))"))
(check-equal? (map stx->datum (module-syntax (program-module pe30 'm)))
              '(1 2))

;; A macro imported from another module carries its definition scopes, so its
;; `begin` resolves to the core form even when the user module shadows `begin`.
(define pe31
  (expand-src
   "(module lib rt
      (define-syntax d (syntax-rules () ((_ ) (begin 1 2))))
      (provide d))
    (module app rt
      (require lib)
      (#%define-values (begin) 0)
      (d))"))
(check-equal? (map stx->datum (module-syntax (program-module pe31 'app)))
              '((#%define-values (begin) 0) 1 2))

;; Definitions and identities are explicit module data, in source order.
(define pe32
  (expand-src
   "(module m rt
      (define-syntax a (syntax-rules () ((_ ) 1)))
      (#%define-values (x) 1)
      (begin-for-syntax (define n 1))
      (provide a x))"))
(define m32 (program-module pe32 'm))
(check-equal? (map (lambda (d)
                     (list (macro-def-kind d) (macro-def-phase d)
                           (macro-def-name d)))
                   (module-definitions m32))
              '((transformer runtime a) (phase-value syntax n)))
(check-equal? (map (lambda (be) (hname->datum (macro-binding-hname be)))
                   (module-bindings m32))
              '((module-ref m runtime a) (module-ref m syntax n)))
;; Transformer values are explicit program data, keyed by the same hname.
(check-true
 (procedure?
  (phase-store-ref (program-phase-store pe32)
                    (macro-binding-hname (car (module-bindings m32))))))

;; Imported macro bindings are explicit module data, and re-export keeps the
;; provider identity (import is an alias).
(define pe33
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide inc))
    (module app rt
      (require lib)
      (provide inc))"))
(define app33 (program-module pe33 'app))
(check-equal? (map (lambda (be) (hname->datum (macro-binding-hname be)))
                   (module-import-bindings app33))
              '((module-ref lib runtime inc)))
(check-equal? (hname->datum
               (macro-export-hname (module-export app33 'inc)))
              '(module-ref lib runtime inc))

;; `(provide (for-phase syntax ...))` exports syntax-phase values and
;; `(require (for-phase syntax ...))` installs them into the importer's
;; phase frame.  `for-syntax` is the same thing as sugar.
(define pe-phase-import
  (expand-src
   "(module lib rt
      (begin-for-syntax
        (define n 10)
        (define (add a b) (+ a b)))
      (provide (for-phase syntax n add)))
    (module app rt
      (require (for-phase syntax lib))
      (begin-for-syntax (define m (add n 1)))
      (define-syntax get (lambda (stx) (datum->syntax stx m)))
      (define-var (s64 x) (get))
      (provide x))"))
(define app-phase (program-module pe-phase-import 'app))
(check-equal? (map stx->datum (module-syntax app-phase))
              '((define-var (s64 x) 11)))
(check-equal?
 (map (lambda (b)
        (list (macro-binding-name b)
              (macro-binding-kind b)
              (macro-binding-phase b)
              (hname->datum (macro-binding-hname b))))
      (module-import-bindings app-phase))
 '((n phase-value syntax (module-ref lib syntax n))
   (add phase-value syntax (module-ref lib syntax add))))
(check-equal?
 (map macro-import-phase
      (macro-require-imports
       (car (macro-protocol-requires (macro-module-protocol app-phase)))))
 '(syntax syntax))
(check-equal?
 (map macro-export-phase
      (macro-provide-exports
       (car (macro-protocol-provides
             (macro-module-protocol (program-module pe-phase-import 'lib))))))
 '(syntax syntax))

;; Nested for-phase is explicit: the outer target is for plain siblings, the
;; inner target is for its own subtree.  It is not a phase shift.
(define pe-phase-nested
  (expand-src
   "(module lib1 rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide (for-phase runtime inc)))
    (module lib2 rt
      (begin-for-syntax (define n 10))
      (provide (for-phase syntax n)))
    (module app rt
      (require (for-phase runtime lib1 (for-phase syntax lib2)))
      (begin-for-syntax (define m n))
      (define-var (s64 x) (inc 1))
      (define-syntax get (lambda (stx) (datum->syntax stx m)))
      (define-var (s64 y) (get))
      (provide x y))"))
(define app-phase-nested (program-module pe-phase-nested 'app))
(check-equal? (map stx->datum (module-syntax app-phase-nested))
              '((define-var (s64 x) (+ 1 1))
                (define-var (s64 y) 10)))
(check-equal?
 (map (lambda (i) (list (macro-import-name i) (macro-import-phase i)))
      (macro-require-imports
       (car (macro-protocol-requires (macro-module-protocol app-phase-nested)))))
 '((inc runtime) (n syntax)))

;; for-phase can also name the runtime phase explicitly.
(define pe-phase-runtime
  (expand-src
   "(module lib rt
      (define-syntax inc (syntax-rules () ((_ x) (+ x 1))))
      (provide (for-phase runtime inc)))
    (module app rt
      (require (for-phase runtime lib))
      (define-var (s64 x) (inc 1))
      (provide x))"))
(check-equal? (map stx->datum
                   (module-syntax (program-module pe-phase-runtime 'app)))
              '((define-var (s64 x) (+ 1 1))))

;; Unknown phase names are rejected; for-phase is not free-form text.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module lib rt
                 (begin-for-syntax (define n 10))
                 (provide (for-phase synatx n)))
               (module app rt
                 (require (for-phase syntax lib))
                 (provide n))")))

;; Multiple specs inside one for-syntax form keep their own paths.
(define pe-phase-multi
  (expand-src
   "(module lib1 rt
      (begin-for-syntax (define a 1))
      (provide (for-syntax a)))
    (module lib2 rt
      (begin-for-syntax (define b 2))
      (provide (for-syntax b)))
    (module app rt
      (require (for-syntax lib1 lib2))
      (begin-for-syntax (define c (+ a b)))
      (define-syntax get (lambda (stx) (datum->syntax stx c)))
      (define-var (s64 x) (get))
      (provide x))"))
(check-equal? (map stx->datum
                   (module-syntax (program-module pe-phase-multi 'app)))
              '((define-var (s64 x) 3)))

;; A for-syntax import can be re-exported; identity stays with the provider.
(define pe-phase-reexport
  (expand-src
   "(module lib rt
      (begin-for-syntax (define n 10))
      (provide (for-syntax n)))
    (module mid rt
      (require (for-syntax lib))
      (provide (for-syntax n)))
    (module app rt
      (require (for-syntax mid))
      (define-syntax get (lambda (stx) (datum->syntax stx n)))
      (define-var (s64 x) (get))
      (provide x))"))
(check-equal? (map stx->datum
                   (module-syntax (program-module pe-phase-reexport 'app)))
              '((define-var (s64 x) 10)))
(check-equal?
 (hname->datum
  (macro-export-hname
   (module-export (program-module pe-phase-reexport 'mid) 'n)))
 '(module-ref lib syntax n))

;; A plain require does not leak phase values across the module boundary.
(check-exn exn:fail?
           (lambda ()
             (expand-src
              "(module lib rt
                 (begin-for-syntax (define n 10))
                 (provide (for-syntax n)))
               (module app rt
                 (require lib)
                 (begin-for-syntax (define m n))
                 (provide m))")))

;; ---------------------------------------------------------------------------
;; nil is the only empty list; the syntax spine ends in nil

(define (stx-tail s n)
  (if (zero? n) s (stx-tail (cdr (stx-e s)) (sub1 n))))

(define read-ab (car (read-syntax-string "(a b)" 'sample)))
(check-true (syntax-nil? (stx-tail read-ab 2)))
(check-equal? (stx->datum read-ab) '(a b))
(check-equal? (stx-srcloc read-ab) (srcloc '|sample| 0 5))

(check-false (identifier? (make-syntax-nil empty-scope-set #f)))
(check-true (syntax-nil? (datum->syntax #f '())))
(check-equal? (stx->datum (datum->syntax #f '())) 'nil)

;; () reads as nil; quote syntax is rejected by the rt reader
(check-equal? (stx->datum (car (read-syntax-string "()"))) 'nil)
(check-exn #rx"quote/quasiquote"
           (lambda () (read-syntax-string "'()")))

;; a pattern of () matches the empty list
(define pe34
  (expand-src
   "(module m rt
      (define-syntax m (syntax-rules () ((_ ()) 1) ((_ x) 2)))
      (define-var (s64 a) (m ()))
      (define-var (s64 b) (m (1)))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe34 'm)))
              '((define-var (s64 a) 1) (define-var (s64 b) 2)))

;; phase data uses nil for the empty list
(define pe35
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define e (syntax->datum (quote-syntax ())))
        (define n (null? e))
        (define c (car e)))
      (define-syntax getn (lambda (stx) (datum->syntax stx n)))
      (define-syntax getc (lambda (stx) (datum->syntax stx c)))
      (define-var (s64 a) (getn))
      (define-var (s64 b) (getc))
      (provide a b))"))
(check-equal? (map stx->datum (module-syntax (program-module pe35 'm)))
              '((define-var (s64 a) #t) (define-var (s64 b) nil)))

;; ---------------------------------------------------------------------------
;; An independent rt reader normalizes surface datum to core s-exp and injects
;; `(require #%rt-default-syntax)` into ordinary modules.  The default syntax
;; module itself is a real full module read from `lang-lib/`.

(define rt-reader-forms
  (read-program-string
   "(module m rt
      (define-var (s64 a) #\\A)
      (define-var (s64 b) \"abc\")
      (define-var (s64 c) #(1 2))
      (define-var (s64 e) #x10)
      (define-var (s64 f) #\\wow)
      (provide a b c e f))"))

(define (rt-module-datum datums path)
  (findf (lambda (d)
           (and (pair? d) (eq? (car d) 'module) (equal? (cadr d) path)))
         datums))

(define rt-reader-datums (map stx->datum rt-reader-forms))
(check-equal? (length rt-reader-datums) 2)
(check-equal? (cadr (car rt-reader-datums)) '#%rt-default-syntax)
(check-equal? (rt-module-datum rt-reader-datums 'm)
              '(module m rt
                 (require #%rt-default-syntax)
                 (define-var (s64 a) (#%utf8 A))
                 (define-var (s64 b) (#%string 97 98 99))
                 (define-var (s64 c) (#%vector 1 2))
                 (define-var (s64 e) 16)
                 (define-var (s64 f) (#%utf8 wow))
                 (provide a b c e f)))

;; Quote/quasiquote are not rt forms and have no `#%...` normalization head.
(check-exn #rx"quote/quasiquote"
           (lambda () (read-program-string "'()")))
(check-exn #rx"quote/quasiquote"
           (lambda () (read-program-string "'x")))

(define rt-host-modules (hash 'rt-syntax rt-syntax-host-module))

;; `#%...` forms are explicit compiler-evaluation forms, not macros.  The
;; expander leaves them opaque for the core evaluator.
(define rt-literal-pe
  (expand-program rt-reader-forms #:host-modules rt-host-modules))
(check-equal? (map stx->datum (module-syntax (program-module rt-literal-pe 'm)))
              '((define-var (s64 a) (#%utf8 A))
                (define-var (s64 b) (#%string 97 98 99))
                (define-var (s64 c) (#%vector 1 2))
                (define-var (s64 e) 16)
                (define-var (s64 f) (#%utf8 wow))))

(define rt-forms
  (read-program-string
   "(module m rt
      (define-var (s64 a) (cond [#t 1] [else 2]))
      (define-var (s64 b) (cond [(= 1 1)] [else #f]))
      (define-var (s64 c) (cond [#f => f] [else 0]))
      (provide a b c))"))

(define rt-pe (expand-program rt-forms #:host-modules rt-host-modules))
(check-equal? (map stx->datum (module-syntax (program-module rt-pe 'm)))
              '((define-var (s64 a) (if #t 1 2))
                (define-var (s64 b)
                  (let (((bool cond-tmp) (= 1 1)))
                    (if cond-tmp cond-tmp #f)))
                (define-var (s64 c)
                  (let (((bool cond-tmp) #f))
                    (if cond-tmp (lambda-ptr-call f cond-tmp) 0)))))


;; Datum syntax-object operations are available to phase-language macros.
(define pe-syntax-ops
  (expand-src
   "(module m rt
      (begin-for-syntax
        (define s (quote-syntax (a b)))
        (define pair-ok (syntax-pair? s))
        (define car-sym (syntax-e (syntax-car s)))
        (define tail (syntax-cdr s))
        (define tail-list? (syntax-list? tail))
        (define tail-null? (syntax-null? (syntax-cdr tail)))
        (define made (make-form-syntax
                      (make-introduced-id (syntax-e (quote-syntax list))
                                          (syntax-srcloc s))
                      (syntax-srcloc s)
                      empty-scope-set
                      (list (syntax-car tail)))))
      (define-syntax get-pair (lambda (stx) (datum->syntax stx pair-ok)))
      (define-syntax get-car (lambda (stx) (datum->syntax stx car-sym)))
      (define-syntax get-tail (lambda (stx) (datum->syntax stx tail-list?)))
      (define-syntax get-null (lambda (stx) (datum->syntax stx tail-null?)))
      (define-syntax get-made (lambda (stx) (datum->syntax stx made)))
      (define-var (s64 a) (get-pair))
      (define-var (s64 b) (get-car))
      (define-var (s64 c) (get-tail))
      (define-var (s64 d) (get-null))
      (define-var (s64 e) (get-made))
      (provide a b c d e))"))
(check-equal? (map stx->datum (module-syntax (program-module pe-syntax-ops 'm)))
              '((define-var (s64 a) #t)
                (define-var (s64 b) a)
                (define-var (s64 c) #t)
                (define-var (s64 d) #t)
                (define-var (s64 e) (list b))))

;; The default rt cond is a phase-language syntax transformer; it validates
;; clause shapes similarly to Racket's cond.
(define rt-cond-forms
  (read-program-string
   "(module m rt
      (define-var (s64 a) (cond))
      (define-var (s64 b) (cond [#t 1 2] [else 3 4]))
      (define-var (s64 c) (cond [(= 1 1)] [(= 2 2)] [else #f]))
      (define-var (s64 d) (cond [#f => f] [else 0]))
      (provide a b c d))"))
(check-equal?
 (map stx->datum
      (module-syntax
       (program-module
        (expand-program rt-cond-forms #:host-modules rt-host-modules) 'm)))
 '((define-var (s64 a) (begin))
   (define-var (s64 b) (if #t (begin 1 2) (begin 3 4)))
   (define-var (s64 c)
     (let (((bool cond-tmp) (= 1 1)))
       (if cond-tmp cond-tmp
           (let (((bool cond-tmp) (= 2 2)))
             (if cond-tmp cond-tmp #f)))))
   (define-var (s64 d)
     (let (((bool cond-tmp) #f))
       (if cond-tmp (lambda-ptr-call f cond-tmp) 0)))))

(define (rt-cond-errors src)
  (lambda ()
    (expand-program
     (read-program-string src)
     #:host-modules rt-host-modules)))
(check-exn syntax-exn? (rt-cond-errors
  "(module m rt (define-var (s64 a) (cond [else 1] [else 2])) (provide a))"))
(check-exn syntax-exn? (rt-cond-errors
  "(module m rt (define-var (s64 a) (cond [else])) (provide a))"))
(check-exn syntax-exn? (rt-cond-errors
  "(module m rt (define-var (s64 a) (cond [#t =>])) (provide a))"))
(check-exn syntax-exn? (rt-cond-errors
  "(module m rt (define-var (s64 a) (cond [#t => f 1])) (provide a))"))
(check-exn syntax-exn? (rt-cond-errors
  "(module m rt (define-var (s64 a) (cond [else => f])) (provide a))"))

;; Repeated expansion in one process is deterministic; scope ids, hnames and
;; the printable phase-store view depend only on this expansion session.
(define det-forms
  (read-program-string
   "(module m rt
      (define-syntax idm (syntax-rules () [(_ x) x]))
      (define-var (s64 a) (idm 1))
      (provide a))"))
(define det-a (macro-program->datum (expand-program det-forms)))
(define det-b (macro-program->datum (expand-program det-forms)))
(check-equal? det-b det-a)

(printf "tests/macro/expansion: ok\n")
