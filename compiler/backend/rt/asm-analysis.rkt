#lang racket/base

;; Inline asm validation and use/def/effect extraction.
;;
;; This is the single asm-side source consumed by analyzer.rkt.  It validates
;; binding direction, fixed-register constraints, raw instruction shapes,
;; declared-effect coverage, and computes vreg uses/defs plus all-vreg clique
;; membership for liveness/interference.

(provide (struct-out asm-facts)
         analyze-asm-desc
         asm-effect-tokens)

(require racket/list
         racket/string
         racket/vector
         "../../abi/api.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt")

(struct asm-facts
  (uses defs all-vregs fixed-map precolored clobbers effects)
  #:transparent)

(define asm-effect-tokens
  '(memory-read memory-write trap csr-read csr-write))

(define current-asm-loc (make-parameter #f))

(define (asm-error fmt . args)
  (rt-error 'rt-asm-analysis (apply format fmt args)
            (current-asm-loc)))

(define (sorted-unique xs)
  (sort (remove-duplicates xs) <))

(define (sorted-symbols xs)
  (sort (remove-duplicates xs) symbol<?))

(define (as-vector x who)
  (cond
    [(vector? x) x]
    [(list? x) (list->vector x)]
    [else (asm-error "~a expected vector/list, got ~s" who x)]))

(define (normalize-effect-token tok)
  (define s
    (cond
      [(symbol? tok) (symbol->string tok)]
      [(keyword? tok) (keyword->string tok)]
      [else (asm-error "asm effect must be a symbol/keyword, got ~s" tok)]))
  (define stripped
    (cond
      [(string-prefix? s ":") (substring s 1)]
      [(string-prefix? s "'") (substring s 1)]
      [else s]))
  (define sym (string->symbol stripped))
  (cond
    [(eq? sym 'memory) '(memory-read memory-write)]
    [(eq? sym 'csr) '(csr-read csr-write)]
    [(memq sym asm-effect-tokens) (list sym)]
    [else (asm-error "unknown asm effect: ~a" tok)]))

(define (normalize-effects effects)
  (sort (remove-duplicates
         (append* (for/list ([e (in-list effects)])
                    (normalize-effect-token e))))
        symbol<?))

(define (register-name? sym)
  (riscv64-register-name? sym))

;; Interpreted raw operand kinds.
(struct ao-reg (name) #:transparent)
(struct ao-imm (value) #:transparent)
(struct ao-zero () #:transparent)
(struct ao-sym (name) #:transparent) ; possible CSR name / unknown name

(define (parse-raw-operand v by-name op index)
  (cond
    [(exact-integer? v) (ao-imm v)]
    [(symbol? v)
     (cond
       [(hash-has-key? by-name v) (ao-reg v)]
       [(memq v '(x0 zero)) (ao-zero)]
       [(register-name? v)
        (asm-error "asm instruction ~a operand ~a uses physical register ~a; use fixed-reg"
                   op index v)]
       [else (ao-sym v)])]
    [else
     (asm-error "asm instruction ~a operand ~a has invalid raw value: ~s"
                op index v)]))

(define (expect-arity op operands k)
  (define n (vector-length operands))
  (unless (= n k)
    (asm-error "asm instruction ~a expects ~a operands, got ~a" op k n)))

(define (read-reg op o idx)
  (cond
    [(ao-reg? o) (ao-reg-name o)]
    [(ao-zero? o) #f]
    [(ao-sym? o) (asm-error "asm instruction ~a operand ~a is not a bound asm-name: ~a"
                            op idx (ao-sym-name o))]
    [else (asm-error "asm instruction ~a operand ~a must be a register asm-name"
                     op idx)]))

(define (write-reg op o idx)
  (cond
    [(ao-reg? o) (ao-reg-name o)]
    [(ao-zero? o) (asm-error "asm instruction ~a writes x0/zero" op)]
    [(ao-sym? o) (asm-error "asm instruction ~a operand ~a is not a bound asm-name: ~a"
                            op idx (ao-sym-name o))]
    [else (asm-error "asm instruction ~a operand ~a must be a register asm-name"
                     op idx)]))

(define (imm-value op o idx)
  (unless (ao-imm? o)
    (asm-error "asm instruction ~a operand ~a must be an immediate" op idx))
  (ao-imm-value o))

(define (csr-operand op o idx)
  (cond
    [(ao-sym? o) (void)]
    [(ao-imm? o)
     (unless (>= (ao-imm-value o) 0)
       (asm-error "asm instruction ~a CSR number must be non-negative" op))]
    [else
     (asm-error "asm instruction ~a operand ~a must be a CSR name/number" op idx)]))

(define (width-value op o)
  (define w (imm-value op o 0))
  (unless (memq w '(1 2 4 8))
    (asm-error "asm ~a width must be 1/2/4/8, got ~a" op w))
  w)

(define (filter-names xs)
  (filter values xs))

(define (forbidden-asm-op? op)
  (memq op
        '(label j jal jalr jr ret call tail mret sret
          beq bne blt bge bltu bgeu ble bgt beqz bnez
          c.j c.jal c.jr c.jalr c.beqz c.bnez
          la lla wfi)))

;; Returns (values reads writes effects) where reads/writes are lists of
;; binding names and effects are effect symbols from asm-effect-tokens.
(define (analyze-raw-op op operands)
  (define (r i) (read-reg op (vector-ref operands i) i))
  (define (w i) (write-reg op (vector-ref operands i) i))
  (define (i i) (imm-value op (vector-ref operands i) i))
  (cond
    [(forbidden-asm-op? op)
     (asm-error "forbidden asm instruction: ~a" op)]
    [(memq op '(fence fence.i))
     (expect-arity op operands 0)
     (values '() '() '(memory-read memory-write))]
    [(memq op '(ecall ebreak))
     (expect-arity op operands 0)
     (values '() '() '(trap))]
    ;; R-type ALU.  The frozen surface example uses (add t a 1) with an
    ;; immediate third operand; accept an immediate there as the immediate
    ;; ALU form while still treating register operands as native R-type.
    [(memq op '(add sub mul div divu rem remu mulh mulhsu mulhu
                and or xor sll srl sra slt sltu
                addw subw mulw divw divuw remw remuw
                sllw srlw sraw))
     (expect-arity op operands 3)
     (define r1 (r 1))
     (define o2 (vector-ref operands 2))
     (define r2 (if (ao-imm? o2) #f (r 2)))
     (values (filter-names (list r1 r2)) (list (w 0)) '())]
    ;; I-type ALU
    [(memq op '(addi andi ori xori slti sltiu slli srli srai
                addiw andiw oriw xoriw sltiw sltiuw slliw srliw sraiw))
     (expect-arity op operands 3)
     (void (i 2))
     (values (filter-names (list (r 1))) (list (w 0)) '())]
    [(eq? op 'lui)
     (expect-arity op operands 2)
     (void (i 1))
     (values '() (list (w 0)) '())]
    [(eq? op 'li)
     (expect-arity op operands 2)
     (void (i 1))
     (values '() (list (w 0)) '())]
    [(eq? op 'mv)
     (expect-arity op operands 2)
     (values (filter-names (list (r 1))) (list (w 0)) '())]
    [(eq? op 'nop)
     (expect-arity op operands 0)
     (values '() '() '())]
    ;; native loads: (lb rd base offset)
    [(memq op '(lb lbu lh lhu lw lwu ld))
     (expect-arity op operands 3)
     (void (i 2))
     (values (filter-names (list (r 1))) (list (w 0)) '(memory-read))]
    ;; native stores: (sb offset base value)
    [(memq op '(sb sh sw sd))
     (expect-arity op operands 3)
     (void (i 0))
     (values (filter-names (list (r 1) (r 2))) '() '(memory-write))]
    ;; structured loads/stores from the rt syntax: width base offset reg
    [(memq op '(load store))
     (expect-arity op operands 4)
     (void (width-value op (vector-ref operands 0)))
     (void (i 2))
     (if (eq? op 'load)
         (values (filter-names (list (r 1))) (list (w 3)) '(memory-read))
         (values (filter-names (list (r 1) (r 3))) '() '(memory-write)))]
    ;; CSR subset
    [(eq? op 'csrr)
     (expect-arity op operands 2)
     (csr-operand op (vector-ref operands 1) 1)
     (values '() (list (w 0)) '(csr-read))]
    [(eq? op 'csrw)
     (expect-arity op operands 2)
     (csr-operand op (vector-ref operands 0) 0)
     (values (filter-names (list (r 1))) '() '(csr-write))]
    [(memq op '(csrrw csrrs csrrc))
     (expect-arity op operands 3)
     (csr-operand op (vector-ref operands 1) 1)
     (values (filter-names (list (r 2))) (list (w 0))
             '(csr-read csr-write))]
    [(memq op '(csrrwi csrrsi csrrci))
     (expect-arity op operands 3)
     (csr-operand op (vector-ref operands 1) 1)
     (void (i 2))
     (values '() (list (w 0)) '(csr-read csr-write))]
    ;; A extension atomics
    [(memq op '(lr.w lr.d))
     (expect-arity op operands 2)
     (values (filter-names (list (r 1))) (list (w 0)) '(memory-read))]
    [(memq op '(sc.w sc.d))
     (expect-arity op operands 3)
     (values (filter-names (list (r 1) (r 2))) (list (w 0)) '(memory-write))]
    [(or (memq op '(amoswap.w amoswap.d amoadd.w amoadd.d
                    amoxor.w amoxor.d amoand.w amoand.d
                    amoor.w amoor.d amomin.w amomin.d
                    amomax.w amomax.d amominu.w amominu.d
                    amomaxu.w amomaxu.d)))
     (expect-arity op operands 3)
     (values (filter-names (list (r 1) (r 2))) (list (w 0))
             '(memory-read memory-write))]
    [else
     (asm-error "unsupported asm instruction: ~a" op)]))

;; ---------------------------------------------------------------------------
;; descriptor analysis

(define (binding-vreg-op b)
  (cond
    [(lir-asm-in? b) (lir-asm-in-vreg b)]
    [(lir-asm-out? b) (lir-asm-out-vreg b)]
    [(lir-asm-inout? b) (lir-asm-inout-vreg b)]
    [(lir-asm-temp? b) (lir-asm-temp-vreg b)]
    [else (asm-error "invalid asm binding: ~s" b)]))

(define (binding-vreg-id b)
  (define op (binding-vreg-op b))
  (unless (lir-vreg? op)
    (asm-error "asm binding must reference a vreg, got ~s" op))
  (lir-vreg-id op))

(define (binding-name b)
  (cond
    [(lir-asm-in? b) (lir-asm-in-asm-name b)]
    [(lir-asm-out? b) (lir-asm-out-asm-name b)]
    [(lir-asm-inout? b) (lir-asm-inout-asm-name b)]
    [(lir-asm-temp? b) (lir-asm-temp-asm-name b)]
    [else (asm-error "invalid asm binding: ~s" b)]))

(define (binding-type b)
  (cond
    [(lir-asm-in? b) (lir-asm-in-type b)]
    [(lir-asm-out? b) (lir-asm-out-type b)]
    [(lir-asm-inout? b) (lir-asm-inout-type b)]
    [(lir-asm-temp? b) (lir-asm-temp-type b)]
    [else (asm-error "invalid asm binding: ~s" b)]))

(define (binding-name-table binds)
  (define by-name (make-hasheq))
  (define vreg-kind (make-hash)) ; vreg-id -> 'temp | 'external
  (for ([b (in-vector binds)])
    (unless (or (lir-asm-in? b) (lir-asm-out? b)
                (lir-asm-inout? b) (lir-asm-temp? b))
      (asm-error "invalid asm binding: ~s" b))
    (define name (binding-name b))
    (unless (symbol? name)
      (asm-error "asm binding name must be a symbol: ~s" name))
    (when (register-name? name)
      (asm-error "asm binding name ~a shadows a physical register" name))
    (when (hash-has-key? by-name name)
      (asm-error "duplicate asm binding name: ~a" name))
    (define ty (binding-type b))
    (unless (and (rt-scalar-type? ty)
                 (not (memq ty '(void never))))
      (asm-error "asm binding ~a type must be a scalar register type, got ~s"
                 name ty))
    (define vid (binding-vreg-id b))
    (define kind (if (lir-asm-temp? b) 'temp 'external))
    (define old-kind (hash-ref vreg-kind vid #f))
    (when (and old-kind (or (eq? old-kind 'temp) (eq? kind 'temp)))
      (asm-error "vreg ~a appears in multiple asm bindings" vid))
    (hash-set! vreg-kind vid kind)
    (hash-set! by-name name b))
  by-name)

(define (analyze-asm-desc desc [loc #f])
  (parameterize ([current-asm-loc loc])
    (analyze-asm-desc/impl desc)))

(define (analyze-asm-desc/impl desc)
  (unless (lir-asm-descriptor? desc)
    (asm-error "expected lir-asm-descriptor, got ~s" desc))
  (define binds (as-vector (lir-asm-descriptor-bindings desc) "asm bindings"))
  (define fixed-regs (as-vector (lir-asm-descriptor-fixed desc) "asm fixed-reg"))
  (define raw-instrs (as-vector (lir-asm-descriptor-instrs desc) "asm instrs"))
  (define by-name (binding-name-table binds))
  (define declared-effects
    (normalize-effects (lir-asm-descriptor-effects desc)))
  (define all-vregs
    (sorted-unique (for/list ([b (in-vector binds)]) (binding-vreg-id b))))

  ;; fixed-reg must name a temp binding by vreg, pin a canonical usable GPR.
  (define temp-vreg-id->name (make-hash))
  (for ([b (in-vector binds)] #:when (lir-asm-temp? b))
    (hash-set! temp-vreg-id->name (binding-vreg-id b) (binding-name b)))
  (define fixed-map (make-hash))
  (define fixed-pregs '())
  (for ([fr (in-vector fixed-regs)])
    (unless (lir-asm-fixed? fr)
      (asm-error "invalid fixed-reg entry: ~s" fr))
    (define vop (lir-asm-fixed-vreg fr))
    (unless (lir-vreg? vop)
      (asm-error "fixed-reg must reference a temp vreg, got ~s" vop))
    (define vid (lir-vreg-id vop))
    (define tname (hash-ref temp-vreg-id->name vid #f))
    (unless tname
      (asm-error "fixed-reg vreg ~a does not refer to an asm temp" vid))
    (when (hash-has-key? fixed-map vid)
      (asm-error "duplicate fixed-reg for asm temp ~a" tname))
    (define raw-preg (lir-asm-fixed-preg fr))
    (unless (symbol? raw-preg)
      (asm-error "fixed-reg preg must be a register symbol, got ~s" raw-preg))
    (define num
      (with-handlers ([exn:fail?
                       (lambda (_e)
                         (asm-error "invalid fixed-reg register: ~a" raw-preg))])
        (riscv64-register-number raw-preg)))
    (when (zero? num)
      (asm-error "fixed-reg cannot pin x0/zero"))
    (define role (riscv64-fixed-role-of-register num))
    (when role
      (asm-error "fixed-reg cannot pin reserved ABI role register ~a (~a)"
                 role (riscv64-abi-name num)))
    (define canon (riscv64-abi-name num))
    (when (member canon fixed-pregs)
      (asm-error "duplicate fixed physical register ~a" canon))
    (hash-set! fixed-map vid canon)
    (set! fixed-pregs (cons canon fixed-pregs)))
  (set! fixed-pregs (sorted-symbols fixed-pregs))

  ;; scan raw instructions for read-before-write and written names
  (define read-before-write (make-hasheq))
  (define written (make-hasheq))
  (define actual-effects '())
  (for ([ri (in-vector raw-instrs)])
    (unless (lir-asm-instr? ri)
      (asm-error "invalid raw asm instruction: ~s" ri))
    (define op (lir-asm-instr-op ri))
    (unless (symbol? op)
      (asm-error "asm raw instruction opcode must be a symbol, got ~s" op))
    (define raw-ops (as-vector (lir-asm-instr-operands ri)
                               (format "asm instruction ~a operands" op)))
    (define operands
      (for/vector ([v (in-vector raw-ops)] [idx (in-naturals)])
        (parse-raw-operand v by-name op idx)))
    (define-values (reads writes effects)
      (analyze-raw-op op operands))
    (for ([name (in-list reads)])
      (unless (hash-has-key? written name)
        (hash-set! read-before-write name #t)))
    (for ([name (in-list writes)])
      (hash-set! written name #t))
    (set! actual-effects (append effects actual-effects)))

  ;; validate binding direction
  (for ([b (in-vector binds)])
    (define name (binding-name b))
    (define read? (hash-has-key? read-before-write name))
    (define wrote? (hash-has-key? written name))
    (cond
      [(lir-asm-temp? b)
       (when read?
         (asm-error "asm temp ~a is read before being written" name))
       (unless wrote?
         (asm-error "asm temp ~a is never written" name))]
      [(lir-asm-in? b)
       (when wrote?
         (asm-error "asm in binding ~a is written" name))]
      [(lir-asm-out? b)
       (when read?
         (asm-error "asm out binding ~a is read before being written" name))
       (unless wrote?
         (asm-error "asm out binding ~a is never written" name))]
      [(lir-asm-inout? b)
       (unless read?
         (asm-error "asm inout binding ~a is never read" name))
       (unless wrote?
         (asm-error "asm inout binding ~a is never written" name))]
      [else
       (asm-error "invalid asm binding: ~s" b)]))

  ;; declared effects must cover actual instruction effects
  (for ([eff (in-list (sorted-symbols actual-effects))])
    (unless (member eff declared-effects)
      (asm-error "asm effects do not declare required effect ~a" eff)))

  ;; uses/defs: external bindings plus temp definitions (a temp is defined by
  ;; the asm instruction that writes it so verify can account for its vreg).
  (define uses
    (sorted-unique
     (for/list ([b (in-vector binds)]
                #:when (hash-has-key? read-before-write (binding-name b)))
       (binding-vreg-id b))))
  (define defs
    (sorted-unique
     (for/list ([b (in-vector binds)]
                #:when (hash-has-key? written (binding-name b)))
       (binding-vreg-id b))))
  (define effects
    (sorted-symbols
     (cons 'asm-barrier
           (append declared-effects actual-effects
                   '(reads-memory writes-memory)))))
  (asm-facts uses defs all-vregs fixed-map fixed-pregs '() effects))
