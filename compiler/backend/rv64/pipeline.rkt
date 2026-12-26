#lang racket/base

;; Shared L4-L6 orchestration for rt / srt / scheme pcode units.
;;
;;   concatenated raw-pcode units
;;     -> code-only layout + monotone branch relaxation
;;     -> per-unit pcode liveness/interference + home allocation
;;     -> final frame facts + safepoint live-slot maps + capacity checks
;;     -> lower with pvreg home / pframesize resolution (per-unit policy)
;;     -> layout-preservation check

(provide (struct-out pcode-unit)
         (struct-out pcode-unit-result)
         (struct-out pcode-pipeline-result)
         run-pcode-pipeline)

(require racket/list
         racket/set
         racket/vector
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "target.rkt"
         "frame.rkt"
         "ir.rkt"
         "layout.rkt"
         "relax.rkt"
         "allocate.rkt"
         "lower.rkt")

;; A unit carries its raw pcode block slice and fixed L2 frame plan.  The
;; frame plan may be #f for platform-only units that have no value homes.
(struct pcode-unit
  (kind name code frame-layout-plan function-key)
  #:transparent)

(struct pcode-unit-result
  (kind
   name
   relaxed-code
   frame-layout-plan
   allocation
   home-map
   frame-facts          ; #f for platform-only unit
   safepoint-live-offsets) ; hash site-id -> sorted list of slot byte offsets
  #:transparent)

(struct pcode-pipeline-result
  (relaxed
   lowered
   all-homes
   unit-results
   units-by-name
   frame-facts-by-key)
  #:transparent)

(define (pipeline-error fmt . args)
  (apply error 'rv64-backend fmt args))

(define (block-labels blocks)
  (for/fold ([acc (set)]) ([b (in-list blocks)])
    (define with-heads
      (for/fold ([acc* acc]) ([lbl (in-list (pblock-labels b))])
        (set-add acc* (normalize-path lbl))))
    (for/fold ([acc* with-heads]) ([it (in-list (pblock-items b))])
      (if (plabel? it)
          (set-add acc* (normalize-path (plabel-path it)))
          acc*))))

(define (slice-relaxed-code relaxed units)
  (define blocks (list->vector (pcode-blocks relaxed)))
  (define total (vector-length blocks))
  (define all-falls (pcode-falls relaxed))
  (define assigned-falls (make-hash))
  (define offset 0)
  (define out
    (for/list ([u (in-list units)])
      (define n (length (pcode-blocks (pcode-unit-code u))))
      (when (> (+ offset n) total)
        (pipeline-error "relaxed code lost blocks for unit ~a" (pcode-unit-name u)))
      (define bs (for/list ([i (in-range n)]) (vector-ref blocks (+ offset i))))
      (set! offset (+ offset n))
      (define labels (block-labels bs))
      (define falls
        (for/list ([f (in-list all-falls)]
                   #:when (set-member? labels (normalize-path (pfall-from f))))
          (when (hash-has-key? assigned-falls f)
            (pipeline-error "fallthrough fact assigned to multiple units: ~s" f))
          (hash-set! assigned-falls f #t)
          f))
      (pcode bs falls)))
  (unless (= offset total)
    (pipeline-error "extra blocks after unit slicing: ~a vs ~a" offset total))
  (for ([f (in-list all-falls)])
    (unless (hash-has-key? assigned-falls f)
      (pipeline-error "fallthrough fact from unknown unit label: ~s" f)))
  out)

(define (unit-policy u)
  (define plan (pcode-unit-frame-layout-plan u))
  (and plan (frame-layout-plan-frame-policy plan)))

(define (collect-unit-policies units)
  ;; Returns hash function-key -> frame-policy.  Duplicate keys are rejected:
  ;; they would make final frame facts ambiguous.
  (define policies (make-hash))
  (for ([u (in-list units)])
    (define plan (pcode-unit-frame-layout-plan u))
    (define plan-key (and plan (frame-layout-plan-function-key plan)))
    (define unit-key (pcode-unit-function-key u))
    (when (and plan-key unit-key (not (equal? plan-key unit-key)))
      (pipeline-error "unit ~a function key ~s disagrees with frame plan key ~s"
                      (pcode-unit-name u) unit-key plan-key))
    (when plan
      (when (hash-has-key? policies plan-key)
        (pipeline-error "duplicate frame-layout plan key ~s" plan-key))
      (hash-set! policies plan-key (frame-layout-plan-frame-policy plan))))
  policies)

(define (run-pcode-pipeline target units layout-spec
                            [externs '()]
                            #:make-scratch [make-scratch #f])
  (unless (and (list? units) (pair? units))
    (pipeline-error "expected non-empty pcode unit list"))
  (define policies-by-key (collect-unit-policies units))
  (define size-by-key
    (for/hash ([(key policy) (in-hash policies-by-key)])
      (values key (frame-policy-frame-size-item-size policy))))
  ;; All-platform programs have no frame facts; use the generic policy for
  ;; their lowering checks.
  (define base-policy*
    (let ([first-with-plan
           (for/first ([u (in-list units)]
                       #:when (pcode-unit-frame-layout-plan u))
             (frame-layout-plan-frame-policy
              (pcode-unit-frame-layout-plan u)))])
      (or first-with-plan default-frame-policy)))
  (define combined
    (pcode
     (append* (for/list ([u (in-list units)])
                (pcode-blocks (pcode-unit-code u))))
     (append* (for/list ([u (in-list units)])
                (pcode-falls (pcode-unit-code u))))))
  (define relaxed
    (relax-code target combined '() layout-spec externs
                #:make-scratch make-scratch
                #:frame-size-item-size size-by-key))
  (define unit-relaxed (slice-relaxed-code relaxed units))
  (define available (pcode-available-registers))
  (define all-homes (make-hash))
  (define facts-by-key (make-hash))
  (define unit-results
    (for/list ([u (in-list units)] [code (in-list unit-relaxed)])
      (define plan (pcode-unit-frame-layout-plan u))
      (define name (pcode-unit-name u))
      (define max-home-limit
        (and plan (frame-layout-plan-home-slot-count-limit plan)))
      (define alloc
        (allocate-pcode-homes
         code
         #:available-registers available))
      (define home-map
        (pcode-allocation-home-map
         alloc
         (lambda (pv ordinal)
           (unless plan
             (pipeline-error
              "platform unit ~a spilled virtual register ~s without a frame plan"
              name pv))
           (when (and max-home-limit (>= ordinal max-home-limit))
             (pipeline-error
              "unit ~a home slot ordinal ~a exceeds policy encodable range (~a slots)"
              name ordinal max-home-limit))
           (frame-layout-plan-home-offset plan ordinal))))
      (for ([(pv home) (in-hash home-map)])
        (when (hash-has-key? all-homes pv)
          (pipeline-error "duplicate pvreg home for ~s" pv))
        (hash-set! all-homes pv home))
      (define facts
        (and plan
             (finalize-frame-facts plan (pcode-allocation-slot-count alloc))))
      (when facts
        (define key (frame-layout-plan-function-key plan))
        (when (hash-has-key? facts-by-key key)
          (pipeline-error "duplicate final frame facts for function ~s" key))
        (define frame-size (frame-facts-frame-size facts))
        (when (> frame-size rv64-max-frame-bytes)
          (pipeline-error
           "function ~a final frame size ~a exceeds segment capacity ~a"
           key frame-size rv64-max-frame-bytes))
        (hash-set! facts-by-key key facts))
      ;; Every live pvreg at a psafepoint was marked must-slot by pcode
      ;; liveness; map those pvregs to final slot byte offsets.
      (define safepoint-offsets (make-hash))
      (for ([(sid site) (in-hash (pcode-liveness-safepoint-sites
                                  (pcode-allocation-liveness alloc)))])
        (define offs
          (sort
           (remove-duplicates
            (for/list ([pv (in-list (pcode-safepoint-site-pvregs site))])
              (define h (hash-ref home-map pv #f))
              (unless (home-slot? h)
                (pipeline-error
                 "safepoint site ~a live pvreg ~s has non-slot home ~s"
                 sid pv h))
              (home-slot-offset h)))
           <))
        (hash-set! safepoint-offsets sid offs))
      (pcode-unit-result (pcode-unit-kind u) name code plan alloc home-map
                         facts safepoint-offsets)))
  (define frame-sizes
    (for/hash ([(key facts) (in-hash facts-by-key)])
      (values key (frame-facts-frame-size facts))))
  (define lowered-units
    (for/list ([u (in-list units)] [r (in-list unit-results)])
      (define policy (or (unit-policy u) base-policy*))
      (lower-code target
                  (pcode-unit-result-relaxed-code r)
                  (pcode-unit-result-home-map r)
                  frame-sizes
                  policy
                  #:frame-size-item-size-by-key size-by-key)))
  (define lowered
    (make-code (append* (for/list ([c (in-list lowered-units)])
                          (code-blocks c)))
               (append* (for/list ([c (in-list lowered-units)])
                          (code-falls c)))))
  (check-layout-preserved target relaxed lowered layout-spec externs
                          #:frame-size-item-size size-by-key)
  (define by-name (make-hash))
  (for ([r (in-list unit-results)])
    (when (hash-has-key? by-name (pcode-unit-result-name r))
      (pipeline-error "duplicate unit name ~s" (pcode-unit-result-name r)))
    (hash-set! by-name (pcode-unit-result-name r) r))
  (pcode-pipeline-result relaxed lowered all-homes unit-results by-name
                         facts-by-key))
