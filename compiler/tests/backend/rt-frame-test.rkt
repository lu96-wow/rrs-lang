#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../common/api.rkt"
         "../../abi/api.rkt"
         "../../lang/rt/types.rkt"
         "../../common/diagnostics.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/frame.rkt"
         "../../backend/rv64/metadata.rkt")

;; ---------------------------------------------------------------------------
;; explicit byte-offset frame layout

(define arr2 (array-type 'b64 2))
(define arr3 (array-type 'b64 3))
(define fl-fn
  (lir-function
   'frame-test 3 arr2 0
   (vector
    (lir-slot 0 'param 'b8 1 1 "p0" #f)
    (lir-slot 1 'param 's64 8 8 "p1" #f)
    (lir-slot 2 'param arr2 16 8 "p2" #f)
    (lir-slot 3 'sret (ptr-type arr2) 8 8 "sret" #f)
    (lir-slot 4 'local 's64 8 8 "x" #f)
    (lir-slot 5 'aggregate arr3 24 8 "arr" #f)
    (lir-slot 6 'spill 'b64 8 8 "spill0" #f))
   #t
   (vector
    (lir-block 'entry (vector) (term-unreachable #f))) #f))

(define fl (build-frame-layout fl-fn))
(check-equal? (frame-layout-name fl) 'frame-test)
(check-equal? (frame-layout-header-size fl) 16)
(check-equal? (frame-layout-align fl) 16)
(check-equal? (frame-layout-size fl) 96)
(check-equal? (frame-layout-slot-offsets fl) #(16 24 32 48 56 64 88))
(check-equal? (frame-slot-offset-of fl 0) 16)
(check-equal? (frame-slot-offset-of fl 1) 24)
(check-equal? (frame-slot-offset-of fl 2) 32)
(check-equal? (frame-slot-offset-of fl 3) 48)
(check-equal? (frame-slot-offset-of fl 4) 56)
(check-equal? (frame-slot-offset-of fl 5) 64)
(check-equal? (frame-slot-offset-of fl 6) 88)
(check-equal? (frame-source-param-offset fl 0) 16)
(check-equal? (frame-source-param-offset fl 1) 24)
(check-equal? (frame-source-param-offset fl 2) 32)
(check-equal? (frame-sret-offset fl) 48)
(check-equal? (frame-sret-slot-id fl) 3)
(check-equal? (call-desc-physical-param-offsets fl) '(16 24 32 48))
(define desc-items (call-desc-rich-items 'frame-test 'frame-test fl))
(check-true (and (member (list 'b64 96) desc-items) #t))
(check-true (and (member (list 'b64 16) desc-items) #t))
(define params (frame-layout-params fl))
(check-equal? (vector-length params) 3)
(check-equal? (frame-param-kind (vector-ref params 0)) 'raw)
(check-equal? (frame-param-kind (vector-ref params 1)) 'raw)
(check-equal? (frame-param-kind (vector-ref params 2)) 'aggregate)
(check-equal? (frame-param-width (vector-ref params 2)) 16)
(check-equal? (frame-param-align (vector-ref params 2)) 8)

;; empty frame is still one 16-byte header
(define fl-empty
  (build-frame-layout
   (lir-function 'empty 0 'void 0 #() #f
                 (vector (lir-block 'entry (vector) (term-ret #f #f))) #f)))
(check-equal? (frame-layout-size fl-empty) 16)

(printf "tests/backend/rt-frame: ok\n")
