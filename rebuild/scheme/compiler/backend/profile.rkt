#lang racket/base

;; Scheme world backend profile.
;;
;; Owns scheme op schemas, 16-byte-header frame ABI, pipeline hooks, metadata
;; and artifact hooks.  Shared backend engine remains language-neutral.
;; Scheme-specific emit handlers live in `emit/`; the shared engine remains
;; profile-driven and contains no scheme/rt language differences.

(provide scheme-profile
         scheme-roles
         scheme-ops
         scheme-abi
         scheme-pipeline
         scheme-metadata
         scheme-artifact
         scheme-frame-fun
         scheme-profile-diagnostics)

(require racket/list
         racket/string
         "../../../rt/compiler/flow/api.rkt"
         "../../../rt/compiler/core/api.rkt"
         "../../../rt/compiler/core/profile.rkt"
         "../../../rt/compiler/core/frame.rkt"
         "../../../rt/compiler/core/types.rkt"
         "../../../rt/compiler/core/emit.rkt"
         "../../../rt/compiler/core/emit/context.rkt"
         "../../../rt/compiler/core/ir.rkt"
         "../meta.rkt"
         "../../state/compiler/gc-meta.rkt"
         "emit/handlers.rkt"
         "emit/scheme.rkt"
         "emit/scheme-data.rkt")

(define scheme-roles standard-roles)

