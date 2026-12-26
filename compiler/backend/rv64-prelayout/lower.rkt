#lang racket/base

;; Post-register-allocation lowering to ordinary riscv-compiler code.
;;
;; Input is relaxed pre-RA code plus an allocation home map:
;;   pvreg -> (home-reg physical-register) | (home-slot frame-offset)
;;
;; Every item lowers to exactly its pre-RA byte size, so label addresses and
;; branch distances are unchanged by register allocation.

(provide lower-code
         lower-item
         check-layout-preserved)

(require "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "../rv64/target.rkt"
         "ir.rkt"
         "layout.rkt")

(define (lower-error fmt . args)
  (apply error 'rv64-prelayout fmt args))

(define (lookup-home pv home-map)
  (define h (hash-ref home-map pv #f))
  (unless h
    (lower-error "virtual register ~s has no allocated home" pv))
  h)

(define (resolve-register pv home-map who)
  (define h (lookup-home pv home-map))
  (cond
    [(home-reg? h) (home-reg-reg h)]
    [(home-slot? h)
     (lower-error "virtual register ~s must be in a register for ~a, got slot ~a"
                  pv who (home-slot-offset h))]
    [else (lower-error "invalid home for ~s: ~s" pv h)]))

(define (check-size! target before after)
  (define expected (pitem-size target before))
  (define actual (item-size target after))
  (unless (equal? expected actual)
    (lower-error "lowered item size mismatch (~a -> ~a): ~s => ~s"
                 expected actual before after)))

(define (lower-item target it home-map [frame-sizes (hash)])
  (define out
    (cond
      [(plabel? it) (cons 'label (plabel-path it))]
      [(palign? it) (list 'align (palign-bytes it))]
      [(ppad? it) (list 'pad (ppad-bytes it))]
      [(pinstr? it)
       (unless (null? (pitem-pvregs it))
         (lower-error "concrete instruction contains logical register: ~s" it))
       (pinstr-item it)]
      [(pframesize? it)
       (define key (pframesize-key it))
       (define reg (pframesize-reg it))
       (unless (symbol? reg)
         (lower-error "frame-size destination must be a physical register: ~s" it))
       (define value
         (hash-ref frame-sizes key
                   (lambda ()
                     (lower-error "no final frame size for function ~s" key))))
       (define out-list (list 'li reg value))
       (unless (= (item-size target out-list) 4)
         (lower-error
          "frame size ~a for ~s does not fit fixed 4-byte load" value key))
       out-list]
      [(phome-load? it)
       (define pv (phome-load-vreg it))
       (define dst (phome-load-reg it))
       (unless (symbol? dst)
         (lower-error "home-load destination must be a physical register: ~s" it))
       (define h (lookup-home pv home-map))
       (cond
         [(home-reg? h) (list 'addi dst (home-reg-reg h) 0)]
         [(home-slot? h)
          (define off (home-slot-offset h))
          (unless (fits-s12? off)
            (lower-error
             "home-load slot offset ~a does not fit signed 12-bit: ~s" off it))
          (list 'ld dst R-sfp off)]
         [else (lower-error "invalid home for ~s: ~s" pv h)])]
      [(phome-store? it)
       (define pv (phome-store-vreg it))
       (define src (phome-store-reg it))
       (unless (symbol? src)
         (lower-error "home-store source must be a physical register: ~s" it))
       (define h (lookup-home pv home-map))
       (cond
         [(home-reg? h) (list 'addi (home-reg-reg h) src 0)]
         [(home-slot? h)
          (define off (home-slot-offset h))
          (unless (fits-s12? off)
            (lower-error
             "home-store slot offset ~a does not fit signed 12-bit: ~s" off it))
          (list 'sd off R-sfp src)]
         [else (lower-error "invalid home for ~s: ~s" pv h)])]
      [(pbranch? it)
       (list (pbranch-cond it) (pcontrol-target-path it)
             (pbranch-rs1 it) (pbranch-rs2 it))]
      [(pbranch-jal? it)
       (list 'branch-jal (pbranch-jal-cond it)
             (pbranch-jal-rs1 it) (pbranch-jal-rs2 it)
             (pcontrol-target-path it))]
      [(pbranch-auipc? it)
       (define scratch
         (resolve-register (pbranch-auipc-scratch it) home-map "branch scratch"))
       (list 'branch-auipc-jalr scratch
             (pbranch-auipc-cond it)
             (pbranch-auipc-rs1 it)
             (pbranch-auipc-rs2 it)
             (pcontrol-target-path it))]
      [(pjal? it)
       (list 'jal (pjal-link it) (pcontrol-target-path it))]
      [(pjump-auipc? it)
       (define base0 (pjump-auipc-base it))
       (define base
         (if (pvreg? base0)
             (resolve-register base0 home-map "jump base")
             base0))
       (list 'jump-auipc-jalr (pjump-auipc-link it)
             base (pcontrol-target-path it))]
      [else (lower-error "unknown pre-RA item: ~s" it)]))
  (check-size! target it out)
  out)

(define (lower-code target code home-map [frame-sizes (hash)])
  (define blocks
    (for/list ([b (in-list (pcode-blocks code))])
      (make-block (pblock-labels b)
                  (for/list ([it (in-list (pblock-items b))])
                    (lower-item target it home-map frame-sizes)))))
  (define falls
    (for/list ([f (in-list (pcode-falls code))])
      (make-fall (pfall-from f) (pfall-to f))))
  (make-code blocks falls))

;; Final safety check: lowered code has exactly the pre-RA label positions.
(define (check-layout-preserved target pre-code lowered-code layout-spec
                                [externs '()]
                                #:data-items [data-items '()])
  (define pre
    (layout-pre-code target pre-code layout-spec externs
                     #:data-items data-items))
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
