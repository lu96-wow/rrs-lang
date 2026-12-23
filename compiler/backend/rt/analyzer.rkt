#lang racket/base

;; Single instruction analyzer for the rt LIR.
;;
;; Every backend pass (optimizer, liveness, interference, allocation,
;; assignment, emission) consumes this same inst-info record instead of
;; re-deriving uses/defs/effects/clobbers per instruction.  Inline asm is
;; analyzed through asm-analysis.rkt and folded into the same record.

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
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt"
         "asm-analysis.rkt")

(define (analyzer-error fmt . args)
  (rt-error 'rt-analyzer (apply format fmt args)
            (origin 'rt-analyzer 'analyzer #f)))

;; uses/defs/all-vregs are sorted lists of dense vreg ids.
;; fixed-map is hash vreg-id -> canonical physical register symbol.
;; precolored is a sorted list of physical register symbols.
;; clobbers is 'all or a list of physical register symbols.
;; effects is a sorted list of effect symbols; pure instructions use '(pure).
(struct inst-info
  (uses defs all-vregs clique? fixed-map precolored clobbers effects)
  #:transparent)

(define empty-fixed-map (hash))

(define (sorted-unique xs)
  (sort (remove-duplicates xs) <))

(define (sorted-symbols xs)
  (sort (remove-duplicates xs) symbol<?))

(define (operand-vreg-id* o)
  (cond
    [(lir-vreg? o) (lir-vreg-id o)]
    [(or (lir-imm? o) (lir-preg? o) (lir-slot-op? o)
         (lir-global-op? o) (lir-label-op? o) (lir-code-ref? o))
     #f]
    [else (analyzer-error "invalid operand: ~s" o)]))

(define (operand-vreg-ids os)
  (for/list ([o (in-list os)]
             #:when (lir-vreg? o))
    (lir-vreg-id o)))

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
  (inst-info u d a clique? fixed-map precolored clobbers
             (sorted-symbols effects)))

(define (dst-vreg-id dst)
  (and dst (operand-vreg-id* dst)))

(define (operand-id opt)
  (and opt (operand-vreg-id* opt)))

(define (call-arg-ops args)
  (unless (vector? args)
    (analyzer-error "call args must be a vector"))
  (for/list ([a (in-vector args)])
    (cond
      [(lir-call-arg-raw? a) (lir-call-arg-raw-operand a)]
      [(lir-call-arg-aggregate? a) (lir-call-arg-aggregate-addr-operand a)]
      [else (analyzer-error "invalid call argument: ~s" a)])))

(define (call-use-ids args sret)
  (define os (call-arg-ops args))
  (define all (if sret (cons sret os) os))
  (operand-vreg-ids all))

(define (analyze-instr inst)
  (cond
    [(lir-param? inst)
     (make-info '() (let ([d (dst-vreg-id (lir-param-dst inst))])
                      (if d (list d) '())))]
    [(lir-const? inst)
     (make-info '() (let ([d (dst-vreg-id (lir-const-dst inst))])
                      (if d (list d) '())))]
    [(lir-mov? inst)
     (make-info (filter values (list (operand-id (lir-mov-src inst))))
                (filter values (list (dst-vreg-id (lir-mov-dst inst)))))]
    [(lir-unop? inst)
     (make-info (filter values (list (operand-id (lir-unop-src inst))))
                (filter values (list (dst-vreg-id (lir-unop-dst inst)))))]
    [(lir-binop? inst)
     (make-info (filter values
                        (list (operand-id (lir-binop-a inst))
                              (operand-id (lir-binop-b inst))))
                (filter values (list (dst-vreg-id (lir-binop-dst inst)))))]
    [(lir-cast? inst)
     (make-info (filter values (list (operand-id (lir-cast-src inst))))
                (filter values (list (dst-vreg-id (lir-cast-dst inst)))))]
    [(lir-load? inst)
     (make-info (filter values (list (operand-id (lir-load-addr inst))))
                (filter values (list (dst-vreg-id (lir-load-dst inst))))
                #:effects '(reads-memory))]
    [(lir-store? inst)
     (make-info (filter values
                        (list (operand-id (lir-store-value inst))
                              (operand-id (lir-store-addr inst))))
                '()
                #:effects '(writes-memory))]
    [(lir-global-load? inst)
     (make-info '()
                (filter values (list (dst-vreg-id (lir-global-load-dst inst))))
                #:effects '(reads-memory))]
    [(lir-global-store? inst)
     (make-info (filter values
                        (list (operand-id (lir-global-store-value inst))))
                '()
                #:effects '(writes-memory))]
    [(lir-addr-of? inst)
     (define target (lir-addr-of-target inst))
     (define u (and (lir-operand? target) (operand-id target)))
     (make-info (filter values (list u))
                (filter values (list (dst-vreg-id (lir-addr-of-dst inst)))))]
    [(lir-copy-bytes? inst)
     (make-info (filter values
                        (list (operand-id (lir-copy-bytes-dst-addr inst))
                              (operand-id (lir-copy-bytes-src-addr inst))))
                '()
                #:effects '(reads-memory writes-memory))]
    [(lir-zero-bytes? inst)
     (make-info (filter values
                        (list (operand-id (lir-zero-bytes-dst-addr inst))))
                '()
                #:effects '(writes-memory))]
    [(lir-call? inst)
     (make-info (call-use-ids (lir-call-args inst) (lir-call-sret inst))
                (filter values (list (dst-vreg-id (lir-call-dst inst))))
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory))]
    [(lir-call-ptr? inst)
     (define target-id (operand-id (lir-call-ptr-target inst)))
     (define uses (cons target-id
                        (call-use-ids (lir-call-ptr-args inst)
                                      (lir-call-ptr-sret inst))))
     (make-info (filter values uses)
                (filter values (list (dst-vreg-id (lir-call-ptr-dst inst))))
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory))]
    [(lir-asm? inst)
     (define facts (analyze-asm-desc (lir-asm-desc inst) (lir-asm-loc inst)))
     (make-info (asm-facts-uses facts)
                (asm-facts-defs facts)
                #:all-vregs (asm-facts-all-vregs facts)
                #:clique? #t
                #:fixed-map (asm-facts-fixed-map facts)
                #:precolored (asm-facts-precolored facts)
                #:clobbers (asm-facts-clobbers facts)
                #:effects (asm-facts-effects facts))]
    [else
     (analyzer-error "not a LIR instruction: ~s" inst)]))

(define (analyze-term term)
  (cond
    [(term-jump? term)
     (make-info '() '())]
    [(term-branch? term)
     (make-info (filter values
                        (list (operand-id (term-branch-a term))
                              (operand-id (term-branch-b term))))
                '())]
    [(term-ret? term)
     (make-info (filter values (list (operand-id (term-ret-value term))))
                '())]
    [(term-unreachable? term)
     (make-info '() '())]
    [(term-tailcall? term)
     (make-info (call-use-ids (term-tailcall-args term)
                              (term-tailcall-sret term))
                '()
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory))]
    [(term-tailcall-ptr? term)
     (define target-id (operand-id (term-tailcall-ptr-target term)))
     (define uses (cons target-id
                        (call-use-ids (term-tailcall-ptr-args term)
                                      (term-tailcall-ptr-sret term))))
     (make-info (filter values uses)
                '()
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory))]
    [else
     (analyzer-error "not a LIR terminator: ~s" term)]))

(define (analyze-item item)
  (cond
    [(lir-instruction? item) (analyze-instr item)]
    [(lir-terminator? item) (analyze-term item)]
    [else (analyzer-error "not a LIR instruction/terminator: ~s" item)]))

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
