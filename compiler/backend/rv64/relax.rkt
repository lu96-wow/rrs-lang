#lang racket/base

;; Control-transfer relaxation before register allocation.
;;
;; Input is typed pre-RA code whose items all have fixed sizes.  Layout is
;; exact, so relaxation simply promotes control forms until they fit:
;;
;;   B ±4 KiB -> branch-jal ±1 MiB -> branch-auipc-jalr ±2 GiB
;;   pjump ±1 MiB -> pjump-auipc ±2 GiB
;;   pcall ±1 MiB -> pcall-auipc ±2 GiB
;;
;; A long form that needs an address/scratch register receives a fresh logical
;; register (pvreg).  It is intentionally not a reserved physical register: the
;; post-layout register allocator colors it as an ordinary short-lived vreg and
;; handles pressure by spilling other values if needed.  Calls preserve their
;; explicit return-continuation label across promotion.

(provide relax-code
         (struct-out scratch-site))

(require "target.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "ir.rkt"
         "layout.rkt")

(define (relax-error fmt . args)
  (apply error 'rv64-backend fmt args))

;; Enclosing location of a long-branch scratch request, so a backend factory
;; can bind the new pvreg to the owning function/instruction.
(struct scratch-site (block-index item-index control) #:transparent)

(define branch-jump-offset 4) ; inverse branch skips a 4-byte jump instruction

(define (control-fits? level d word-size)
  (case level
    [(b) (fits-branch? d)]
    [(branch-jal) (fits-jal? (- d branch-jump-offset))]
    [(branch-auipc) (fits-auipc-pair? (- d branch-jump-offset) word-size)]
    [(jump) (fits-jal? d)]
    [(jump-auipc) (fits-auipc-pair? d word-size)]
    [(call-jal) (fits-jal? d)]
    [(call-auipc) (fits-auipc-pair? d word-size)]
    [else #f]))

;; Promote one level.  Only called when the current form does not fit.
(define (promote-control it site d make-scratch!)
  (define level (pcontrol-level it))
  (define (new-scratch) (make-scratch! site))
  (case level
    [(b)
     (pbranch-jal (pbranch-cond it) (pbranch-rs1 it)
                  (pbranch-rs2 it) (pcontrol-target-path it))]
    [(branch-jal)
     (pbranch-auipc (new-scratch)
                    (pbranch-jal-cond it)
                    (pbranch-jal-rs1 it)
                    (pbranch-jal-rs2 it)
                    (pcontrol-target-path it))]
    [(jump)
     (pjump-auipc (new-scratch) (pcontrol-target-path it))]
    [(call-jal)
     (define cont (pcontinuation-path it))
     (unless cont
       (relax-error "call item has no return continuation label: ~s" it))
     (pcall-auipc (new-scratch) (pcontrol-target-path it) cont)]
    [(branch-auipc jump-auipc call-auipc)
     (relax-error
      "control transfer out of ±2 GiB range: ~s offset ~a" it d)]))

(define (fresh-scratch-factory code)
  (define ids (for/fold ([m -1]) ([pv (in-list (pcode-pvregs code))])
                (if (exact-integer? (pvreg-id pv))
                    (max m (pvreg-id pv))
                    m)))
  (define next-id (add1 ids))
  (lambda (_site)
    (define id next-id)
    (set! next-id (add1 next-id))
    (pvreg id)))

(define (rewrite-item it here addresses word-size block-idx item-idx
                      make-scratch!)
  (if (not (pcontrol? it))
      (values it #f)
      (let* ([target (pcontrol-target-path it)]
             [addr (hash-ref addresses target #f)]
             [level (pcontrol-level it)]
             [d (and addr (- addr here))])
        (cond
          ;; A control target not defined in this code unit (another artifact
          ;; merged later, e.g. scheme <-> srt) has no local layout address.
          ;; Conservatively promote it to the widest form now; its final
          ;; ±2 GiB distance is checked by the external encoder after merge.
          [(not addr)
           (if (memq level '(branch-auipc jump-auipc call-auipc))
               (values it #f)
               (let ([site (scratch-site block-idx item-idx it)])
                 (values (promote-control it site 0 make-scratch!) #t)))]
          [(control-fits? level d word-size) (values it #f)]
          [else
           (define site (scratch-site block-idx item-idx it))
           (values (promote-control it site d make-scratch!) #t)]))))

(define (relax-code target code data-items layout-spec
                    [externs '()]
                    #:make-scratch [make-scratch #f]
                    #:frame-size-item-size [frame-size-item-size 8])
  (define word-size (target-xlen target))
  (define scratch-factory
    (or make-scratch (fresh-scratch-factory code)))
  (let loop ([code code])
    (define lay (layout-pre-code target code layout-spec externs
                                 #:data-items data-items
                                 #:frame-size-item-size frame-size-item-size))
    (define addresses (layout-result-label-addresses lay))
    (define changed? #f)
    (define new-blocks
      (for/list ([b (in-list (pcode-blocks code))] [bi (in-naturals)])
        (define items
          (for/list ([it (in-list (pblock-items b))] [ii (in-naturals)])
            (define here (layout-item-address lay bi ii))
            (define-values (new-it ch?)
              (rewrite-item it here addresses word-size bi ii scratch-factory))
            (when ch? (set! changed? #t))
            new-it))
        (pblock (pblock-labels b) items)))
    (define code* (pcode new-blocks (pcode-falls code)))
    (if changed? (loop code*) code*)))
