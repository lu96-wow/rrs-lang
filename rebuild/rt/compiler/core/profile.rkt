#lang racket/base

;; Backend extension/profile framework.
;;
;; The backend engine is deliberately language-neutral.  A world supplies a
;; `backend-profile` value describing:
;;   - operand roles (vreg/slot liveness meaning);
;;   - instruction specs (arity, roles, barrier, purity, verify/emit hooks);
;;   - frame/ABI policy;
;;   - pipeline stages and frame/emit hooks;
;;   - metadata emission and runtime helper labels.
;;
;; Profiles are immutable values passed explicitly through the engine.  There
;; is no global registration table, so two profiles can be used in the same
;; process without affecting each other.

(provide
 (struct-out role-spec)
 (struct-out op-spec)
 (struct-out abi-profile)
 (struct-out pipeline-profile)
 (struct-out metadata-profile)
 (struct-out artifact-profile)
 (struct-out backend-profile)

 standard-roles
 role-spec-ref
 make-op-spec
 op-spec-schema->positions
 op-arity-ok?
 op-instr-role
 profile-ops
 profile-op
 profile-known-op?
 profile-role
 validate-backend-profile
 profile-summary)

(require racket/list
         "../common/sexp.rkt")

;; ---------------------------------------------------------------------------
;; roles

