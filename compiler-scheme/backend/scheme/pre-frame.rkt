#lang racket/base

;; Pre-RA scheme frame and safepoint plan.
;;
;; Scheme frames are indexed slots after a 24B header:
;;   slots 0..nparams-1            ABI parameter slots
;;   slots nparams..nparams+1      hidden mark_map/frame_id aux slots
;;   slots nparams+2+v             reserved home slot for vreg v
;;
;; Every safepoint-live vreg is forced to its reserved slot home, so the site
;; live-mask is fixed before register allocation, save-map is always empty, and
;; GC/call code size does not depend on RA.

(provide (struct-out sl-site-info)
         (struct-out scheme-pre-frame-plan)
         build-scheme-pre-frame-plan
         scheme-pre-frame-home-slot-id
         scheme-pre-frame-home-offset
         scheme-pvreg-for-vreg
         scheme-vreg-id-of-pvreg)

(require racket/list
         racket/set
         racket/vector
         "../../abi/api.rkt"
         "../scheme/lir.rkt"
         "../scheme/analyzer.rkt"
         "../scheme/liveness.rkt"
         "../scheme/analyzer.rkt"
         "../../../compiler/backend/rv64-prelayout/ir.rkt")

(struct sl-site-info (site label live-slots save-map kind) #:transparent)

(struct scheme-pre-frame-plan
  (function
   frame-size
   slot-count
   slot-classes
   home-base-slot
   home-slot-ids       ; vector vreg-id -> slot index
   home-offsets        ; vector vreg-id -> byte offset
   site-map            ; hash site-id -> sl-site-info
   forced-slot-ids     ; sorted list of vreg ids
   fn-key)
  #:transparent)

(define (scheme-pre-frame-home-slot-id plan vid)
  (vector-ref (scheme-pre-frame-plan-home-slot-ids plan) vid))

(define (scheme-pre-frame-home-offset plan vid)
  (vector-ref (scheme-pre-frame-plan-home-offsets plan) vid))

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

(define (build-lir-interference fn liveness nvregs)
  (define graph (make-vector nvregs 0))
  (define (add-edge! a b)
    (unless (= a b)
      (vector-set! graph a
                   (bitwise-ior (vector-ref graph a)
                                (arithmetic-shift 1 b)))
      (vector-set! graph b
                   (bitwise-ior (vector-ref graph b)
                                (arithmetic-shift 1 a)))))
  (define nblocks (vector-length (sl-function-blocks fn)))
  (for ([bi (in-range nblocks)])
    (define m (liveness-item-count liveness bi))
    (for ([ii (in-range (add1 m))])
      (define info (liveness-item-info liveness bi ii))
      (define live-out (liveness-item-live-out liveness bi ii))
      (define defs (sl-info-defs info))
      (define defs-bits
        (for/fold ([b 0]) ([d (in-list defs)])
          (bitwise-ior b (arithmetic-shift 1 d))))
      (define live-or-defs (bitwise-ior live-out defs-bits))
      (for ([d (in-list defs)])
        (define rest
          (bitwise-and live-or-defs
                       (bitwise-not (arithmetic-shift 1 d))))
        (for ([n (in-list (bitset-members rest))])
          (add-edge! d n)))))
  graph)

(define (color-interference-graph graph nvregs)
  (define order
    (sort (for/list ([v (in-range nvregs)]) v)
          (lambda (a b)
            (define da (bitset-count (vector-ref graph a)))
            (define db (bitset-count (vector-ref graph b)))
            (if (= da db) (< a b) (> da db)))))
  (define colors (make-vector nvregs #f))
  (define max-color -1)
  (for ([v (in-list order)])
    (define occupied
      (for/set ([n (in-list (bitset-members (vector-ref graph v)))]
                #:when (vector-ref colors n))
        (vector-ref colors n)))
    (define c
      (for/first ([c (in-naturals)] #:unless (set-member? occupied c)) c))
    (vector-set! colors v c)
    (set! max-color (max max-color c)))
  (values colors (add1 max-color)))

(define (collect-raw-sites fn liveness nvregs)
  (define fn-id (sl-function-id fn))
  (define sites (make-hash))
  (define forced (make-hash))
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
        (define live-ids
          (safepoint-live-vregs
           info (liveness-item-live-out liveness bi ii)))
        (for ([v (in-list live-ids)])
          (unless (< v nvregs)
            (error 'scheme-prelayout
                   "safepoint live vreg ~a out of range in ~a" v fn-id))
          (hash-set! forced v #t))
        (hash-set! sites site (list info live-ids)))))
  (values sites (sort (hash-keys forced) <)))

(define (color-forced-slots graph forced-ids)
  (define colors (make-vector (vector-length graph) #f))
  (define order
    (sort forced-ids
          (lambda (a b)
            (define da (bitset-count (vector-ref graph a)))
            (define db (bitset-count (vector-ref graph b)))
            (if (= da db) (< a b) (> da db)))))
  (define max-color -1)
  (for ([v (in-list order)])
    (define occupied
      (for/set ([n (in-list (bitset-members (vector-ref graph v)))]
                #:when (vector-ref colors n))
        (vector-ref colors n)))
    (define c
      (for/first ([c (in-naturals)] #:unless (set-member? occupied c)) c))
    (vector-set! colors v c)
    (set! max-color (max max-color c)))
  (values colors (add1 max-color)))

(define (build-scheme-pre-frame-plan fn liveness)
  (unless (and (sl-function? fn) (liveness-result? liveness))
    (error 'scheme-prelayout "expected sl-function and liveness-result"))
  (define id (sl-function-id fn))
  (define nparams (sl-function-nparams fn))
  (define nvregs (sl-function-nvregs fn))
  (define home-base (+ nparams abi-frame-aux-slot-count))
  (define graph (build-lir-interference fn liveness nvregs))
  (define-values (raw-sites forced)
    (collect-raw-sites fn liveness nvregs))
  (define-values (forced-colors num-forced-colors)
    (color-forced-slots graph forced))
  (define home-slot-ids (make-vector nvregs #f))
  (define home-offsets (make-vector nvregs #f))
  (for ([v (in-list forced)])
    (define sid (+ home-base (vector-ref forced-colors v)))
    (vector-set! home-slot-ids v sid)
    (vector-set! home-offsets v (abi-scheme-frame-slot-offset sid)))
  (define slot-count (+ home-base num-forced-colors))
  (define frame-size (abi-scheme-frame-size-for-slots slot-count))
  (define slot-classes (make-vector slot-count 'value))
  (define mark-slot (+ nparams abi-frame-mark-slot-delta))
  (define site-map
    (for/hash ([(site pair) (in-hash raw-sites)])
      (define info (car pair))
      (define live-ids (cadr pair))
      (define live-slots
        (sort (remove-duplicates
               (cons mark-slot
                     (for/list ([v (in-list live-ids)])
                       (vector-ref home-slot-ids v))))
              <))
      (values site
              (sl-site-info site (sl-site-label id site)
                            live-slots '() (site-kind info)))))
  (scheme-pre-frame-plan fn frame-size slot-count slot-classes
                         home-base home-slot-ids home-offsets
                         site-map forced id))
