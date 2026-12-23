#lang racket/base

;; Single instruction analyzer for the rt LIR.
;;
;; Every pass (optimizer, liveness, interference, allocation, assignment,
;; emission) consumes the same inst-info record instead of re-deriving
;; uses/defs/effects/clobbers per instruction.  Inline asm is analyzed through
;; asm-analysis.rkt and folded into the same record.

(provide (struct-out inst-info)
         analyze-instr
         analyze-term
         analyze-item
         info-pure?
         info-barrier?
         info-reads-memory?
         info-writes-memory?
         info-clobbers-all?
         info-call?
         info-asm?
         info-uses-set
         info-defs-set
         info-all-vregs-set)

(require racket/list
         racket/set
         "ir.rkt"
         "asm-analysis.rkt")

;; uses/defs/all-vregs are sorted lists of dense vreg ids.
;; fixed-map is hash vreg-id -> canonical physical register symbol.
;; precolored is a list of physical register symbols.
;; clobbers is 'all or a list of physical register symbols.
;; effects is a sorted list of effect symbols; pure instructions use '(pure).
(struct inst-info
  (uses defs all-vregs clique? fixed-map precolored clobbers effects)
  #:transparent)

(define empty-fixed-map (hash))

(define (sorted-unique xs)
  (sort (remove-duplicates xs) <))

(define (operand-vreg-id* o)
  (cond
    [(vreg? o) (vreg-id o)]
    [(or (imm? o) (preg? o) (slot? o) (global? o) (label? o)) #f]
    [else (error 'analyzer "invalid operand: ~s" o)]))

(define (operand-vreg-ids os)
  (for/list ([o (in-list os)] #:when (vreg? o))
    (vreg-id o)))

(define (make-info uses defs
                   #:all-vregs [all-vregs #f]
                   #:clique? [clique? #f]
                   #:fixed-map [fixed-map empty-fixed-map]
                   #:precolored [precolored '()]
                   #:clobbers [clobbers '()]
                   #:effects [effects '(pure)])
  (define u (sorted-unique uses))
  (define d (sorted-unique defs))
  (define a (if all-vregs
                (sorted-unique all-vregs)
                (sorted-unique (append u d))))
  (inst-info u d a clique? fixed-map precolored clobbers effects))

(define (dst-vreg-id dst)
  (and dst (operand-vreg-id* dst)))

(define (analyze-instr inst)
  (cond
    [(lir-param? inst)
     (make-info '() (let ([d (dst-vreg-id (lir-param-dst inst))])
                      (if d (list d) '())))]
    [(lir-const? inst)
     (make-info '() (let ([d (dst-vreg-id (lir-const-dst inst))])
                      (if d (list d) '())))]
    [(lir-mov? inst)
     (define d (dst-vreg-id (lir-mov-dst inst)))
     (define u (operand-vreg-id* (lir-mov-src inst)))
     (make-info (if u (list u) '()) (if d (list d) '()))]
    [(lir-unop? inst)
     (define d (dst-vreg-id (lir-unop-dst inst)))
     (define u (operand-vreg-id* (lir-unop-src inst)))
     (make-info (if u (list u) '()) (if d (list d) '()))]
    [(lir-binop? inst)
     (define d (dst-vreg-id (lir-binop-dst inst)))
     (define ua (operand-vreg-id* (lir-binop-a inst)))
     (define ub (operand-vreg-id* (lir-binop-b inst)))
     (make-info (filter values (list ua ub))
                (if d (list d) '()))]
    [(lir-load? inst)
     (define d (dst-vreg-id (lir-load-dst inst)))
     (define u (operand-vreg-id* (lir-load-addr inst)))
     (make-info (if u (list u) '()) (if d (list d) '())
                #:effects '(reads-memory))]
    [(lir-store? inst)
     (define uv (operand-vreg-id* (lir-store-value inst)))
     (define ua (operand-vreg-id* (lir-store-addr inst)))
     (make-info (filter values (list uv ua)) '()
                #:effects '(writes-memory))]
    [(lir-addr-of? inst)
     (define d (dst-vreg-id (lir-addr-of-dst inst)))
     (define t (lir-addr-of-target inst))
     (define u (and (vreg? t) (vreg-id t)))
     (make-info (if u (list u) '()) (if d (list d) '()))]
    [(lir-global-load? inst)
     (define d (dst-vreg-id (lir-global-load-dst inst)))
     (make-info '() (if d (list d) '())
                #:effects '(reads-memory))]
    [(lir-global-store? inst)
     (define u (operand-vreg-id* (lir-global-store-src inst)))
     (make-info (if u (list u) '()) '()
                #:effects '(writes-memory))]
    [(lir-call? inst)
     (define d (dst-vreg-id (lir-call-dst inst)))
     (define args (lir-call-args inst))
     (unless (vector? args)
       (error 'analyzer "lir-call args must be a vector"))
     (make-info (operand-vreg-ids (vector->list args))
                (if d (list d) '())
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory))]
    [(lir-asm? inst)
     (define facts (analyze-asm-desc (lir-asm-desc inst)))
     (make-info (asm-facts-uses facts)
                (asm-facts-defs facts)
                #:all-vregs (asm-facts-all-vregs facts)
                #:clique? #t
                #:fixed-map (asm-facts-fixed-map facts)
                #:precolored (asm-facts-precolored facts)
                #:clobbers (asm-facts-clobbers facts)
                #:effects (asm-facts-effects facts))]
    [else
     (error 'analyzer "not a LIR instruction: ~s" inst)]))

(define (analyze-term term)
  (cond
    [(lir-jump? term)
     (make-info '() '())]
    [(lir-branch? term)
     (define ua (operand-vreg-id* (lir-branch-a term)))
     (define ub (operand-vreg-id* (lir-branch-b term)))
     (make-info (filter values (list ua ub)) '())]
    [(lir-ret? term)
     (define u (and (lir-ret-value term)
                    (operand-vreg-id* (lir-ret-value term))))
     (make-info (if u (list u) '()) '())]
    [(lir-tailcall? term)
     (define args (lir-tailcall-args term))
     (unless (vector? args)
       (error 'analyzer "lir-tailcall args must be a vector"))
     (make-info (operand-vreg-ids (vector->list args)) '()
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory))]
    [else
     (error 'analyzer "not a LIR terminator: ~s" term)]))

(define (analyze-item item)
  (cond
    [(lir-instruction? item) (analyze-instr item)]
    [(lir-terminator? item) (analyze-term item)]
    [else (error 'analyzer "not a LIR instruction/terminator: ~s" item)]))

;; ---------------------------------------------------------------------------
;; effect queries

(define (info-pure? info)
  (equal? (inst-info-effects info) '(pure)))

(define (info-barrier? info)
  (or (not (info-pure? info))
      (not (null? (inst-info-clobbers info)))
      (inst-info-clique? info)))

(define (info-reads-memory? info)
  (and (memq 'reads-memory (inst-info-effects info)) #t))

(define (info-writes-memory? info)
  (and (memq 'writes-memory (inst-info-effects info)) #t))

(define (info-clobbers-all? info)
  (eq? (inst-info-clobbers info) 'all))

(define (info-call? info)
  (and (memq 'call (inst-info-effects info)) #t))

(define (info-asm? info)
  (and (memq 'asm-barrier (inst-info-effects info)) #t))

(define (info-uses-set info)
  (for/set ([v (in-list (inst-info-uses info))]) v))

(define (info-defs-set info)
  (for/set ([v (in-list (inst-info-defs info))]) v))

(define (info-all-vregs-set info)
  (for/set ([v (in-list (inst-info-all-vregs info))]) v))
