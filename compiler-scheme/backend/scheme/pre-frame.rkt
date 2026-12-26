#lang racket/base

;; L2 scheme frame and safepoint-site planning.
;;
;; Scheme frames are indexed slots after a 24B header:
;;   slots 0..nparams-1            ABI parameter slots
;;   slots nparams..nparams+1      hidden mark_map/frame_id aux slots
;;   slot nparams+2 ...            home pool (allocated by shared L5)
;;
;; pre-frame fixes only the original slots and home-pool start; it does not
;; preallocate ordinary vreg homes or safepoint live-slot sets.

(provide (struct-out sl-site-info)
         (struct-out scheme-pre-frame-plan)
         scheme-frame-policy
         build-scheme-pre-frame-plan
         scheme-pvreg-for-vreg
         scheme-vreg-id-of-pvreg)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../scheme/lir.rkt"
         "../scheme/analyzer.rkt"
         "../scheme/liveness.rkt"
         "../../../compiler/backend/rv64/frame.rkt"
         "../../../compiler/backend/rv64/ir.rkt")

(struct sl-site-info (site label live-slots save-map kind) #:transparent)

(define scheme-frame-policy
  (make-frame-policy #:name 'scheme-frame
                     #:frame-alignment abi-frame-alignment
                     #:header-bytes abi-scheme-frame-header-bytes
                     #:return-offset abi-scheme-frame-return-offset
                     #:parent-offset abi-scheme-frame-parent-offset
                     #:return-gc-info-offset abi-scheme-frame-return-gc-info-offset
                     #:param-start-offset abi-scheme-frame-header-bytes
                     #:slot-class-default 'value
                     #:home-slot-size 8
                     #:frame-size-item-size 8
                     #:home-slot-max-offset 2047))

(struct scheme-pre-frame-plan
  (function
   frame-size          ; original-only frame size (no home slots)
   slot-count          ; original slot count = nparams + hidden aux
   slot-classes
   home-base
   site-map            ; site-id -> sl-site-info(label, kind; live-slots deferred)
   fn-key
   frame-plan)         ; shared L2 frame-layout-plan
  #:transparent)

(define (scheme-pvreg-for-vreg plan vid)
  (pvreg (list 'scheme-vreg (scheme-pre-frame-plan-fn-key plan) vid)))

(define (scheme-vreg-id-of-pvreg pv)
  (define id (pvreg-id pv))
  (and (list? id)
       (= (length id) 3)
       (eq? (first id) 'scheme-vreg)
       (let ([vid (third id)])
         (and (exact-nonnegative-integer? vid) vid))))

(define (site-kind info)
  (cond
    [(sl-info-capture? info) 'capture]
    [(sl-info-alloc? info) 'alloc]
    [(sl-info-prompt-call? info) 'prompt]
    [(sl-info-call? info) 'call]
    [else (error 'scheme-prelayout
                 "safepoint item is neither alloc/call/capture: ~s" info)]))

(define (collect-safepoint-sites fn liveness fn-id)
  (define sites (make-hash))
  (define blocks (sl-function-blocks fn))
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define instrs (sl-block-instrs b))
    (for ([inst (in-vector instrs)] [ii (in-naturals)])
      (define info (liveness-item-info liveness bi ii))
      (when (sl-info-safepoint? info)
        (define site (sl-info-site info))
        (unless (and (exact-nonnegative-integer? site))
          (error 'scheme-prelayout
                 "safepoint item without site id in ~a" fn-id))
        (when (hash-has-key? sites site)
          (error 'scheme-prelayout "duplicate safepoint site ~a in ~a"
                 site fn-id))
        (hash-set! sites site
                   (sl-site-info site (sl-site-label fn-id site)
                                 '() '() (site-kind info))))))
  sites)

(define (build-scheme-pre-frame-plan fn liveness)
  (unless (and (sl-function? fn) (liveness-result? liveness))
    (error 'scheme-prelayout "expected sl-function and liveness-result"))
  (define id (sl-function-id fn))
  (define nparams (sl-function-nparams fn))
  (define home-base (+ nparams abi-frame-aux-slot-count))
  (define slot-count home-base)
  (define frame-size (abi-scheme-frame-size-for-slots slot-count))
  (define slot-classes (make-vector slot-count 'value))
  (define sites (collect-safepoint-sites fn liveness id))
  (define home-area-start (abi-scheme-frame-slot-offset home-base))
  (define frame-plan
    (make-frame-layout-plan
     #:function-key id
     #:frame-policy scheme-frame-policy
     #:original-frame-layout (list 'scheme-frame-layout id slot-count slot-classes)
     #:original-slot-count slot-count
     #:original-frame-bytes home-area-start
     #:home-area-start-offset home-area-start
     #:fn-key id
     #:pvreg-namespace 'scheme))
  (scheme-pre-frame-plan fn frame-size slot-count slot-classes home-base
                         sites id frame-plan))
