#lang racket/base

;; rt frontend tests: reader/expand -> declare -> parse -> check -> storage
;; -> lower (core IR).  Backend integration is intentionally not wired yet.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/common/api.rkt"
         "../../compiler/macro/api.rkt"
         "../../frontend/api.rkt"
         "../../compiler/backend/api.rkt")

(define host (hash 'rt-syntax rt-syntax-host-module))

(define (expand-source src [path 'm] #:scope-world [world (make-scope-world)])
  (define forms (read-program-string src))
  (define pe (expand-program forms #:host-modules host
                             #:scope-world world))
  (program-module pe path))

(define (analyze-src src [path 'm])
  (define world (make-scope-world))
  (analyze-rt-module (expand-source src path #:scope-world world)
                     #:scope-world world))

(define (diag-msgs diags)
  (map diagnostic-msg diags))

(define (find-field d key)
  (cadr (assq key (cdr d))))

(define (typed-all-types-filled? e)
  (define ok #t)
  (define (walk x)
    (cond
      [(ast? x)
       (unless (ast-type x) (set! ok #f))
       (case (ast-tag x)
         [(define-var) (when (ast-ref x 2) (walk (ast-ref x 2)))]
         [(set) (walk (ast-ref x 0)) (walk (ast-ref x 1))]
         [(if) (walk (ast-ref x 0)) (walk (ast-ref x 1)) (walk (ast-ref x 2))]
         [(when while) (walk (ast-ref x 0)) (walk (ast-ref x 1))]
         [(return) (when (ast-ref x 0) (walk (ast-ref x 0)))]
         [(block) (for-each walk (ast-ref x 0))]
         [(let) (for-each (lambda (b)
                           (unless (binding-type b) (set! ok #f))
                           (walk (binding-init b))) (ast-ref x 0))
          (walk (ast-ref x 1))]
         [(call) (for-each walk (ast-ref x 1))]
         [(prim) (for-each (lambda (r) (when (ast? r) (walk r))) (ast-ref x 1))]
         [(addr-of read) (walk (ast-ref x 0))]
         [(make) (for-each (lambda (p) (walk (cdr p))) (ast-ref x 1))]
         [(array-of vector-literal) (for-each walk (ast-ref x 1))]
         [else (void)])]
      [(place? x)
       (unless (place-type x) (set! ok #f))
       (case (place-tag x)
         [(field) (walk (place-ref x 0))]
         [(index) (walk (place-ref x 0)) (walk (place-ref x 1))]
         [(deref) (walk (place-ref x 0))]
         [else (void)])]
      [else (void)]))
  (walk e)
  ok)

;; ---------------------------------------------------------------------------
;; base pipeline

(define base-src
  "
(module m rt
  (define (s64 g) 7)
  (define (add (s64 x) (s64 y)) s64
    (return (+ x y)))
  (define (main) s64
    (let (((s64 a) 1)
          ((s64 b) (+ a 2)))
      (set! g (add a b))
      (if (< a b) (return g) (return 0))))
  (provide g add main))")

(define-values (a1 d1) (analyze-src base-src))
(check-equal? (diag-msgs d1) '())
(check-true (rt-declarations? (find-field a1 'declarations)))
(check-true (rt-module? (find-field a1 'raw-module)))
(check-true (rt-module? (find-field a1 'typed-module)))
(check-true (storage-plan-module? (find-field a1 'storage-plan)))
(define core1 (find-field a1 'core-module))
(check-equal? (verify-core core1) '())
(check-equal? (map fun-decl-label
                   (rt-declarations-funs (find-field a1 'declarations)))
              '((m add) (m main)))
;; exports preserve module order
(check-equal? (map export-decl-name
                   (rt-declarations-exports (find-field a1 'declarations)))
              '(g add main))

;; typed module: every AST node and place has a concrete type
(for ([tf (in-list (rt-module-funs (find-field a1 'typed-module)))])
  (check-true (typed-all-types-filled? (typed-fun-body tf))))
(check-equal? (map typed-formal-name
                   (typed-fun-formals
                    (car (rt-module-funs (find-field a1 'typed-module)))))
              '(x y))

;; ---------------------------------------------------------------------------
;; sequential let

(define-values (a-forward d-forward)
  (analyze-src
   "(module m rt
      (define (main) s64
        (let (((s64 a) b) ((s64 b) 1)) (return a)))
      (provide main))"))
(check-false a-forward)
(check-true (ormap (lambda (s) (regexp-match? #rx"unbound variable: b" s))
                   (diag-msgs d-forward)))

(define-values (a-back d-back)
  (analyze-src
   "(module m rt
      (define (main) s64
        (let (((s64 a) 1) ((s64 b) a)) (return b)))
      (provide main))"))
(check-equal? (diag-msgs d-back) '())
(check-equal? (verify-core (find-field a-back 'core-module)) '())

;; sequential let allows shadowing with distinct keys
(define-values (a-shadow d-shadow)
  (analyze-src
   "(module m rt
      (define (main) s64
        (let (((s64 x) 1) ((s64 x) (+ x 1))) (return x)))
      (provide main))"))
(check-equal? (diag-msgs d-shadow) '())
(define shadow-plan (find-field a-shadow 'storage-plan))
(check-equal? (length (storage-plan-vregs
                       (cadr (car (storage-plan-module-entries shadow-plan)))))
              2)

;; ---------------------------------------------------------------------------
;; block-level define-var: hoisted scope, declaration-position initializer

(define-values (a-block d-block)
  (analyze-src
   "(module m rt
      (define (main) void
        (begin
          (set! x 65)
          (define (s64 x) 66)
          (return)))
      (provide main))"))
(check-equal? (diag-msgs d-block) '())
(check-equal? (verify-core (find-field a-block 'core-module)) '())

;; ---------------------------------------------------------------------------
;; literals: utf char, string, bytes

(define lit-src
  "
(module m rt
  (define (use (char c) (string s) (bytes b)) void
    (return))
  (define (main) void
    (let (((char c) #\\A)
          ((char sp) #\\space)
          ((char hx) #\\x42)
          ((string s) \"hé\")
          ((bytes b) #u8(1 2 3)))
      (use c s b)
      (return)))
  (provide main))")

(define-values (a-lit d-lit) (analyze-src lit-src))
(check-equal? (diag-msgs d-lit) '())
(check-equal? (verify-core (find-field a-lit 'core-module)) '())

(define lit-typed (find-field a-lit 'typed-module))
(define main-tf (cadr (rt-module-funs lit-typed)))
(define let-node (car (ast-ref (typed-fun-body main-tf) 0)))
(define lit-bindings (ast-ref let-node 0))
(check-equal? (map (lambda (b) (binding-type b)) lit-bindings)
              (list 'char 'char 'char 'string 'bytes))
(check-equal? (binding-init (car lit-bindings))
              (ast-literal (ast-src (binding-init (car lit-bindings)))
                           'char '(char 65)))
(check-equal? (binding-init (caddr lit-bindings))
              (ast-literal (ast-src (binding-init (caddr lit-bindings)))
                           'char '(char #x42)))
(define string-lit (binding-init (list-ref lit-bindings 3)))
(check-equal? (ast-ref string-lit 0) '(string 104 195 169)) ; UTF-8 "hé"

;; lowered core: char projects to b32, string/bytes project to (ptr b8)
(define core-lit (find-field a-lit 'core-module))
(define globals (core-module-globals core-lit))
(check-equal? (length globals) 2) ; one deterministic const global per literal
(check-true (ormap (lambda (g)
                     (and (eq? (car (core-global-init g)) 'bytes)
                          (equal? (cadr (core-global-init g)) '(104 195 169))))
                   globals))
(check-true (ormap (lambda (g)
                     (and (eq? (car (core-global-init g)) 'bytes)
                          (equal? (cadr (core-global-init g)) '(1 2 3))))
                   globals))
(define use-fun (car (core-module-funs core-lit)))
(check-equal? (map (lambda (p)
                     (core-slot-type
                      (core-fun-slot-by-id use-fun (core-param-slot p))))
                   (core-fun-params use-fun))
              (list '(bnum 32 #f) '(ptr (bnum 8 #f)) '(ptr (bnum 8 #f))))

;; quote syntax is not an rt form and is rejected by the reader; there is no
;; `#%quote` compiler-evaluation form.
(check-exn #rx"quote/quasiquote"
           (lambda () (read-program-string "'()")))
(check-exn #rx"quote/quasiquote"
           (lambda () (read-program-string "'a")))

;; vector literal is typed/storage-planned, lowering not wired yet
(define vec-forms (read-program-string
                   "(module m rt
                      (define (main) void
                        (let (((s64 x) 1)) #(x 2) (return)))
                      (provide main))"))
(define vec-sw (make-scope-world))
(define vec-pe (expand-program vec-forms #:host-modules host
                               #:scope-world vec-sw))
(define vec-mm (program-module vec-pe 'm))
(define-values (vec-decls vec-d1)
  (declare-rt-module vec-mm #:scope-world vec-sw))
(check-equal? (diag-msgs vec-d1) '())
(define-values (vec-raw vec-d2)
  (parse-rt-module vec-mm vec-decls #:scope-world vec-sw))
(check-equal? (diag-msgs vec-d2) '())
(define-values (vec-typed vec-d3) (check-rt-module vec-raw vec-decls))
(check-equal? (diag-msgs vec-d3) '())
(define-values (vec-plan vec-d4) (plan-rt-module vec-typed))
(check-equal? (diag-msgs vec-d4) '())
(check-true (storage-plan-module? vec-plan))

;; ---------------------------------------------------------------------------
;; structs and scalar places

(define struct-src
  "
(module m rt
  (struct Point ((x s64) (y s64)))
  (define (setp (Point p)) void
    (set! (field-ref p x) 1)
    (set! (field-ref p y) 2)
    (return))
  (provide setp))")

(define-values (a-struct d-struct) (analyze-src struct-src))
(check-equal? (diag-msgs d-struct) '())
(check-equal? (verify-core (find-field a-struct 'core-module)) '())

;; ---------------------------------------------------------------------------
;; inline asm through the frontend

(define asm-src
  "
(module m rt
  (define (main) void
    (let (((s64 x) 0))
      (asm (bind ((out x t)))
           (effects)
           (li t 65))
      (return)))
  (provide main))")

(define-values (a-asm d-asm) (analyze-src asm-src))
(check-equal? (diag-msgs d-asm) '())
(check-equal? (verify-core (find-field a-asm 'core-module)) '())

;; ---------------------------------------------------------------------------
;; cond prelude macro expands before rt parse

(define-values (a-cond d-cond)
  (analyze-src
   "(module m rt
      (define (main) s64
        (let (((bool b) #t))
          (return (cond [b 1] [else 2]))))
      (provide main))"))
(check-equal? (diag-msgs d-cond) '())
(check-equal? (verify-core (find-field a-cond 'core-module)) '())


;; ---------------------------------------------------------------------------
;; entry module -> language core picks the first function declaration

(define entry-src
  "
(module m rt
  (define (first) void
    (return))
  (define (second (s64 x)) s64
    (return x))
  (provide first second))")
(define entry-sw (make-scope-world))
(define entry-mm (expand-source entry-src 'm #:scope-world entry-sw))
(define-values (entry-analysis entry-diags)
  (analyze-rt-module entry-mm #:entry-module (entry-module 'm)
                     #:scope-world entry-sw))
(check-equal? (diag-msgs entry-diags) '())
(define entry-fn (find-field entry-analysis 'entry-function))
(check-true (entry-function? entry-fn))
(check-equal? (entry-function-key entry-fn)
              (fun-decl-key
               (car (rt-declarations-funs
                     (find-field entry-analysis 'declarations)))))
(check-equal? (entry-function-label entry-fn) '(m first))
(define entry-core (find-field entry-analysis 'core-module))
(check-true
 (ormap (lambda (f) (eq? (core-fun-label f) '#%image-init))
        (core-module-funs entry-core)))

(define nonentry-sw (make-scope-world))
(define-values (nonentry-analysis nonentry-diags)
  (analyze-rt-module (expand-source entry-src 'm #:scope-world nonentry-sw)
                     #:entry-module (entry-module 'other)
                     #:scope-world nonentry-sw))
(check-equal? (diag-msgs nonentry-diags) '())
(check-false (find-field nonentry-analysis 'entry-function))
(check-false
 (ormap (lambda (f) (eq? (core-fun-label f) '#%image-init))
        (core-module-funs (find-field nonentry-analysis 'core-module))))

;; ---------------------------------------------------------------------------
;; layout-struct rejects overlapping fields

(define-values (a-overlap d-overlap)
  (analyze-src
   "(module m rt
      (layout-struct Bad (size 8) (align 4)
        ((a s64 0) (b s64 0)))
      (define (main) void (return))
      (provide main))"))
(check-false a-overlap)
(check-true (ormap (lambda (s) (regexp-match? #rx"overlap" s))
                   (diag-msgs d-overlap)))

;; ---------------------------------------------------------------------------
;; user source may not use internal define-var / define-fun forms

(for ([src (list
            "(module m rt
               (define-var (s64 x) 1)
               (define (main) s64 (return x))
               (provide main))"
            "(module m rt
               (define-fun (f ((s64 x))) s64 (return x))
               (define (main) s64 (return 1))
               (provide main))"
            "(module m rt
               (define (main) void
                 (define-var (s64 x) 1)
                 (return))
               (provide main))")])
  (define-values (a d) (analyze-src src))
  (check-false a)
  (check-true (ormap (lambda (s) (regexp-match? #rx"internal form" s))
                     (diag-msgs d))))

;; ---------------------------------------------------------------------------
;; non-static global initializers go through #%image-init (and keep their
;; literal const globals)

(define ginit-sw (make-scope-world))
(define-values (a-ginit d-ginit)
  (analyze-rt-module
   (expand-source
    "(module m rt
       (define (s64 g) (+ 1 2))
       (define (string s) (if #t \"a\" \"b\"))
       (define (main) s64 (return g))
       (provide main))"
    'm #:scope-world ginit-sw)
   #:entry-module (entry-module 'm)
   #:scope-world ginit-sw))
(check-equal? (diag-msgs d-ginit) '())
(define ginit-core (find-field a-ginit 'core-module))
(check-equal? (verify-core ginit-core) '())
(define ginit-globals (core-module-globals ginit-core))
(define ginit-g (findf (lambda (g) (equal? (core-global-label g) '(m g)))
                       ginit-globals))
(check-not-false ginit-g)
(check-false (core-global-init ginit-g))
(define ginit-init
  (findf (lambda (f) (eq? (core-fun-label f) '#%image-init))
         (core-module-funs ginit-core)))
(check-not-false ginit-init)
(check-true
 (ormap (lambda (i) (eq? (core-instr-op i) 'store))
        (core-fun-instrs ginit-init)))
(check-true
 (and (member (list 'const '#%image-init 0)
              (map core-global-label ginit-globals))
      #t))
(check-true
 (and (member (list 'const '#%image-init 1)
              (map core-global-label ginit-globals))
      #t))


;; ---------------------------------------------------------------------------
;; cond constant tests fold to unconditional jumps; runtime tests keep branches

(define (core-has-branch? c)
  (for/or ([b (in-list (core-fun-blocks c))])
    (or (and (memq (core-instr-op (core-block-term b)) '(brz brnz)) #t)
        (for/or ([i (in-list (core-block-instrs b))])
          (and (memq (core-instr-op i) '(brz brnz)) #t))
        #f)))

(define-values (a-cond-const d-cond-const)
  (analyze-src
   "(module m rt
      (struct S ((x s64)))
      (define (f (s64 x)) s64
        (return (cond [(= (sizeof S) 4) 1]
                      [(= (sizeof S) 8) 2]
                      [else x])))
      (provide f))"))
(check-equal? (diag-msgs d-cond-const) '())
(define core-cond-const (find-field a-cond-const 'core-module))
(check-equal? (verify-core core-cond-const) '())
(check-false (core-has-branch? (car (core-module-funs core-cond-const))))
(check-true
 (for/or ([b (in-list (core-fun-blocks (car (core-module-funs core-cond-const))))])
   (and (eq? (core-instr-op (core-block-term b)) 'jump) #t)))

(define-values (a-cond-testonly d-cond-testonly)
  (analyze-src
   "(module m rt
      (define (f) bool
        (return (cond [#t] [else #f])))
      (provide f))"))
(check-equal? (diag-msgs d-cond-testonly) '())
(define core-cond-testonly (find-field a-cond-testonly 'core-module))
(check-equal? (verify-core core-cond-testonly) '())
(check-false (core-has-branch? (car (core-module-funs core-cond-testonly))))

(define-values (a-cond-runtime d-cond-runtime)
  (analyze-src
   "(module m rt
      (define (f (s64 x)) s64
        (return (cond [(< x 0) 0] [else x])))
      (provide f))"))
(check-equal? (diag-msgs d-cond-runtime) '())
(check-true (core-has-branch? (car (core-module-funs
                                     (find-field a-cond-runtime 'core-module)))))


(define-values (a-when-unless d-when-unless)
  (analyze-src
   "(module m rt
      (define (f (bool b) (s64 x)) s64
        (when b (set! x 1))
        (unless b (set! x 2))
        (return x))
      (provide f))"))
(check-equal? (diag-msgs d-when-unless) '())
(check-equal? (verify-core (find-field a-when-unless 'core-module)) '())

(printf "tests/rt/frontend: ok\n")
