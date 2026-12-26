#lang racket/base

;; Post-register-allocation lowering to ordinary riscv-compiler code.
;;
;; Input is relaxed pre-RA code plus an allocation home map:
;;   pvreg -> (home-reg physical-register) | (home-slot frame-offset)
;;
;; Every item lowers to exactly its relaxed-pcode byte size, so label addresses
;; and branch distances are unchanged by register allocation.  pframesize has a
;; policy-fixed byte size regardless of the final frame-size value; when a
;; pipeline merges units with different policies, the per-key frame-size item
;; size map is used so pre-RA layout and lowering share one size source.

(provide lower-code
         lower-item
         check-layout-preserved)

(require racket/list
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "target.rkt"
         "frame.rkt"
         "ir.rkt"
         "layout.rkt")

(define (lower-error fmt . args)
  (apply error 'rv64-backend fmt args))

(define (lookup-home pv home-map)
  (define h (hash-ref home-map pv #f))
  (unless h
    (lower-error "virtual register ~s has no allocated home" pv))
  h)

(define (resolve-register pv home-map who)
  (unless (pvreg? pv)
    (lower-error "~a must be a pvreg, got ~s" who pv))
  (define h (lookup-home pv home-map))
  (cond
    [(home-reg? h) (home-reg-reg h)]
    [(home-slot? h)
     (lower-error "virtual register ~s must be in a register for ~a, got slot ~a"
                  pv who (home-slot-offset h))]
    [else (lower-error "invalid home for ~s: ~s" pv h)]))

(define (resolve-slot pv home-map who)
  (unless (pvreg? pv)
    (lower-error "~a must be a pvreg, got ~s" who pv))
  (define h (lookup-home pv home-map))
  (cond
    [(home-slot? h) (home-slot-offset h)]
    [(home-reg? h)
     (lower-error "virtual register ~s must have a slot home for ~a, got register ~a"
                  pv who (home-reg-reg h))]
    [else (lower-error "invalid home for ~s: ~s" pv h)]))

(define (check-slot-offset! policy off what)
  (define max-off (frame-policy-home-slot-max-offset policy))
  (unless (and (<= 0 off max-off) (fits-s12? off))
    (lower-error
     "~a slot offset ~a does not fit signed 12-bit policy range 0..~a"
     what off max-off)))

(define (total-item-size target items)
  (for/fold ([total 0]) ([x (in-list items)])
    (define sz (item-size target x))
    (and total sz (+ total sz))))

(define (check-size! target before items expected-size)
  (define actual (total-item-size target items))
  (unless (equal? expected-size actual)
    (lower-error "lowered item size mismatch (~a -> ~a): ~s => ~s"
                 expected-size actual before items)))

(define (frame-size-item-size-for it policy fs-map)
  (cond
    [(not (pframesize? it)) (frame-policy-frame-size-item-size policy)]
    [fs-map
     (hash-ref fs-map (pframesize-key it)
               (lambda ()
                 (lower-error
                  "no end-of-pipeline frame-size item size for function ~s"
                  (pframesize-key it))))]
    [else (frame-policy-frame-size-item-size policy)]))

(define (lower-pframesize target it frame-sizes fixed-size)
  (define key (pframesize-key it))
  (define reg (pframesize-reg it))
  (unless (symbol? reg)
    (lower-error "frame-size destination must be a physical register: ~s" it))
  (define value
    (hash-ref frame-sizes key
              (lambda ()
                (lower-error "no final frame size for function ~s" key))))
  (define li-item (list 'li reg value))
  (define li-size
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (lower-error "cannot encode frame size ~a for ~s: ~a"
                                    value key (exn-message e)))])
      (item-size target li-item)))
  (unless (exact-nonnegative-integer? li-size)
    (lower-error "cannot determine size of frame-size load for ~s: ~s"
                 key li-item))
  (when (> li-size fixed-size)
    (lower-error "frame size ~a for ~s needs ~a bytes, policy permits ~a"
                 value key li-size fixed-size))
  (define padding (- fixed-size li-size))
  (if (zero? padding)
      (list li-item)
      (list li-item (list 'pad padding))))

(define (lower-item target it home-map [frame-sizes (hash)]
                     [policy default-frame-policy]
                     #:frame-size-item-size-by-key [fs-map #f])
  (define item-size-limit (frame-size-item-size-for it policy fs-map))
  (define expected-size (pitem-size target it item-size-limit))
  (define out
    (cond
      [(plabel? it) (list (cons 'label (plabel-path it)))]
      [(palign? it) (list (list 'align (palign-bytes it)))]
      [(ppad? it) (list (list 'pad (ppad-bytes it)))]
      [(psafepoint? it) (list (list 'pad 0))]
      [(pinstr? it)
       (unless (null? (pitem-pvregs it))
         (lower-error "concrete instruction contains logical register: ~s" it))
       (list (pinstr-item it))]
      [(pframesize? it)
       (lower-pframesize target it frame-sizes item-size-limit)]
      [(phome-load? it)
       (define pv (phome-load-vreg it))
       (define dst (phome-load-reg it))
       (unless (symbol? dst)
         (lower-error "home-load destination must be a physical register: ~s" it))
       (define h (lookup-home pv home-map))
       (cond
         [(home-reg? h) (list (list 'addi dst (home-reg-reg h) 0))]
         [(home-slot? h)
          (define off (home-slot-offset h))
          (check-slot-offset! policy off "home-load")
          (list (list 'ld dst R-sfp off))]
         [else (lower-error "invalid home for ~s: ~s" pv h)])]
      [(phome-store? it)
       (define pv (phome-store-vreg it))
       (define src (phome-store-reg it))
       (unless (symbol? src)
         (lower-error "home-store source must be a physical register: ~s" it))
       (define h (lookup-home pv home-map))
       (cond
         [(home-reg? h) (list (list 'addi (home-reg-reg h) src 0))]
         [(home-slot? h)
          (define off (home-slot-offset h))
          (check-slot-offset! policy off "home-store")
          (list (list 'sd off R-sfp src))]
         [else (lower-error "invalid home for ~s: ~s" pv h)])]
      [(phome-addr? it)
       (define pv (phome-addr-vreg it))
       (define dst (phome-addr-reg it))
       (unless (symbol? dst)
         (lower-error "home-addr destination must be a physical register: ~s" it))
       (define off (resolve-slot pv home-map "home-addr"))
       (check-slot-offset! policy off "home-addr")
       (list (list 'addi dst R-sfp off))]
      [(pbranch? it)
       (list (list (pbranch-cond it) (pcontrol-target-path it)
                   (pbranch-rs1 it) (pbranch-rs2 it)))]
      [(pbranch-jal? it)
       (list (list 'branch-jal (pbranch-jal-cond it)
                   (pbranch-jal-rs1 it) (pbranch-jal-rs2 it)
                   (pcontrol-target-path it)))]
      [(pbranch-auipc? it)
       (define scratch
         (resolve-register (pbranch-auipc-scratch it) home-map "branch scratch"))
       (list (list 'branch-auipc-jalr scratch
                   (pbranch-auipc-cond it)
                   (pbranch-auipc-rs1 it)
                   (pbranch-auipc-rs2 it)
                   (pcontrol-target-path it)))]
      [(pjump? it)
       (list (list 'jal R-zero (pcontrol-target-path it)))]
      [(pjump-auipc? it)
       (define base
         (resolve-register (pjump-auipc-base it) home-map "jump base"))
       (list (list 'jump-auipc-jalr R-zero base (pcontrol-target-path it)))]
      [(pjump-indirect? it)
       (define reg (pjump-indirect-reg it))
       (unless (symbol? reg)
         (lower-error "indirect jump register must be physical: ~s" it))
       (list (list 'jalr R-zero reg 0))]
      [(pcall? it)
       (list (list 'jal R-zero (pcontrol-target-path it)))]
      [(pcall-auipc? it)
       (define base
         (resolve-register (pcall-auipc-base it) home-map "call jump base"))
       (list (list 'jump-auipc-jalr R-zero base (pcontrol-target-path it)))]
      [(pcall-indirect? it)
       (define reg (pcall-indirect-reg it))
       (unless (symbol? reg)
         (lower-error "indirect call register must be physical: ~s" it))
       (list (list 'jalr R-zero reg 0))]
      [else (lower-error "unknown pre-RA item: ~s" it)]))
  (check-size! target it out expected-size)
  out)

(define (lower-code target code home-map [frame-sizes (hash)]
                    [policy default-frame-policy]
                    #:frame-size-item-size-by-key [fs-map #f])
  (define blocks
    (for/list ([b (in-list (pcode-blocks code))])
      (make-block (pblock-labels b)
                  (append*
                   (for/list ([it (in-list (pblock-items b))])
                     (lower-item target it home-map frame-sizes policy
                                 #:frame-size-item-size-by-key fs-map))))))
  (define falls
    (for/list ([f (in-list (pcode-falls code))])
      (make-fall (pfall-from f) (pfall-to f))))
  (make-code blocks falls))

;; Final safety check: lowered code has exactly the pre-RA label positions.
(define (check-layout-preserved target pre-code lowered-code layout-spec
                                [externs '()]
                                #:data-items [data-items '()]
                                #:frame-size-item-size [frame-size-item-size 8])
  (define pre
    (layout-pre-code target pre-code layout-spec externs
                     #:data-items data-items
                     #:frame-size-item-size frame-size-item-size))
  (define pre-pos (layout-result-label-addresses pre))
  (define post-pos
    (layout-external-positions target lowered-code layout-spec externs
                               #:data-items data-items))
  (unless (= (hash-count pre-pos) (hash-count post-pos))
    (lower-error "layout label count changed after lowering"))
  (for ([(k addr) (in-hash pre-pos)])
    (define addr* (hash-ref post-pos k #f))
    (unless (equal? addr addr*)
      (lower-error "label ~s moved after lowering: ~a -> ~s" k addr addr*)))
  (void))
