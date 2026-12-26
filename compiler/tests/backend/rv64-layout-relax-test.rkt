#lang racket/base

;; Pre-register-allocation RV64 layout/relaxation tests.
;;
;; Contract under test:
;;   - typed pre-RA items have fixed sizes, so layout runs before RA;
;;   - long branches carry logical pvreg scratch operands, not physical regs;
;;   - lowering with different RA homes (register vs slot) preserves layout.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../backend/rv64/main.rkt"
         "../../backend/rv64/target.rkt"
         "../../backend/rv64/asm.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(define target target-rv64-base)
(define pv0 (pvreg 0))

(define (make-layout-spec [anchor 'entry])
  `((origin 0)
    (segments
     (segment (name c) (kind code) (start 0) (end #x100000000) (align 16)))
    (place c ,anchor)))

(define (make-code blocks)
  (pcode blocks '()))

(define (relax-pcode code [make-scratch #f] [externs '()])
  (if make-scratch
      (relax-code target code '() (make-layout-spec) externs
                  #:make-scratch make-scratch)
      (relax-code target code '() (make-layout-spec) externs)))

(define (all-pitems code)
  (append*
   (for/list ([b (in-list (pcode-blocks code))])
     (for/list ([it (in-list (pblock-items b))]) it))))

(define (all-external-items code)
  (append*
   (for/list ([b (in-list (code-blocks code))])
     (for/list ([it (in-list (block-items b))]) it))))

(define (find-pitem code pred)
  (for/first ([it (in-list (all-pitems code))] #:when (pred it)) it))

(define (find-external code pred)
  (for/first ([it (in-list (all-external-items code))] #:when (pred it)) it))

(define (check-standard-code code [anchor 'entry])
  (define measured (layout-program target code '() (make-layout-spec anchor)))
  (define checked (check-layout target measured))
  (check-equal? (layout-problems checked) '()))

(define (lower-and-check! pre-code home-map [anchor 'entry])
  (define lowered (lower-code target pre-code home-map))
  (check-layout-preserved target pre-code lowered (make-layout-spec anchor) '())
  (check-standard-code lowered anchor)
  lowered)

;; ---------------------------------------------------------------------------
;; layout is fixed before RA; lowering preserves it for reg or slot homes

(define relaxed-home
  (relax-pcode
   (make-code
    (list
     (pblock (list '(entry))
             (list (phome-load pv0 'x5)
                   (phome-store pv0 'x5)
                   (pinstr '(addi x5 x5 1))
                   (pbranch 'beq 'x5 'x6 '(end))
                   (plabel '(mid))
                   (ppad 5000)))
     (pblock (list '(end)) '())))))

(define lowered-reg
  (lower-and-check! relaxed-home (hash pv0 (home-reg 'x10))))
(define lowered-slot
  (lower-and-check! relaxed-home (hash pv0 (home-slot 16))))

(check-equal? (find-pitem relaxed-home pbranch-jal?)
              (pbranch-jal 'beq 'x5 'x6 '(end)))
(check-equal? (layout-result-label-addresses
               (layout-pre-code target relaxed-home (make-layout-spec)))
              (layout-external-positions target lowered-reg (make-layout-spec)))
(check-equal? (layout-result-label-addresses
               (layout-pre-code target relaxed-home (make-layout-spec)))
              (layout-external-positions target lowered-slot (make-layout-spec)))
(check-true (and (find-external lowered-reg
                                (lambda (it) (equal? it '(addi x5 x10 0))))
                 #t))
(check-true (and (find-external lowered-slot
                                (lambda (it) (equal? it (list 'ld 'x5 R-sfp 16))))
                 #t))
(check-true (and (find-external lowered-slot
                                (lambda (it) (equal? it (list 'sd 16 R-sfp 'x5))))
                 #t))
(check-true (and (find-external lowered-slot
                                (lambda (it) (equal? it '(addi x5 x5 1))))
                 #t))

;; ---------------------------------------------------------------------------
;; long conditional branch: scratch is a fresh logical vreg

(define far-cond-code
  (make-code
   (list (pblock (list '(entry))
                 (list (pbranch 'beq 'x5 'x6 '(end))
                       (ppad 2000000)))
         (pblock (list '(end)) '()))))
(define far-cond-code/relaxed (relax-pcode far-cond-code))
(define far-cond (find-pitem far-cond-code/relaxed pbranch-auipc?))
(check-true (and far-cond #t))
(check-true (pvreg? (pbranch-auipc-scratch far-cond)))
(check-equal? (pbranch-auipc-cond far-cond) 'beq)
(check-equal? (pbranch-auipc-rs1 far-cond) 'x5)
(check-equal? (pbranch-auipc-rs2 far-cond) 'x6)
(check-equal? (pbranch-auipc-target far-cond) '(end))

(define cond-scratch (pbranch-auipc-scratch far-cond))
(define lowered-far-cond
  (lower-and-check! far-cond-code/relaxed
                    (hash cond-scratch (home-reg 'x12))))
(check-equal? (find-external lowered-far-cond
                             (lambda (it)
                               (and (pair? it)
                                    (eq? (car it) 'branch-auipc-jalr))))
              '(branch-auipc-jalr x12 beq x5 x6 (end)))

(check-exn #rx"must be in a register"
           (lambda ()
             (lower-code target far-cond-code/relaxed
                         (hash cond-scratch (home-slot 24)))))

;; ---------------------------------------------------------------------------
;; far unconditional jump always materializes a pvreg base scratch

(define far-jump-code
  (make-code
   (list (pblock (list '(entry))
                 (list (pjump '(end))
                       (ppad 2000000)))
         (pblock (list '(end)) '()))))
(define far-jump-code/relaxed (relax-pcode far-jump-code))
(define far-jump (find-pitem far-jump-code/relaxed pjump-auipc?))
(check-true (and far-jump #t))
(check-true (pvreg? (pjump-auipc-base far-jump)))
(define jump-scratch (pjump-auipc-base far-jump))
(define lowered-far-jump
  (lower-and-check! far-jump-code/relaxed
                    (hash jump-scratch (home-reg 'x13))))
(check-equal? (find-external lowered-far-jump
                             (lambda (it)
                               (and (pair? it)
                                    (eq? (car it) 'jump-auipc-jalr))))
              '(jump-auipc-jalr zero x13 (end)))

;; ---------------------------------------------------------------------------
;; call-like pcall keeps a return continuation but still relaxes with a scratch

(define far-pcall-code
  (make-code
   (list (pblock (list '(entry))
                 (list (pcall '(callee) '(after))
                       (ppad 2000000)))
         (pblock (list '(callee))
                 (list (pcall-indirect 'x5 '(after))))
         (pblock (list '(after))
                 (list (ppad 4))))))
(define far-pcall-code/relaxed (relax-pcode far-pcall-code))
(define far-pcall (find-pitem far-pcall-code/relaxed pcall-auipc?))
(check-true (and far-pcall #t))
(check-equal? (pcall-auipc-cont far-pcall) '(after))
(define pcall-scratch (pcall-auipc-base far-pcall))
(check-true (pvreg? pcall-scratch))
(define lowered-far-pcall
  (lower-and-check! far-pcall-code/relaxed
                    (hash pcall-scratch (home-reg 'x13))))
(check-equal? (find-external lowered-far-pcall
                             (lambda (it)
                               (and (pair? it)
                                    (eq? (car it) 'jump-auipc-jalr))))
              '(jump-auipc-jalr zero x13 (callee)))
(check-equal? (find-external lowered-far-pcall
                             (lambda (it)
                               (and (pair? it)
                                    (eq? (car it) 'jalr))))
              '(jalr zero x5 0))

;; ---------------------------------------------------------------------------
;; each long site gets its own short-lived scratch vreg

(define two-far-code
  (make-code
   (list (pblock (list '(entry)) (list (pbranch 'beq 'x5 'x6 '(a))))
         (pblock '() (list (pbranch 'beq 'x5 'x6 '(b))))
         (pblock '() (list (ppad 2000000)))
         (pblock (list '(a) '(b)) '()))))
(define two-far-code/relaxed (relax-pcode two-far-code))
(define far-branches
  (for/list ([it (in-list (all-pitems two-far-code/relaxed))]
             #:when (pbranch-auipc? it))
    it))
(check-equal? (length far-branches) 2)
(define scratches (map pbranch-auipc-scratch far-branches))
(check-equal? (length (remove-duplicates scratches)) 2)
(check-true (andmap pvreg? scratches))
(define two-homes
  (for/hash ([pv (in-list scratches)] [r (in-list '(x12 x13))])
    (values pv (home-reg r))))
(void (lower-and-check! two-far-code/relaxed two-homes))

;; ---------------------------------------------------------------------------
;; custom scratch factory receives the owning site

(define sites '())
(define custom-ids
  (let ([n 100])
    (lambda (site)
      (set! sites (cons site sites))
      (define id n)
      (set! n (add1 n))
      (pvreg id))))
(define custom-code
  (relax-pcode
   (make-code
    (list (pblock (list '(entry))
                  (list (pbranch 'beq 'x5 'x6 '(end))
                        (ppad 2000000)))
          (pblock (list '(end)) '())))
   custom-ids))
(define custom-far (find-pitem custom-code pbranch-auipc?))
(check-equal? (pbranch-auipc-scratch custom-far) (pvreg 100))
(check-equal? (length sites) 1)
(check-equal? (scratch-site-block-index (car sites)) 0)
(check-equal? (scratch-site-item-index (car sites)) 0)
(check-equal? (pcontrol-target-path (scratch-site-control (car sites))) '(end))

;; ---------------------------------------------------------------------------
;; align items converge under pre-RA layout

(define align-code
  (make-code
   (list (pblock (list '(entry))
                 (list (pbranch 'beq 'x5 'x6 '(end))
                       (palign 16)
                       (ppad 5000)))
         (pblock (list '(end)) '()))))
(define align-code/relaxed (relax-pcode align-code))
(check-equal? (find-pitem align-code/relaxed pbranch-jal?)
              (pbranch-jal 'beq 'x5 'x6 '(end)))
(void (lower-and-check! align-code/relaxed (hash)))

;; ---------------------------------------------------------------------------
;; beyond ±2 GiB is a hard error

(check-exn #rx"2 GiB"
           (lambda ()
             (relax-pcode
              (make-code
               (list (pblock (list '(entry))
                             (list (pbranch 'beq 'x5 'x6 '(end))
                                   (ppad 2200000000)))
                     (pblock (list '(end)) '()))))))
(check-exn #rx"2 GiB"
           (lambda ()
             (relax-pcode
              (make-code
               (list (pblock (list '(entry))
                             (list (pjump '(end))
                                   (ppad 2200000000)))
                     (pblock (list '(end)) '()))))))

;; ---------------------------------------------------------------------------
;; shared pipeline honors per-unit frame-size item policies
(define (test-policy name size)
  (make-frame-policy #:name name
                     #:frame-alignment 16
                     #:header-bytes 16
                     #:return-offset 0
                     #:parent-offset 8
                     #:param-start-offset 16
                     #:frame-size-item-size size))
(define (test-plan key size)
  (make-frame-layout-plan
   #:function-key key
   #:frame-policy (test-policy (list 'policy key) size)
   #:original-frame-layout (list 'test-layout key)
   #:original-slot-count 0
   #:original-frame-bytes 16
   #:home-area-start-offset 16
   #:fn-key key
   #:pvreg-namespace 'test))
(define unit-a
  (pcode-unit 'function 'a
              (pcode (list (pblock (list '(a))
                                   (list (pframesize 'fa 'x5))))
                     '())
              (test-plan 'fa 4) 'fa))
(define unit-b
  (pcode-unit 'function 'b
              (pcode (list (pblock (list '(b))
                                   (list (pframesize 'fb 'x5))))
                     '())
              (test-plan 'fb 8) 'fb))
(define mixed-pipeline
  (run-pcode-pipeline target (list unit-a unit-b)
                      (make-layout-spec 'a) '()))
(define mixed-blocks (code-blocks (pcode-pipeline-result-lowered mixed-pipeline)))
(define (block-bytes b)
  (for/sum ([it (in-list (block-items b))]) (item-size target it)))
(check-equal? (block-bytes (list-ref mixed-blocks 0)) 4)
(check-equal? (block-bytes (list-ref mixed-blocks 1)) 8)

;; ---------------------------------------------------------------------------
;; external targets resolve through externs rows

(define external-code
  (make-code
   (list (pblock (list '(entry))
                 (list (pbranch 'beq 'x5 'x6 '(far)))))))
(define external-code/relaxed
  (relax-pcode external-code #f '((symbol (far) 2000000))))
(define external-branch (find-pitem external-code/relaxed pbranch-auipc?))
(check-true (and external-branch #t))
(check-true (pvreg? (pbranch-auipc-scratch external-branch)))
(define external-scratch (pbranch-auipc-scratch external-branch))
(define lowered-external
  (lower-code target external-code/relaxed
              (hash external-scratch (home-reg 'x14))))
(check-equal? (find-external lowered-external
                             (lambda (it)
                               (and (pair? it)
                                    (eq? (car it) 'branch-auipc-jalr))))
              '(branch-auipc-jalr x14 beq x5 x6 (far)))

;; ---------------------------------------------------------------------------
;; pframesize lowers to a policy-fixed size (default 8 bytes)

(define framesize-code
  (make-code
   (list (pblock (list '(entry))
                 (list (pframesize 'fn 'x5)
                       (plabel '(after))
                       (ppad 4))))))
(define framesize-lowered
  (lower-code target (relax-pcode framesize-code)
              (hash) (hash 'fn 65536)))
(check-equal? (pitem-size target (pframesize 'fn 'x5)) 8)
(define framesize-items
  (for/list ([b (in-list (code-blocks framesize-lowered))])
    (for/list ([it (in-list (block-items b))]) it)))
(define fs-prefix
  (take (append* framesize-items) 2))
(check-equal? (for/sum ([it (in-list fs-prefix)]) (item-size target it)) 8)
(check-equal? (layout-external-positions target framesize-lowered (make-layout-spec))
              (layout-result-label-addresses
               (layout-pre-code target (relax-pcode framesize-code)
                                (make-layout-spec))))
(check-exn #rx"no final frame size"
           (lambda ()
             (lower-code target (relax-pcode framesize-code) (hash) (hash))))
(check-exn #rx"policy permits"
           (lambda ()
             (lower-code target
                         (make-code
                          (list (pblock (list '(entry))
                                        (list (pframesize 'fn 'x5)))))
                         (hash) (hash 'fn 99999)
                         (make-frame-policy
                          #:name 'four
                          #:frame-alignment 16
                          #:header-bytes 16
                          #:return-offset 0
                          #:parent-offset 8
                          #:param-start-offset 16
                          #:frame-size-item-size 4))))

;; ---------------------------------------------------------------------------
;; diagnostics

(check-exn #rx"no allocated home"
           (lambda ()
             (lower-code target relaxed-home (hash))))
(check-exn #rx"does not fit signed 12-bit"
           (lambda ()
             (lower-code target relaxed-home (hash pv0 (home-slot 4096)))))
(check-exn #rx"concrete instruction contains logical register"
           (lambda ()
             (lower-code target
                         (make-code
                          (list (pblock (list '(entry))
                                        (list (pinstr (list pv0))))))
                         (hash))))

(printf "tests/backend/rv64-layout-relax: ok\n")
