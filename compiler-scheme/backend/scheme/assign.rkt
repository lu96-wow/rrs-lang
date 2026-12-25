#lang racket/base

;; Scheme LIR assignment (S2):
;;   - replace every vreg by its allocated preg or frame-slot home;
;;   - color spilled vregs onto reusable value slots after the ABI param slots;
;;   - allocate reusable caller-save slots for register-home values live across
;;     safepoint sites and build the site table (live-slot set + save map);
;;   - all frame slots are class `value` (design/scheme-compiler.md §2.4).

(provide (struct-out sl-site-info)
         (struct-out located-function)
         (struct-out located-program)
         assign-function
         assign-program)

(require racket/list
         racket/set
         racket/vector
         "lir.rkt"
         "analyzer.rkt"
         "liveness.rkt"
         "regalloc.rkt"
         "../../abi/api.rkt"
         "../rv64/layout.rkt")

(struct sl-site-info (site label live-slots save-map kind) #:transparent)

(struct located-function
  (function            ; sl-function with operands rewritten to preg/slot/imm
   home                ; vector vreg-id -> sl-preg or sl-slot
   nparams             ; total ABI parameter slots (includes hidden self slot 0)
   slot-count
   frame-size
   slot-classes        ; vector of 'value
   site-map            ; hash site-id -> sl-site-info
   liveness
   allocation)
  #:transparent)

(struct located-program
  (entry-global start-fn functions globals constants modules)
  #:transparent)

(define (rewrite-operand o home nvregs)
  (cond
    [(sl-vreg? o)
     (define id (sl-vreg-id o))
     (unless (and (exact-nonnegative-integer? id) (< id nvregs))
       (error 'scheme-assign "vreg ~a out of range 0..~a" id (sub1 nvregs)))
     (vector-ref home id)]
    [(or (sl-imm? o) (sl-preg? o) (sl-slot? o)
         (sl-global-ref? o) (sl-label? o))
     o]
    [else (error 'scheme-assign "invalid operand: ~s" o)]))

(define (rewrite-args args home nvregs)
  (for/vector ([a (in-vector args)])
    (rewrite-operand a home nvregs)))

(define (rewrite-instr inst home nvregs)
  (cond
    [(sl-param? inst)
     (sl-param (rewrite-operand (sl-param-dst inst) home nvregs)
               (sl-param-index inst))]
    [(sl-const? inst)
     (sl-const (rewrite-operand (sl-const-dst inst) home nvregs)
               (sl-const-value inst))]
    [(sl-mov? inst)
     (sl-mov (rewrite-operand (sl-mov-dst inst) home nvregs)
             (rewrite-operand (sl-mov-src inst) home nvregs))]
    [(sl-local-load? inst)
     (sl-local-load (rewrite-operand (sl-local-load-dst inst) home nvregs)
                    (sl-local-load-index inst))]
    [(sl-local-store? inst)
     (sl-local-store (sl-local-store-index inst)
                     (rewrite-operand (sl-local-store-src inst) home nvregs))]
    [(sl-free-load? inst)
     (sl-free-load (rewrite-operand (sl-free-load-dst inst) home nvregs)
                   (rewrite-operand (sl-free-load-self inst) home nvregs)
                   (sl-free-load-index inst))]
    [(sl-free-store? inst)
     (sl-free-store (rewrite-operand (sl-free-store-self inst) home nvregs)
                    (sl-free-store-index inst)
                    (rewrite-operand (sl-free-store-src inst) home nvregs))]
    [(sl-box-alloc? inst)
     (sl-box-alloc (rewrite-operand (sl-box-alloc-dst inst) home nvregs)
                   (rewrite-operand (sl-box-alloc-init inst) home nvregs)
                   (sl-box-alloc-site inst))]
    [(sl-box-ref? inst)
     (sl-box-ref (rewrite-operand (sl-box-ref-dst inst) home nvregs)
                 (rewrite-operand (sl-box-ref-box inst) home nvregs))]
    [(sl-box-set!? inst)
     (sl-box-set! (rewrite-operand (sl-box-set!-box inst) home nvregs)
                  (rewrite-operand (sl-box-set!-src inst) home nvregs))]
    [(sl-obj-alloc? inst)
     (sl-obj-alloc (rewrite-operand (sl-obj-alloc-dst inst) home nvregs)
                   (sl-obj-alloc-type inst)
                   (sl-obj-alloc-size inst)
                   (sl-obj-alloc-site inst))]
    [(sl-alloc-dyn? inst)
     (sl-alloc-dyn (rewrite-operand (sl-alloc-dyn-dst inst) home nvregs)
                   (sl-alloc-dyn-type inst)
                   (rewrite-operand (sl-alloc-dyn-len inst) home nvregs)
                   (rewrite-operand (sl-alloc-dyn-fill inst) home nvregs)
                   (sl-alloc-dyn-site inst))]
    [(sl-load? inst)
     (sl-load (sl-load-type inst)
              (rewrite-operand (sl-load-dst inst) home nvregs)
              (rewrite-operand (sl-load-addr inst) home nvregs)
              (sl-load-offset inst))]
    [(sl-store? inst)
     (sl-store (sl-store-type inst)
               (rewrite-operand (sl-store-value inst) home nvregs)
               (rewrite-operand (sl-store-addr inst) home nvregs)
               (sl-store-offset inst))]
    [(sl-global-load? inst)
     (sl-global-load (rewrite-operand (sl-global-load-dst inst) home nvregs)
                     (sl-global-load-gid inst))]
    [(sl-global-store? inst)
     (sl-global-store (sl-global-store-gid inst)
                      (rewrite-operand (sl-global-store-src inst) home nvregs))]
    [(sl-prim? inst)
     (sl-prim (sl-prim-op inst)
              (rewrite-operand (sl-prim-dst inst) home nvregs)
              (rewrite-args (sl-prim-args inst) home nvregs))]
    [(sl-closure-alloc? inst)
     (sl-closure-alloc (rewrite-operand (sl-closure-alloc-dst inst) home nvregs)
                       (sl-closure-alloc-fn-id inst)
                       (rewrite-args (sl-closure-alloc-free-vals inst) home nvregs)
                       (sl-closure-alloc-site inst))]
    [(sl-call? inst)
     (define dst (sl-call-dst inst))
     (sl-call (and dst (rewrite-operand dst home nvregs))
              (rewrite-operand (sl-call-callee inst) home nvregs)
              (rewrite-args (sl-call-args inst) home nvregs)
              (sl-call-site inst))]
    [(sl-call-direct? inst)
     (define dst (sl-call-direct-dst inst))
     (sl-call-direct (and dst (rewrite-operand dst home nvregs))
                     (sl-call-direct-fn-id inst)
                     (rewrite-args (sl-call-direct-args inst) home nvregs)
                     (sl-call-direct-site inst))]
    [(sl-call-with-prompt? inst)
     (define dst (sl-call-with-prompt-dst inst))
     (sl-call-with-prompt (and dst (rewrite-operand dst home nvregs))
                          (rewrite-operand (sl-call-with-prompt-proc inst) home nvregs)
                          (rewrite-operand (sl-call-with-prompt-prompt inst) home nvregs)
                          (sl-call-with-prompt-site inst))]
    [(sl-capture? inst)
     (sl-capture (rewrite-operand (sl-capture-dst inst) home nvregs)
                 (sl-capture-site inst))]
    [(sl-capture-delimited? inst)
     (sl-capture-delimited
      (rewrite-operand (sl-capture-delimited-dst inst) home nvregs)
      (rewrite-operand (sl-capture-delimited-tag inst) home nvregs)
      (sl-capture-delimited-site inst))]
    [(sl-resume? inst)
     (sl-resume (rewrite-operand (sl-resume-cont inst) home nvregs)
                (rewrite-operand (sl-resume-value inst) home nvregs))]
    [(sl-marks-bundle? inst)
     (sl-marks-bundle (rewrite-operand (sl-marks-bundle-dst inst) home nvregs)
                      (rewrite-operand (sl-marks-bundle-tag inst) home nvregs)
                      (sl-marks-bundle-site inst))]
    [else (error 'scheme-assign "not a scheme LIR instruction: ~s" inst)]))

(define (rewrite-term term home nvregs)
  (cond
    [(sl-jump? term) term]
    [(sl-branch? term)
     (sl-branch (sl-branch-op term)
                (rewrite-operand (sl-branch-a term) home nvregs)
                (rewrite-operand (sl-branch-b term) home nvregs)
                (sl-branch-true-label term)
                (sl-branch-false-label term))]
    [(sl-ret? term)
     (define v (sl-ret-value term))
     (sl-ret (and v (rewrite-operand v home nvregs)))]
    [(sl-tailcall? term)
     (sl-tailcall (rewrite-operand (sl-tailcall-callee term) home nvregs)
                  (rewrite-args (sl-tailcall-args term) home nvregs)
                  (sl-tailcall-site term))]
    [(sl-tailcall-direct? term)
     (sl-tailcall-direct (sl-tailcall-direct-fn-id term)
                         (rewrite-args (sl-tailcall-direct-args term) home nvregs)
                         (sl-tailcall-direct-site term))]
    [else (error 'scheme-assign "not a scheme LIR terminator: ~s" term)]))

(define (slot-color-spilled fn alloc nparams)
  (define nvregs (sl-function-nvregs fn))
  (define spilled-mask (allocation-spilled alloc))
  (define graph (allocation-interference alloc))
  (define spilled-ids (bitset-members spilled-mask))
  (define spill-base (+ nparams abi-frame-aux-slot-count))
  (define (spilled-degree v)
    (bitset-count (bitset-intersect (vector-ref graph v) spilled-mask)))
  (define order
    (sort spilled-ids
          (lambda (a b)
            (define da (spilled-degree a))
            (define db (spilled-degree b))
            (if (= da db) (< a b) (> da db)))))
  (define slot-of (make-vector nvregs #f))
  (for ([v (in-list order)])
    (define neighbor-slots
      (for/set ([n (in-list (bitset-members
                             (bitset-intersect (vector-ref graph v)
                                               spilled-mask)))]
                #:when (vector-ref slot-of n))
        (vector-ref slot-of n)))
    (define color
      (for/first ([c (in-naturals)]
                  #:unless (set-member? neighbor-slots (+ spill-base c)))
        c))
    (vector-set! slot-of v (+ spill-base color)))
  (define spill-slot-count
    (for/fold ([m 0]) ([v (in-list spilled-ids)])
      (max m (add1 (- (vector-ref slot-of v) spill-base)))))
  (values slot-of spill-slot-count))

(define (collect-site-map fn liveness colors slot-of nparams spill-slot-count)
  (define blocks (sl-function-blocks fn))
  (define fn-id (sl-function-id fn))
  (define site-map (make-hash))
  (define mark-slot (+ nparams abi-frame-mark-slot-delta))
  (define save-base (+ nparams abi-frame-aux-slot-count spill-slot-count))
  (define max-save-count 0)
  (for ([b (in-vector blocks)] [bi (in-naturals)])
    (define m (vector-length (sl-block-instrs b)))
    (for ([ii (in-range (add1 m))])
      (define info (liveness-item-info liveness bi ii))
      (when (sl-info-safepoint? info)
        (define site (sl-info-site info))
        (unless (and (exact-nonnegative-integer? site))
          (error 'scheme-assign "safepoint item without site id in ~a" fn-id))
        (when (hash-has-key? site-map site)
          (error 'scheme-assign "duplicate safepoint site ~a in ~a" site fn-id))
        ;; Safepoint live-vreg set is defined by liveness (analyzer/liveness
        ;; semantics); assign only maps those vregs to slots/save slots.
        (define live-ids
          (safepoint-live-vregs info
                                (liveness-item-live-out liveness bi ii)))
        (define slot-live
          (for/list ([v (in-list live-ids)]
                     #:when (not (vector-ref colors v)))
            (vector-ref slot-of v)))
        (define reg-live
          (for/list ([v (in-list live-ids)]
                     #:when (vector-ref colors v))
            (cons (vector-ref colors v) v)))
        (define save-pairs
          (for/list ([pv (in-list reg-live)] [rank (in-naturals)])
            (cons (car pv) (+ save-base rank))))
        (set! max-save-count (max max-save-count (length save-pairs)))
        (define live-slots
          (sort (remove-duplicates
                 (append (list mark-slot)
                         slot-live
                         (for/list ([p (in-list save-pairs)]) (cdr p))))
                <))
        (define kind
          (cond
            [(sl-info-capture? info) 'capture]
            [(sl-info-alloc? info) 'alloc]
            [(sl-info-prompt-call? info) 'prompt]
            [(sl-info-call? info) 'call]
            [else (error 'scheme-assign
                         "safepoint item in ~a is neither alloc/call/capture: ~s"
                         fn-id info)]))
        (hash-set! site-map site
                   (sl-site-info site (sl-site-label fn-id site)
                                 live-slots save-pairs kind)))))
  (values site-map max-save-count))

(define (assign-function fn liveness alloc)
  (unless (and (sl-function? fn)
               (liveness-result? liveness)
               (allocation? alloc))
    (error 'scheme-assign "assign-function expects sl-function, liveness, allocation"))
  (define nvregs (sl-function-nvregs fn))
  (define nparams (sl-function-nparams fn))
  (define fn-id (sl-function-id fn))
  (define colors (allocation-colors alloc))
  (unless (= (vector-length colors) nvregs)
    (error 'scheme-assign "allocation color vector length mismatch for ~a" fn-id))
  (define-values (slot-of spill-slot-count)
    (slot-color-spilled fn alloc nparams))
  (define-values (site-map max-save-count)
    (collect-site-map fn liveness colors slot-of nparams spill-slot-count))
  (define home (make-vector nvregs #f))
  (for ([v (in-range nvregs)])
    (define c (vector-ref colors v))
    (if c
        (vector-set! home v (sl-preg c))
        (vector-set! home v (sl-slot (vector-ref slot-of v)))))
  (define slot-count (+ nparams abi-frame-aux-slot-count
                          spill-slot-count max-save-count))
  (define slot-classes (make-vector slot-count 'value))
  (define frame-size (scheme-frame-size-for-slots slot-count))
  (define located-fn
    (sl-function
     fn-id
     nparams
     (sl-function-free-count fn)
     nvregs
     (for/vector ([b (in-vector (sl-function-blocks fn))])
       (sl-block
        (sl-block-label b)
        (for/vector ([inst (in-vector (sl-block-instrs b))])
          (rewrite-instr inst home nvregs))
        (rewrite-term (sl-block-term b) home nvregs)))
     (sl-function-arity-flags fn)
     (sl-function-min-nparams fn)))
  (located-function located-fn home nparams slot-count frame-size
                    slot-classes site-map liveness alloc))

(define (assign-program program liveness-by-id alloc-by-id)
  (define located-fns
    (for/vector ([fn (in-vector (sl-program-functions program))])
      (define id (sl-function-id fn))
      (define lv (hash-ref liveness-by-id id
                           (lambda ()
                             (error 'scheme-assign "missing liveness for ~a" id))))
      (define al (hash-ref alloc-by-id id
                           (lambda ()
                             (error 'scheme-assign "missing allocation for ~a" id))))
      (assign-function fn lv al)))
  (located-program (sl-program-entry-global program)
                   (sl-program-start-fn program)
                   located-fns
                   (sl-program-globals program)
                   (sl-program-constants program)
                   (sl-program-modules program)))