(struct role-spec
  (name
   operand-kind       ; dst | dst-mem | value | mem-value | addr | target | state | meta
   allow-vreg?
   allow-slot?
   vreg-read?
   vreg-write?
   slot-read?
   slot-write?)
  #:transparent)

(define (role name kind #:vreg [av #f] #:slot [as #f]
              #:vread [vr #f] #:vwrite [vw #f]
              #:sread [sr #f] #:swrite [sw #f])
  (role-spec name kind av as vr vw sr sw))

;; The common role vocabulary covers both the rt core and future profiles.
(define standard-roles
  (list
   (role 'dst      'dst      #:vreg #t #:slot #f #:vwrite #t #:swrite #t)
   (role 'dst-mem  'dst-mem  #:vreg #t #:slot #t #:vwrite #t #:swrite #t)
   (role 'value    'value    #:vreg #t #:slot #f #:vread #t #:sread #t)
   (role 'mem-value 'mem-value #:vreg #t #:slot #t #:vread #t #:sread #t)
   (role 'addr     'addr     #:vreg #t #:slot #t #:vread #t #:sread #f)
   (role 'target   'target   #:vreg #t #:slot #f #:vread #t #:sread #t)
   (role 'state    'state    #:vreg #f #:slot #t #:sread #t #:swrite #t)
   (role 'const    'const    #:vreg #f #:slot #f)
   (role 'imm      'imm      #:vreg #f #:slot #f)
   (role 'code     'code     #:vreg #f #:slot #f)
   (role 'global   'global   #:vreg #f #:slot #f)
   (role 'label    'label    #:vreg #f #:slot #f)
   (role 'type     'type     #:vreg #f #:slot #f)
   (role 'sig      'sig      #:vreg #f #:slot #f)
   (role 'op       'op       #:vreg #f #:slot #f)
   (role 'cc       'cc       #:vreg #f #:slot #f)
   (role 'flags    'flags    #:vreg #f #:slot #f)))

(define (role-spec-ref roles name)
  (or (findf (lambda (r) (eq? (role-spec-name r) name)) roles)
      (raise-arguments-error 'backend-profile
                             "role is not defined by profile"
                             "role" name)))

;; ---------------------------------------------------------------------------
;; instruction specs

;; `schema` is an association list ((pos role) ...) for fixed-arity ops.
;; `roles` is an optional procedure (pos nargs -> role) for variadic ops.
;; `arity` is an exact integer or `(at-least n)` or a procedure (nargs -> bool).
;; `barrier` is #f or one of call | safepoint | tailcall | asm.
(struct op-spec
  (name schema roles arity pure? barrier point verify emit slot-effects)
  #:transparent)

(define (make-op-spec name
                      #:schema [schema #f]
                      #:roles [roles #f]
                      #:arity [arity #f]
                      #:pure? [pure? #f]
                      #:barrier [barrier #f]
                      #:point [point #f]
                      #:verify [verify #f]
                      #:emit [emit #f]
                      #:slot-effects [slot-effects #f])
  (define effective-arity
    (or arity
        (cond
          [(and (list? schema) (pair? schema))
           (add1 (apply max (map car schema)))]
          [else #f])))
  (op-spec name schema roles effective-arity pure? barrier point
           verify emit slot-effects))

(define (op-spec-schema->positions op pos)
  (and (op-spec-schema op)
       (let ([p (assv pos (op-spec-schema op))])
         (and p (cadr p)))))

(define (op-arity-ok? op nargs)
  (define a (op-spec-arity op))
  (cond
    [(integer? a) (= nargs a)]
    [(and (pair? a) (eq? (car a) 'at-least))
     (>= nargs (cadr a))]
    [(procedure? a) (and (a nargs) #t)]
    [else #t]))

(define (op-instr-role op pos nargs)
  (cond
    [(op-spec-roles op) ((op-spec-roles op) pos nargs)]
    [else (op-spec-schema->positions op pos)]))

;; ---------------------------------------------------------------------------
;; ABI / pipeline / metadata / artifact

(struct abi-profile
  (name
   frame-header-size
   frame-layout-builder  ; (fun -> frame-layout)
   frame-layout-valid?   ; (layout -> any/c)
   helpers               ; (profile -> listof asm-item)
   scratch-regs          ; listof symbol
   reserved-regs)        ; listof symbol
  #:transparent)

;; `extra-fun-stages` / `extra-module-stages` are lists of flow-stage values.
;; `frame-stage` is (profile final-module -> frame-map).
;; `emit-requires` are extra flow data keys the emit stage consumes.
;; `emit-stage` is (profile inputs options -> asm), where inputs is the flow slice.
(struct pipeline-profile
  (extra-fun-stages extra-module-stages emit-requires frame-stage emit-stage)
  #:transparent)

;; `module-metadata-emitter` is
;;   (profile final-module frame-map options -> listof data-item).
(struct metadata-profile
  (module-metadata-emitter)
  #:transparent)

;; `build-artifact` is (profile final-module frame-map asm options -> world-artifact).
(struct artifact-profile
  (build-artifact)
  #:transparent)

(struct backend-profile
  (name abi-version roles ops abi pipeline metadata artifact)
  #:transparent)

(define (profile-ops p) (backend-profile-ops p))

(define (profile-known-op? p op)
  (and (symbol? op) (not (eq? op 'asm)) (and (profile-op p op) #t)))

(define (profile-op p op)
  (findf (lambda (spec) (eq? (op-spec-name spec) op))
         (backend-profile-ops p)))

(define (profile-role p name)
  (role-spec-ref (backend-profile-roles p) name))

;; ---------------------------------------------------------------------------
;; validation

(define (validate-backend-profile p)
  (unless (backend-profile? p)
    (raise-arguments-error 'validate-backend-profile "not a backend-profile" p))
  (define ds '())
  (define (bad! msg . xs)
    (set! ds (cons (apply format msg xs) ds)))
  (unless (symbol? (backend-profile-name p))
    (bad! "profile name must be a symbol"))
  ;; roles unique
  (define rolenames (map role-spec-name (backend-profile-roles p)))
  (unless (= (length rolenames) (length (remove-duplicates rolenames)))
    (bad! "duplicate role names"))
  (for ([r (in-list (backend-profile-roles p))])
    (unless (role-spec? r) (bad! "malformed role spec")))
  ;; ops unique and complete
  (define ops (backend-profile-ops p))
  (define names (map op-spec-name ops))
  (unless (= (length names) (length (remove-duplicates names)))
    (bad! "duplicate op names"))
  (for ([op (in-list ops)])
    (unless (op-spec? op) (bad! "malformed op spec"))
    (when (op-spec? op)
      (define name (op-spec-name op))
      (unless (symbol? name) (bad! "op name must be a symbol"))
      (unless (or (op-spec-schema op) (op-spec-roles op))
        (bad! "op ~a has neither schema nor roles" name))
      (when (op-spec-schema op)
        (for ([entry (in-list (op-spec-schema op))])
          (unless (and (pair? entry) (= 2 (length entry))
                       (exact-nonnegative-integer? (car entry))
                       (memq (cadr entry) rolenames))
            (bad! "op ~a has bad schema entry ~s" name entry))))
      (when (op-spec-roles op)
        (unless (procedure? (op-spec-roles op))
          (bad! "op ~a roles must be a procedure" name)))
      (when (op-spec-barrier op)
        (unless (memq (op-spec-barrier op)
                      '(call safepoint tailcall asm))
          (bad! "op ~a has bad barrier ~s" name (op-spec-barrier op))))
      (when (op-spec-verify op)
        (unless (procedure? (op-spec-verify op))
          (bad! "op ~a verify must be a procedure" name)))
      (when (op-spec-emit op)
        (unless (procedure? (op-spec-emit op))
          (bad! "op ~a emit must be a procedure" name)))
      (when (op-spec-slot-effects op)
        (unless (procedure? (op-spec-slot-effects op))
          (bad! "op ~a slot-effects must be a procedure" name)))))
  ;; ABI
  (define abi (backend-profile-abi p))
  (unless (abi-profile? abi) (bad! "missing abi-profile"))
  (when (abi-profile? abi)
    (unless (exact-positive-integer? (abi-profile-frame-header-size abi))
      (bad! "abi frame-header-size must be a positive integer"))
    (unless (procedure? (abi-profile-frame-layout-builder abi))
      (bad! "abi frame-layout-builder must be a procedure"))
    (unless (procedure? (abi-profile-helpers abi))
      (bad! "abi helpers must be a procedure")))
  ;; pipeline/metadata
  (define pipe (backend-profile-pipeline p))
  (unless (and (pipeline-profile? pipe)
               (list? (pipeline-profile-extra-fun-stages pipe))
               (list? (pipeline-profile-extra-module-stages pipe))
               (list? (pipeline-profile-emit-requires pipe))
               (procedure? (pipeline-profile-frame-stage pipe))
               (procedure? (pipeline-profile-emit-stage pipe)))
    (bad! "malformed pipeline-profile"))
  (define meta (backend-profile-metadata p))
  (unless (and (metadata-profile? meta)
               (procedure? (metadata-profile-module-metadata-emitter meta)))
    (bad! "malformed metadata-profile"))
  (reverse ds))

(define (profile-summary p)
  (validate-backend-profile p)
  (list 'backend-profile-summary
        (list 'name (backend-profile-name p))
        (list 'abi-version (backend-profile-abi-version p))
        (list 'ops (map op-spec-name (backend-profile-ops p)))
        (list 'barriers
              (for/list ([op (in-list (backend-profile-ops p))]
                         #:when (op-spec-barrier op))
                (list (op-spec-name op) (op-spec-barrier op))))
        (list 'points
              (for/list ([op (in-list (backend-profile-ops p))]
                         #:when (op-spec-point op))
                (list (op-spec-name op) (op-spec-point op))))
        (list 'frame-header (abi-profile-frame-header-size
                             (backend-profile-abi p)))))
