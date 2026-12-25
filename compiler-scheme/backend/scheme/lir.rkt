#lang racket/base

;; Scheme LIR (S2, design/scheme-compiler.md §2.2).
;;
;; Scheme values are tagged words.  Before assignment operands are vreg/imm;
;; after assignment vregs are replaced by preg/slot homes.  Instructions and
;; terminators keep the same shape across lowering, optimization, liveness,
;; register allocation, assignment and emission.
;;
;; Function `nparams` is the total ABI parameter slot count including the
;; hidden closure-self slot 0 (so user arity = nparams - 1).

(provide
 ;; operands
 (struct-out sl-vreg)
 (struct-out sl-imm)
 (struct-out sl-preg)
 (struct-out sl-slot)
 (struct-out sl-global-ref)
 (struct-out sl-label)
 sl-operand?
 sl-operand-vreg?
 sl-operand-value?

 ;; instructions
 (struct-out sl-param)
 (struct-out sl-const)
 (struct-out sl-mov)
 (struct-out sl-local-load)
 (struct-out sl-local-store)
 (struct-out sl-free-load)
 (struct-out sl-free-store)
 (struct-out sl-box-alloc)
 (struct-out sl-box-ref)
 (struct-out sl-box-set!)
 (struct-out sl-obj-alloc)
 (struct-out sl-alloc-dyn)
 (struct-out sl-load)
 (struct-out sl-store)
 (struct-out sl-global-load)
 (struct-out sl-global-store)
 (struct-out sl-prim)
 (struct-out sl-closure-alloc)
 (struct-out sl-call)
 (struct-out sl-call-direct)
 (struct-out sl-call-with-prompt)
 (struct-out sl-capture)
 (struct-out sl-capture-delimited)
 (struct-out sl-resume)
 (struct-out sl-marks-bundle)

 ;; terminators
 (struct-out sl-jump)
 (struct-out sl-branch)
 (struct-out sl-ret)
 (struct-out sl-tailcall)
 (struct-out sl-tailcall-direct)

 ;; program / function / block / global / module
 (struct-out sl-program)
 (struct-out sl-function)
 (struct-out sl-block)
 (struct-out sl-global)
 (struct-out sl-module)

 sl-instruction?
 sl-terminator?
 sl-term-succ-labels
 sl-entry-label
 sl-site-label)

;; ---------------------------------------------------------------------------
;; operands

