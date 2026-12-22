#lang racket/base

;; Inline asm validation and use/def/effect extraction.
;;
;; An asm-desc is parsed into raw read/write facts before liveness or
;; register allocation see it.  The analyzer (analyzer.rkt) wraps this result
;; into the same inst-info record used by every other LIR instruction.

(provide (struct-out asm-facts)
         analyze-asm-desc
         asm-effect-tokens)

(require racket/list
         racket/string
         racket/vector
         "../../abi/api.rkt"
         "../rv64/target.rkt"
         "ir.rkt")

(struct asm-facts
  (uses defs all-vregs fixed-map precolored clobbers effects)
  #:transparent)

(define asm-effect-tokens
  '(memory-read memory-write trap csr-read csr-write))

(define (sorted-unique xs)
  (sort (remove-duplicates xs) <))

(define (as-vector x)
  (cond
    [(vector? x) x]
    [(list? x) (list->vector x)]
    [else (error 'asm-analysis "expected vector/list, got ~s" x)]))

(define (normalize-effect-token tok)
  (define s
    (cond
      [(symbol? tok) (symbol->string tok)]
      [(keyword? tok) (keyword->string tok)]
      [else (error 'asm-analysis "asm effect must be a symbol/keyword, got ~s" tok)]))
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
    [else (error 'asm-analysis "unknown asm effect: ~a" tok)]))

(define (normalize-effects effects)
  (sort (remove-duplicates
         (append* (for/list ([e (in-list effects)])
                    (normalize-effect-token e))))
        symbol<?))

(define (normalize-preg-name x)
  (define n
    (cond
      [(preg? x) (preg-name x)]
      [(symbol? x) x]
      [else (error 'asm-analysis "expected physical register, got ~s" x)]))
  (define num (rv64-register-number* n))
  (when (zero? num)
    (error 'asm-analysis "physical register x0/zero cannot be pinned"))
  (define role (riscv64-fixed-role-of-register num))
  (when role
    (error 'asm-analysis
           "physical register ~a is reserved for ABI role ~a and cannot be pinned"
           (riscv64-abi-name num) role))
  (riscv64-abi-name num))

(define (register-name? sym)
  (and (symbol? sym)
       (with-handlers ([exn? (lambda (_e) #f)])
         (rv64-register-number* sym)
         #t)))

(define (forbidden-asm-op? op)
  (memq op
        '(label j jal jalr jr ret call tail mret sret
          beq bne blt bge bltu bgeu ble bgt beqz bnez
          c.j c.jal c.jr c.jalr c.beqz c.bnez
          la lla wfi)))

;; Return (values reads writes dst-regs src-regs effects), where reads/writes
;; are lists of asm-name symbols and dst-regs are operand positions written.
;; This table is intentionally small and explicit: unsupported instructions are
;; rejected instead of silently mis-analyzed.
(define (analyze-raw-op op operands)
  (define n (vector-length operands))
  (define (expect-arity k)
    (unless (= n k)
      (error 'asm-analysis "asm instruction ~a expects ~a operands, got ~a"
             op k n)))
  (define (check-reg-operand i)
    (define o (vector-ref operands i))
    (unless (asm-reg? o)
      (error 'asm-analysis
             "asm instruction ~a operand ~a must be an asm-name" op i)))
  (define (check-imm-operand i)
    (unless (asm-imm? (vector-ref operands i))
      (error 'asm-analysis
             "asm instruction ~a operand ~a must be an immediate" op i)))
  (define (read-name i)
    (check-reg-operand i)
    (asm-reg-name (vector-ref operands i)))
  (define (write-name i)
    (check-reg-operand i)
    (asm-reg-name (vector-ref operands i)))
  (define (check-no-physical!)
    (for ([o (in-vector operands)] [i (in-naturals)])
      (when (asm-preg? o)
        (define pn (rv64-canonical-preg (asm-preg-preg o)))
        (unless (eq? pn 'zero)
          (error 'asm-analysis
                 "asm instruction ~a operand ~a uses physical register ~a; use fixed-reg"
                 op i pn)))))
  (cond
    [(forbidden-asm-op? op)
     (error 'asm-analysis "forbidden asm instruction: ~a" op)]
    ;; no-operand system instructions
    [(memq op '(fence fence.i))
     (expect-arity 0)
     (values '() '() '() '() '(memory-read memory-write))]
    [(memq op '(ecall ebreak))
     (expect-arity 0)
     (values '() '() '() '() '(trap))]
    ;; R-type ALU
    [(memq op '(add sub mul div divu rem remu and or xor sll srl sra
                slt sltu sllw srlw sraw addw subw mulw))
     (expect-arity 3)
     (check-no-physical!)
     (values (list (read-name 1) (read-name 2))
             (list (write-name 0))
             '(0) '(1 2) '())]
    ;; I-type ALU
    [(memq op '(addi andi ori xori slti sltiu slli srli srai
                addiw andiw oriw xoriw sltiw sltiuw slliw srliw sraiw))
     (expect-arity 3)
     (check-no-physical!)
     (check-imm-operand 2)
     (values (list (read-name 1)) (list (write-name 0)) '(0) '(1) '())]
    [(memq op '(lui))
     (expect-arity 2)
     (check-no-physical!)
     (check-imm-operand 1)
     (values '() (list (write-name 0)) '(0) '() '())]
    [(memq op '(li mv))
     (expect-arity 2)
     (check-no-physical!)
     (cond
       [(eq? op 'li)
        (check-imm-operand 1)
        (values '() (list (write-name 0)) '(0) '() '())]
       [else
        (values (list (read-name 1)) (list (write-name 0)) '(0) '(1) '())])]
    [(eq? op 'nop)
     (expect-arity 0)
     (values '() '() '() '() '())]
    ;; standard loads
    [(memq op '(lb lbu lh lhu lw lwu ld))
     (expect-arity 3)
     (check-no-physical!)
     (check-imm-operand 2)
     (values (list (read-name 1)) (list (write-name 0)) '(0) '(1)
             '(memory-read))]
    ;; standard stores use the backend/assembler item order (offset base value)
    [(memq op '(sb sh sw sd))
     (expect-arity 3)
     (check-no-physical!)
     (check-imm-operand 0)
     (values (list (read-name 1) (read-name 2)) '() '() '(1 2)
             '(memory-write))]
    ;; structured width loads/stores matching the surface design:
    ;; (load width base offset dst) / (store width base offset value)
    [(memq op '(load store))
     (expect-arity 4)
     (check-no-physical!)
     (define width-imm (vector-ref operands 0))
     (unless (and (asm-imm? width-imm)
                  (memq (asm-imm-value width-imm) '(1 2 4 8)))
       (error 'asm-analysis "asm ~a width must be 1/2/4/8" op))
     (check-imm-operand 2)
     (if (eq? op 'load)
         (values (list (read-name 1)) (list (write-name 3)) '(3) '(1)
                 '(memory-read))
         (values (list (read-name 1) (read-name 3)) '() '() '(1 3)
                 '(memory-write)))]
    ;; CSR subset
    [(eq? op 'csrr)
     (expect-arity 2)
     (check-no-physical!)
     (check-imm-operand 1)
     (values '() (list (write-name 0)) '(0) '() '(csr-read))]
    [(eq? op 'csrw)
     (expect-arity 2)
     (check-no-physical!)
     (check-imm-operand 0)
     (values (list (read-name 1)) '() '() '(1) '(csr-write))]
    [(memq op '(csrrw csrrs csrrc))
     (expect-arity 3)
     (check-no-physical!)
     (check-imm-operand 1)
     (values (list (read-name 2)) (list (write-name 0)) '(0) '(2)
             '(csr-read csr-write))]
    [else
     (error 'asm-analysis "unsupported asm instruction: ~a" op)]))

(define (binding-kind-table binds)
  (define by-name (make-hasheq))
  (define by-vreg (make-hash))
  (for ([b (in-vector binds)])
    (unless (asm-binding? b)
      (error 'asm-analysis "invalid asm binding: ~s" b))
    (define name (asm-binding-name b))
    (unless (symbol? name)
      (error 'asm-analysis "asm binding name must be a symbol: ~s" name))
    (when (register-name? name)
      (error 'asm-analysis "asm binding name ~a shadows a physical register" name))
    (when (hash-has-key? by-name name)
      (error 'asm-analysis "duplicate asm binding name: ~a" name))
    (define v (vreg-id (asm-binding-vreg b)))
    (when (hash-has-key? by-vreg v)
      (error 'asm-analysis "vreg ~a appears in multiple asm bindings" v))
    (hash-set! by-vreg v #t)
    (hash-set! by-name name b))
  by-name)

(define (analyze-asm-desc desc)
  (unless (asm-desc? desc)
    (error 'asm-analysis "expected asm-desc, got ~s" desc))
  (define binds (as-vector (asm-desc-binds desc)))
  (define fixed-regs (as-vector (asm-desc-fixed-regs desc)))
  (define raw-instrs (as-vector (asm-desc-raw-instrs desc)))
  (define by-name (binding-kind-table binds))
  (define declared-effects (normalize-effects (asm-desc-effects desc)))
  (define all-vregs
    (for/list ([b (in-vector binds)])
      (vreg-id (asm-binding-vreg b))))
  (define fixed-by-name (make-hasheq))
  (define fixed-pregs '())
  (for ([fr (in-vector fixed-regs)])
    (unless (asm-fixed? fr)
      (error 'asm-analysis "invalid fixed-reg entry: ~s" fr))
    (define name (asm-fixed-name fr))
    (define b (hash-ref by-name name #f))
    (unless (and b (asm-temp? b))
      (error 'asm-analysis
             "fixed-reg ~a must refer to an asm temp binding" name))
    (when (hash-has-key? fixed-by-name name)
      (error 'asm-analysis "duplicate fixed-reg for asm-name ~a" name))
    (define pn (normalize-preg-name (asm-fixed-preg fr)))
    (when (for/or ([p (in-list fixed-pregs)]) (eq? p pn))
      (error 'asm-analysis "duplicate fixed physical register ~a" pn))
    (hash-set! fixed-by-name name pn)
    (set! fixed-pregs (cons pn fixed-pregs)))
  (set! fixed-pregs (reverse fixed-pregs))

  ;; scan instructions: track read-before-write names and written names
  (define read-before-write (make-hasheq))
  (define written (make-hasheq))
  (define actual-effects '())
  (for ([ri (in-vector raw-instrs)])
    (unless (asm-raw-instr? ri)
      (error 'asm-analysis "invalid raw asm instruction: ~s" ri))
    (define op (asm-raw-instr-op ri))
    (define operands (asm-raw-instr-operands ri))
    (unless (vector? operands)
      (error 'asm-analysis "asm raw instruction operands must be a vector"))
    ;; Validate operands refer to known names or allowed x0.
    (for ([o (in-vector operands)])
      (cond
        [(asm-reg? o)
         (define name (asm-reg-name o))
         (unless (hash-has-key? by-name name)
           (error 'asm-analysis "unknown asm operand name: ~a" name))]
        [(asm-preg? o)
         (define pn (rv64-canonical-preg (asm-preg-preg o)))
         (unless (eq? pn 'zero)
           (error 'asm-analysis
                  "physical register ~a only allowed as asm x0/zero operand" pn))]
        [(asm-imm? o) (void)]
        [else (error 'asm-analysis "invalid raw asm operand: ~s" o)]))
    (define-values (reads writes _dsts _srcs effects)
      (analyze-raw-op op operands))
    (for ([name (in-list reads)])
      (unless (hash-has-key? written name)
        (hash-set! read-before-write name #t)))
    (for ([name (in-list writes)])
      (hash-set! written name #t))
    (set! actual-effects (append effects actual-effects)))

  ;; Validate bind direction/coverage.
  (for ([b (in-vector binds)])
    (define name (asm-binding-name b))
    (define is-temp? (asm-temp? b))
    (define is-out? (asm-out? b))
    (define is-in? (asm-in? b))
    (define is-inout? (asm-inout? b))
    (define read? (hash-has-key? read-before-write name))
    (define wrote? (hash-has-key? written name))
    (cond
      [is-temp?
       (when (and read? (not (hash-has-key? fixed-by-name name)))
         (error 'asm-analysis "asm temp ~a is read before written" name))]
      [is-in?
       (when wrote?
         (error 'asm-analysis "asm in binding ~a is written" name))]
      [is-out?
       (when read?
         (error 'asm-analysis "asm out binding ~a is read before written" name))
       (unless wrote?
         (error 'asm-analysis "asm out binding ~a is never written" name))]
      [is-inout?
       (unless wrote?
         (error 'asm-analysis "asm inout binding ~a is never written" name))
       (unless read?
         (error 'asm-analysis "asm inout binding ~a is never read" name))]
      [else
       (error 'asm-analysis "invalid asm binding: ~s" b)]))

  ;; Validate effects declaration covers actual effects.
  (for ([eff (in-list (remove-duplicates actual-effects))])
    (unless (member eff declared-effects)
      (error 'asm-analysis
             "asm effects do not declare required effect ~a" eff)))

  ;; External uses/defs: non-temp names read-before-write / written.
  (define uses
    (sort
     (for/list ([b (in-vector binds)]
                #:unless (asm-temp? b)
                #:when (hash-has-key? read-before-write (asm-binding-name b)))
       (vreg-id (asm-binding-vreg b)))
     <))
  (define defs
    (sort
     (for/list ([b (in-vector binds)]
                #:unless (asm-temp? b)
                #:when (hash-has-key? written (asm-binding-name b)))
       (vreg-id (asm-binding-vreg b)))
     <))
  (define fixed-map
    (for/hash ([b (in-vector binds)] #:when (asm-temp? b)
               #:when (hash-has-key? fixed-by-name (asm-temp-name b)))
      (values (vreg-id (asm-temp-vreg b))
              (hash-ref fixed-by-name (asm-temp-name b)))))
  (define effects
    (sort
     (remove-duplicates
      (cons 'asm-barrier
            (append declared-effects actual-effects)))
     symbol<?))
  (asm-facts
   uses
   defs
   (sorted-unique all-vregs)
   fixed-map
   fixed-pregs
   fixed-pregs
   effects))
