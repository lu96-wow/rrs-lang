#lang racket/base

;; Scheme backend profile + GC metadata tests: op schema/validation, 16-byte
;; frame layout, slot liveness/live-map scannable filtering, code-desc views.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../../rt/compiler/core/api.rkt"
         "../../compiler/backend/profile.rkt"
         "../../compiler/meta.rkt"
         "../../state/compiler/gc-meta.rkt")

(check-equal? (validate-backend-profile scheme-profile) '())
(define summary (profile-summary scheme-profile))
(check-equal? (cadr (assq 'name (cdr summary))) 'scheme)
(check-equal? (cadr (assq 'frame-header (cdr summary))) 16)
(define ops (cadr (assq 'ops (cdr summary))))
(for ([op (in-list '(boundary-call app app-list tailcall-app alloc state-get
                     safepoint snapshot-capture resume-point))])
  (check-true (and (memq op ops) #t) (format "missing scheme op ~a" op)))
;; Raw function-pointer descriptor calls are rt-only; scheme profile must not
;; define or emit them.
(check-false (and (memq 'call-ptr ops) #t))
(check-false (and (memq 'tailcall-ptr ops) #t))
(check-false (profile-known-op? scheme-profile 'call-ptr))
(check-false (profile-known-op? scheme-profile 'tailcall-ptr))

(define raw-type '(bnum 64 #t))
(define slot0 (make-core-slot 0 val-type 'value "v"))
(define slot1 (make-core-slot 1 raw-type 'raw "raw"))
(define safepoint-instr (core-instr 'safepoint #f (list 'sp 0)))
(define store1 (core-instr 'store #f raw-type (core-s 1) (core-i 0) (core-s 0)))
(define store2 (core-instr 'store #f raw-type (core-s 1) (core-i 0) (core-s 1)))
(define fun
  (make-core-fun '(m f) 'f '() val-type
                 '()
                 (list slot0 slot1)
                 'entry
                 (list (make-core-block 'entry
                                        (list safepoint-instr store1 store2)
                                        (core-instr 'ret #f (core-i 0))
                                        #f))
                 #f
                 (make-core-scheme-meta 0 0 '())))

(define layout (scheme-frame-fun fun))
(check-true (frame-layout? layout))
(check-equal? (frame-layout-header layout) 16)
(check-equal? (frame-layout-size layout) 32)
(check-equal? (frame-layout-slot-offset layout 0) 16)
(check-equal? (frame-layout-slot-offset layout 1) 24)
(check-equal? (frame-layout-n-param layout) 0)

(define cfg (build-cfg fun))
(define liveness (scheme-slot-liveness/profile scheme-profile fun cfg))
(check-equal? (cadr (assq 'nslots (cdr liveness))) 2)
(define live-maps
  (scheme-live-maps-for-fun/profile scheme-profile fun layout))
(check-equal? (length live-maps) 1)
(define lm (cadr (car live-maps)))
(check-equal? (cadr (assq 'kind (cdr lm))) 'safepoint)
;; slot 0 is value (scannable), slot 1 is raw (excluded)
(check-equal? (scheme-live-map-live-slots lm) '(0))
(check-equal? (cadr (assq 'slots (cdr lm))) 2)
(check-equal? (cadr (assq 'frame-size (cdr lm))) 32)

(define code-desc
  (scheme-code-desc-for-fun/profile fun layout live-maps))
(check-equal? (cadr (assq 'entry (cdr code-desc))) '(m f))
(check-equal? (cadr (assq 'n-param (cdr code-desc))) 0)
(check-equal? (cadr (assq 'arity-flags (cdr code-desc))) 0)
(check-equal? (length (cadr (assq 'live-maps (cdr code-desc)))) 1)

(printf "tests/backend/profile: ok\n")