(struct sl-vreg (id) #:transparent)
(struct sl-imm (value) #:transparent)
(struct sl-preg (name) #:transparent)
(struct sl-slot (index) #:transparent)
(struct sl-global-ref (id) #:transparent)
(struct sl-label (name) #:transparent)

(define (sl-operand? x)
  (or (sl-vreg? x) (sl-imm? x) (sl-preg? x)
      (sl-slot? x) (sl-global-ref? x) (sl-label? x)))

(define (sl-operand-vreg? x) (sl-vreg? x))

(define (sl-operand-value? x)
  (or (sl-vreg? x) (sl-preg? x) (sl-slot? x) (sl-imm? x)))

;; ---------------------------------------------------------------------------
;; instructions

(struct sl-param (dst index) #:transparent)
(struct sl-const (dst value) #:transparent)
(struct sl-mov (dst src) #:transparent)
(struct sl-local-load (dst index) #:transparent)
(struct sl-local-store (index src) #:transparent)
(struct sl-free-load (dst self index) #:transparent)
(struct sl-free-store (self index src) #:transparent)
;; Allocations carry a site id (safepoint / code-map site).
(struct sl-box-alloc (dst init site) #:transparent)
(struct sl-box-ref (dst box) #:transparent)
(struct sl-box-set! (box src) #:transparent)
(struct sl-obj-alloc (dst type size site) #:transparent)
;; Runtime-sized heap allocation for vector/utf-string/bytevector.  LEN is a
;; tagged fixnum operand; FILL is the fill value/char/byte.  Emitter computes
;; byte size, allocates at SITE, stores length where needed, and fills data.
(struct sl-alloc-dyn (dst type len fill site) #:transparent)
(struct sl-load (type dst addr offset) #:transparent)
(struct sl-store (type value addr offset) #:transparent)
(struct sl-global-load (dst gid) #:transparent)
(struct sl-global-store (gid src) #:transparent)
;; args is a vector of operands.
(struct sl-prim (op dst args) #:transparent)
;; free-vals is a vector of operands.
(struct sl-closure-alloc (dst fn-id free-vals site) #:transparent)
;; callee is an operand, args vector contains user arguments (not self).
(struct sl-call (dst callee args site) #:transparent)
;; args vector includes hidden self as element 0.
(struct sl-call-direct (dst fn-id args site) #:transparent)
;; Dedicated prompt-barrier call: establishes a barrier frame holding prompt
;; then calls proc (zero user args).
(struct sl-call-with-prompt (dst proc prompt site) #:transparent)
;; Capture an immutable stack snapshot/continuation at a safepoint site.
(struct sl-capture (dst site) #:transparent)
;; Capture a delimited slice above the nearest prompt barrier with TAG.
(struct sl-capture-delimited (dst tag site) #:transparent)
;; Non-returning resume/transfer to a captured continuation.
(struct sl-resume (cont value) #:transparent)
;; Collect all current continuation mark entries down to the nearest prompt
;; barrier whose tag is TAG into an alternating (key value ...) values bundle.
;; Allocates (safepoint) because the entry count is runtime-determined.
(struct sl-marks-bundle (dst tag site) #:transparent)


;; ---------------------------------------------------------------------------
;; terminators

(struct sl-jump (target) #:transparent)
;; If (op a b) jump to true-label else false-label.
(struct sl-branch (op a b true-label false-label) #:transparent)
(struct sl-ret (value) #:transparent)
;; Dynamic tail call: callee operand + user args vector.
(struct sl-tailcall (callee args site) #:transparent)
;; Direct tail call: args vector includes hidden self as element 0.
(struct sl-tailcall-direct (fn-id args site) #:transparent)

(define (sl-instruction? x)
  (or (sl-param? x)
      (sl-const? x)
      (sl-mov? x)
      (sl-local-load? x)
      (sl-local-store? x)
      (sl-free-load? x)
      (sl-free-store? x)
      (sl-box-alloc? x)
      (sl-box-ref? x)
      (sl-box-set!? x)
      (sl-obj-alloc? x)
      (sl-alloc-dyn? x)
      (sl-load? x)
      (sl-store? x)
      (sl-global-load? x)
      (sl-global-store? x)
      (sl-prim? x)
      (sl-closure-alloc? x)
      (sl-call? x)
      (sl-call-direct? x)
      (sl-call-with-prompt? x)
      (sl-capture? x)
      (sl-capture-delimited? x)
      (sl-resume? x)
      (sl-marks-bundle? x)
))

(define (sl-terminator? x)
  (or (sl-jump? x)
      (sl-branch? x)
      (sl-ret? x)
      (sl-tailcall? x)
      (sl-tailcall-direct? x)))

(define (sl-term-succ-labels term)
  (cond
    [(sl-jump? term) (list (sl-jump-target term))]
    [(sl-branch? term)
     (define t (sl-branch-true-label term))
     (define f (sl-branch-false-label term))
     (if (eq? t f) (list t) (list t f))]
    [(or (sl-ret? term)
         (sl-tailcall? term)
         (sl-tailcall-direct? term))
     '()]
    [else (error 'sl-term-succ-labels "not a scheme LIR terminator: ~s" term)]))

;; ---------------------------------------------------------------------------
;; program / function / block / globals / modules

;; constants is a vector reserved for future literal pools (currently empty).
(struct sl-program
  (entry-global start-fn functions globals constants modules)
  #:transparent)

;; nparams includes hidden closure-self at slot 0.  arity-flags=0 means exact
;; arity nparams; 1 means variadic with minimum total nparams in min-nparams and
;; the variadic layout described in backend/scheme/lower.rkt.
(struct sl-function
  (id nparams free-count nvregs blocks arity-flags min-nparams)
  #:transparent)
(struct sl-block (label instrs term) #:transparent)
(struct sl-global (id) #:transparent)
(struct sl-module (path init-fn) #:transparent)

(define (sl-entry-label id)
  (string->symbol (format "sc_entry_~a" id)))

(define (sl-site-label id site)
  (string->symbol (format "sc_site_~a_~a" id site)))
