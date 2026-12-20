#lang racket/base

;; rt world backend profile.
;;
;; Owns rt's op schemas, ABI policy, frame layout, emit handlers, runtime
;; helpers and module metadata.  The generic engine in `../core/` has no
;; rt-specific branches.

(provide rt-profile
         rt-roles
         rt-ops
         rt-abi
         rt-pipeline
         rt-metadata
         rt-artifact)

(require racket/list
         racket/string
         "../flow/api.rkt"
         "../core/profile.rkt"
         "../core/frame.rkt"
         "../core/emit.rkt"
         "../core/emit/context.rkt"
         "../core/ir.rkt"
         "helpers.rkt"
         "metadata.rkt"
         "emit/handlers.rkt")

(define rt-roles standard-roles)

(define (fixed roles) roles)

(define rt-ops
  (list
   ;; pure scalar/control ops (builtin engine emitter)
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

   ;; ABI-sensitive ops implemented by the rt profile emitter.
   ;; call-ptr/tailcall-ptr below are rt-language raw function-pointer
   ;; descriptor calls; the scheme language layer deliberately has no such
   ;; op/ABI and uses closure app/app-list instead.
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
                 #:emit rt-emit-call)
   (make-op-spec 'call-ptr
                 #:roles
                 (lambda (pos nargs)
                   (cond
                     [(= pos 0) 'dst-mem]
                     [(= pos 1) 'target]
                     [(= pos 2) 'sig]
                     [(= pos (sub1 nargs)) 'label]
                     [else 'mem-value]))
                 #:arity '(at-least 4)
                 #:barrier 'call
                 #:point '(return-point last-arg)
                 #:emit rt-emit-call-ptr)
   (make-op-spec 'tailcall
                 #:roles
                 (lambda (pos nargs)
                   (if (= pos 0) 'code 'mem-value))
                 #:arity '(at-least 1)
                 #:barrier 'tailcall
                 #:emit rt-emit-tailcall)
   (make-op-spec 'tailcall-ptr
                 #:roles
                 (lambda (pos nargs)
                   (cond
                     [(= pos 0) 'target]
                     [(= pos 1) 'sig]
                     [else 'mem-value]))
                 #:arity '(at-least 2)
                 #:barrier 'tailcall
                 #:emit rt-emit-tailcall-ptr)
   (make-op-spec 'ret
                 #:schema '((0 mem-value))
                 #:arity 1
                 #:emit rt-emit-ret)))

(define (rt-frame-layout fun)
  (frame-fun-raw
   fun
   24
   #:param-kind
   (lambda (slot)
     (if (eq? (core-slot-kind slot) 'sret) 'sret 'raw))))

(define rt-abi
  (abi-profile
   'rt
   24
   rt-frame-layout
   frame-layout?
   rt-runtime-helpers
   '()
   '()))

(define rt-pipeline
  (pipeline-profile
   '()
   '()
   '(final-module frame-map)
   (lambda (profile final-module)
     (frame-module/profile profile final-module))
   (lambda (profile inputs options)
     (emit-module/profile profile
                          (flow-data-ref inputs 'final-module)
                          (flow-data-ref inputs 'frame-map)
                          #:options options))))

(define rt-metadata
  (metadata-profile
   (lambda (_profile module frame-map options)
     (rt-call-desc-items module frame-map options))))

(define rt-artifact
  (artifact-profile
   (lambda (profile final-module frame-map asm options)
     (list 'rt-artifact-placeholder
           (list 'profile (backend-profile-name profile))
           (list 'module (core-module-path final-module))))))

(define rt-profile
  (backend-profile
   'rt
   1
   rt-roles
   rt-ops
   rt-abi
   rt-pipeline
   rt-metadata
   rt-artifact))

(define rt-profile-diagnostics (validate-backend-profile rt-profile))
(unless (null? rt-profile-diagnostics)
  (error 'rt-profile "invalid rt backend profile:\n~a"
         (string-join rt-profile-diagnostics "\n")))