(define scheme-ops
  (list
   ;; shared scalar/memory/control ops used by scheme lowering
   (make-op-spec 'const
                 #:schema '((0 dst-mem) (1 const))
                 #:arity 2 #:pure? #t)
   (make-op-spec 'mov
                 #:schema '((0 dst-mem) (1 value))
                 #:arity 2 #:pure? #t)
   (make-op-spec 'binop
                 #:schema '((0 op) (1 dst) (2 value) (3 value))
                 #:arity 4 #:pure? #t)
   (make-op-spec 'cmp
                 #:schema '((0 cc) (1 dst) (2 value) (3 value))
                 #:arity 4 #:pure? #t)
   (make-op-spec 'norm
                 #:schema '((0 dst) (1 value) (2 type))
                 #:arity 3 #:pure? #t)
   (make-op-spec 'lea
                 #:schema '((0 dst) (1 addr) (2 value))
                 #:arity 3 #:pure? #t)
   (make-op-spec 'load
                 #:schema '((0 type) (1 dst) (2 addr) (3 imm))
                 #:arity 4)
   (make-op-spec 'store
                 #:schema '((0 type) (1 addr) (2 imm) (3 mem-value))
                 #:arity 4)
   (make-op-spec 'copy-bytes
                 #:schema '((0 addr) (1 addr) (2 imm))
                 #:arity 3)
   (make-op-spec 'zero-bytes
                 #:schema '((0 addr) (1 imm))
                 #:arity 2)
   (make-op-spec 'global-get
                 #:schema '((0 dst) (1 global))
                 #:arity 2)
   (make-op-spec 'global-set
                 #:schema '((0 global) (1 mem-value))
                 #:arity 2)
   (make-op-spec 'brz
                 #:schema '((0 value) (1 label) (2 label))
                 #:arity 3)
   (make-op-spec 'brnz
                 #:schema '((0 value) (1 label) (2 label))
                 #:arity 3)
   (make-op-spec 'jump
                 #:schema '((0 label))
                 #:arity 1)
   (make-op-spec 'ret
                 #:schema '((0 mem-value))
                 #:arity 1
                 #:emit scheme-emit-ret)
   (make-op-spec 'call
                 #:roles
                 (lambda (pos nargs)
                   (cond
                     [(= pos 0) 'dst-mem]
                     [(= pos 1) 'code]
                     [(= pos (sub1 nargs)) 'label]
                     [else 'mem-value]))
                 #:arity '(at-least 3)
                 #:barrier 'call
                 #:point '(return-point last-arg)
                 #:emit scheme-emit-call)
   (make-op-spec 'tailcall
                 #:roles
                 (lambda (pos nargs)
                   (if (= pos 0) 'code 'mem-value))
                 #:arity '(at-least 1)
                 #:barrier 'tailcall
                 #:emit scheme-emit-tailcall)

   ;; No call-ptr / tailcall-ptr here: raw function-pointer descriptor calls
   ;; are an rt-language ABI feature.  Scheme calls are static `call` or
   ;; closure `app`/`app-list` (plus their tailcall-app variants).

   ;; scheme-specific ops
   (make-op-spec 'trap
                 #:schema '()
                 #:arity 0
                 #:barrier 'tailcall
                 #:emit scheme-emit-trap)
   (make-op-spec 'safepoint
                 #:schema '((0 label))
                 #:arity 1
                 #:barrier 'safepoint
                 #:emit scheme-emit-safepoint)
   ;; (alloc dst size type flags state)
   (make-op-spec 'alloc
                 #:schema '((0 dst-mem) (1 imm) (2 imm) (3 imm) (4 state))
                 #:arity 5
                 #:emit scheme-emit-alloc)
   ;; (state-get kind dst)
   (make-op-spec 'state-get
                 #:schema '((0 op) (1 dst))
                 #:arity 2
                 #:emit scheme-emit-state-get)
   ;; (app dst rator arg ... ret-label)
   (make-op-spec 'app
                 #:roles
                 (lambda (pos nargs)
                   (cond
                     [(= pos 0) 'dst-mem]
                     [(= pos (sub1 nargs)) 'label]
                     [else 'mem-value]))
                 #:arity '(at-least 3)
                 #:barrier 'call
                 #:point '(return-point last-arg)
                 #:emit scheme-emit-app)
   ;; (app-list dst rator args-list ret-label)
   (make-op-spec 'app-list
                 #:roles
                 (lambda (pos nargs)
                   (cond
                     [(= pos 0) 'dst-mem]
                     [(= pos (sub1 nargs)) 'label]
                     [else 'mem-value]))
                 #:arity 4
                 #:barrier 'call
                 #:point '(return-point last-arg)
                 #:emit scheme-emit-app-list)
   ;; (tailcall-app rator arg ... fallback-label)
   (make-op-spec 'tailcall-app
                 #:roles
                 (lambda (pos nargs)
                   (if (= pos (sub1 nargs)) 'label 'mem-value))
                 #:arity '(at-least 2)
                 #:barrier 'tailcall
                 #:emit scheme-emit-tailcall-app)
   ;; (tailcall-app-list rator args-list fallback-label)
   (make-op-spec 'tailcall-app-list
                 #:roles
                 (lambda (pos nargs)
                   (if (= pos (sub1 nargs)) 'label 'mem-value))
                 #:arity 3
                 #:barrier 'tailcall
                 #:emit scheme-emit-tailcall-app-list)
   ;; (boundary-call dst code sig flags state-param state arg ... ret-label)
   ;; state-param is (i #f) or (i <rt-param-index>).
   (make-op-spec 'boundary-call
                 #:roles
                 (lambda (pos nargs)
                   (cond
                     [(= pos 0) 'dst-mem]
                     [(= pos 1) 'code]
                     [(= pos 2) 'sig]
                     [(= pos 3) 'flags]
                     [(= pos 4) 'imm]
                     [(= pos 5) 'state]
                     [(= pos (sub1 nargs)) 'label]
                     [else 'mem-value]))
                 #:arity '(at-least 7)
                 #:barrier 'call
                 #:point '(return-point last-arg)
                 #:emit scheme-emit-boundary-call)
   ;; (snapshot-capture dst off top-end resume-code)
   (make-op-spec 'snapshot-capture
                 #:schema '((0 dst-mem) (1 mem-value) (2 mem-value) (3 mem-value))
                 #:arity 4
                 #:barrier 'safepoint
                 #:emit scheme-emit-snapshot-capture)
   ;; (resume-point dst-slot)
   (make-op-spec 'resume-point
                 #:schema '((0 mem-value))
                 #:arity 1
                 #:barrier 'safepoint
                 #:emit scheme-emit-resume-point)
   ;; (resume-continuation k value)
   (make-op-spec 'resume-continuation
                 #:schema '((0 mem-value) (1 mem-value))
                 #:arity 2
                 #:emit scheme-emit-resume-continuation)
   ;; (abort-to-prompt prompt value)
   (make-op-spec 'abort-to-prompt
                 #:schema '((0 mem-value) (1 mem-value))
                 #:arity 2
                 #:emit scheme-emit-abort-to-prompt)))

;; ---------------------------------------------------------------------------
;; 16-byte-header scheme frame layout
;;
;; Slots are params-first (signature order) then remaining slot order.  Slot
;; kind is raw | value | ptr; layout entries retain kind/width/align metadata
;; for live-map/frame-layout rodata.

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (scheme-slot-size slot)
  (define t (core-slot-type slot))
  (when (memq t '(void never))
    (raise-arguments-error 'scheme-frame "void/never slot cannot be laid out"
                           "slot" (core-slot-id slot)))
  (if (type-aggregate? t) (type-size t) (type-width t)))

(define (scheme-slot-align slot)
  (max 1 (type-align (core-slot-type slot))))

(define (scheme-slot-kind slot)
  (define k (core-slot-kind slot))
  (unless (memq k '(raw value ptr))
    (raise-arguments-error 'scheme-frame
                           "scheme slot kind must be raw/value/ptr"
                           "slot" (core-slot-id slot)
                           "kind" k))
  k)

(define (scheme-frame-fun fun)
  (define slots (core-fun-slots fun))
  (define params (core-fun-params fun))
  (define slot-by-id
    (for/hash ([s (in-list slots)]) (values (core-slot-id s) s)))
  (define param-ids (map core-param-slot params))
  (for ([id (in-list param-ids)])
    (unless (hash-has-key? slot-by-id id)
      (raise-arguments-error 'scheme-frame
                             "parameter slot does not exist" "slot" id)))
  (define ordered
    (append
     (for/list ([id (in-list param-ids)]) (hash-ref slot-by-id id))
     (for/list ([s (in-list slots)]
                #:unless (memv (core-slot-id s) param-ids))
       s)))
  (define offsets (make-hash))
  (define end
    (for/fold ([cursor 16]) ([s (in-list ordered)])
      (define a (scheme-slot-align s))
      (define at (align-up cursor a))
      (hash-set! offsets (core-slot-id s) at)
      (+ at (scheme-slot-size s))))
  (define align
    (for/fold ([m 8]) ([s (in-list ordered)])
      (max m (scheme-slot-align s))))
  (define size (align-up (max 16 end) align))
  (define param-entries
    (for/list ([p (in-list params)] [i (in-naturals)])
      (define id (core-param-slot p))
      (define slot (hash-ref slot-by-id id))
      (list i (hash-ref offsets id)
            (scheme-slot-kind slot)
            (scheme-slot-size slot)
            (scheme-slot-align slot))))
  (define slot-entries
    (for/list ([s (in-list (sort slots < #:key core-slot-id))])
      (list (core-slot-id s)
            (hash-ref offsets (core-slot-id s))
            (scheme-slot-kind s)
            (scheme-slot-size s)
            (scheme-slot-align s))))
  (list 'frame-layout
        (list 'size size)
        (list 'align align)
        (list 'header 16)
        (list 'n-param (length params))
        (list 'params param-entries)
        (list 'slots slot-entries)
        (list 'flags '(scheme))))

(define (scheme-frame-layout-valid? l)
  (and (frame-layout? l)
       (= (frame-layout-header l) 16)))

(define scheme-abi
  (abi-profile
   'scheme
   16
   scheme-frame-fun
   scheme-frame-layout-valid?
   (lambda (_profile) (scheme-runtime-helpers))
   '()
   '()))

(define scheme-pipeline
  (pipeline-profile
   '()
   '()
   '(final-module frame-map)
   (lambda (profile final-module)
     (scheme-frame-module/profile profile final-module))
   (lambda (profile inputs options)
     (emit-module/profile profile
                          (flow-data-ref inputs 'final-module)
                          (flow-data-ref inputs 'frame-map)
                          #:options options))))

(define scheme-metadata
  (metadata-profile
   (lambda (_profile module frame-map _options)
     (scheme-module-metadata-items module frame-map))))

(define scheme-artifact
  (artifact-profile
   (lambda (profile final-module _frame-map _asm _options)
     (list 'scheme-artifact-placeholder
           (list 'profile (backend-profile-name profile))
           (list 'module (core-module-path final-module))))))

(define scheme-profile
  (backend-profile
   'scheme
   1
   scheme-roles
   scheme-ops
   scheme-abi
   scheme-pipeline
   scheme-metadata
   scheme-artifact))

(define scheme-profile-diagnostics (validate-backend-profile scheme-profile))
(unless (null? scheme-profile-diagnostics)
  (error 'scheme-profile "invalid scheme backend profile:\n~a"
         (string-join scheme-profile-diagnostics "\n")))
