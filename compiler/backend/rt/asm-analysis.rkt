#lang racket/base

;; Inline asm validation and use/def/effect extraction.
;;
;; This is the single asm-side source consumed by analyzer.rkt.  It validates
;; binding direction, fixed-register constraints, raw instruction shapes,
;; declared-effect coverage, and computes vreg uses/defs plus all-vreg clique
;; membership for liveness/interference.
;;
;; Register/CSR read/write semantics are delegated to the reference
;; instruction-effects library (refs/.../riscv-compiler/tools), which derives
;; them from riscv-opcodes metadata plus its semantic role tables.  This module
;; keeps only the rt-specific surface adaptation: structured load/store
;; spelling, the historical "R-type with immediate last operand" extension,
;; inline asm binding names, and memory/trap effect classification.

(provide (struct-out asm-facts)
         analyze-asm-desc
         asm-effect-tokens)

(require racket/list
         racket/string
         racket/vector
         "../../abi/api.rkt"
         "../../lang/rt/types.rkt"
         "../../lang/rt/diagnostic.rkt"
         "ir.rkt"
         "../rv64/instruction-effects.rkt")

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

(define (physical-or-reserved-register? sym)
  (and (symbol? sym)
       (or (register-name? sym)
           (rv64-asm-physical-register? sym))))

(define (zero-symbol? sym)
  (memq sym '(x0 zero)))

(define (binding-name? by-name sym)
  (and (symbol? sym) (hash-has-key? by-name sym)))

;; ---------------------------------------------------------------------------
;; raw instruction spelling / validation

(define forbidden-asm-op?
  (lambda (op)
    (memq op
          '(label j jal jalr jr ret call tail
            mret sret uret dret mnret
            beq bne blt bge bltu bgeu ble bgt beqz bnez
            c.j c.jal c.jr c.jalr c.beqz c.bnez
            la lla la-pcrel la-pcrel-li-add
            branch-jal branch-auipc-jalr jump-auipc-jalr
            wfi sfence.vma))))

(define r-type-immediate-ops
  '(add sub mul div divu rem remu mulh mulhsu mulhu
    and or xor sll srl sra slt sltu
    addw subw mulw divw divuw remw remuw
    sllw srlw sraw))

(define (strip-aqrl op)
  (define s (symbol->string op))
  (let loop ([s s])
    (cond
      [(string-suffix? s ".aqrl")
       (loop (substring s 0 (- (string-length s) 5)))]
      [(string-suffix? s ".aq")
       (loop (substring s 0 (- (string-length s) 3)))]
      [(string-suffix? s ".rl")
       (loop (substring s 0 (- (string-length s) 3)))]
      [else (string->symbol s)])))

(define load-memory-ops
  '(lb lbu lh lhu lw lwu ld
    flw fld flh flq
    c.lw c.ld c.lwsp c.ldsp
    c.flw c.fld c.flwsp c.fldsp))

(define store-memory-ops
  '(sb sh sw sd
    fsw fsd fsh fsq
    c.sw c.sd c.swsp c.sdsp
    c.fsw c.fsd c.fswsp c.fsdsp))

(define unbound-zero-arity-ops
  '(fence fence.tso fence.i c.nop))

(define (instruction-platform-effects op)
  (define base (strip-aqrl op))
  (define s (symbol->string base))
  (define mem
    (cond
      [(memq base load-memory-ops) '(memory-read)]
      [(memq base store-memory-ops) '(memory-write)]
      [(string-prefix? s "lr.") '(memory-read)]
      [(string-prefix? s "sc.") '(memory-write)]
      [(string-prefix? s "amo") '(memory-read memory-write)]
      [(string-prefix? s "cbo.") '(memory-read memory-write)]
      [(string-prefix? s "sfence.") '(memory-read memory-write)]
      [(memq base '(fence fence.i fence.tso)) '(memory-read memory-write)]
      [else '()]))
  (define trap
    (if (memq base '(ecall ebreak)) '(trap) '()))
  (append mem trap))

(define (call-reference who thunk)
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (asm-error "~a: ~a" who (exn-message e)))])
    (thunk)))

(define (validate-register-operand! op token v by-name placeholder dest?)
  (unless (symbol? v)
    (asm-error "asm instruction ~a operand ~a must be a register asm-name, got ~s"
               op token v))
  (cond
    [(zero-symbol? v)
     (when dest?
       (asm-error "asm instruction ~a writes x0/zero" op))]
    [(and placeholder (eq? v placeholder)) (void)]
    [(binding-name? by-name v) (void)]
    [(physical-or-reserved-register? v)
     (asm-error
      "asm instruction ~a operand ~a uses physical register ~a; use fixed-reg"
      op token v)]
    [else
     (asm-error "asm instruction ~a operand ~a is not a bound asm-name: ~a"
                op token v)]))

(define (validate-raw-token-operands! op tokens operands by-name placeholder)
  (for ([tv (in-list tokens)])
    (define token (car tv))
    (define v (cdr tv))
    (define dest? (rv64-asm-recognized-destination-token? token))
    (define src? (rv64-asm-recognized-source-token? token))
    (cond
      [(or dest? src?)
       (validate-register-operand! op token v by-name placeholder dest?)]
      [(equal? token "csr")
       (cond
         [(symbol? v) (void)]
         [(and (exact-integer? v) (<= 0 v 4095)) (void)]
         [else
          (asm-error
           "asm instruction ~a CSR operand must be a name or 0..4095, got ~s"
           op v)])]
      [else
       (unless (exact-integer? v)
         (asm-error
          "asm instruction ~a operand ~a must be an immediate integer, got ~s"
          op token v))])))

(define (make-placeholder op raw-ops by-name)
  ;; Preserve the frozen surface extension that accepts an immediate last
  ;; operand on R-type ALU mnemonics: analyze it as a non-register immediate
  ;; rather than letting the reference tool interpret small integers as
  ;; physical x-register aliases.
  (and (memq op r-type-immediate-ops)
       (= (vector-length raw-ops) 3)
       (exact-integer? (vector-ref raw-ops 2))
       (let loop ([i 0])
         (define cand
           (string->symbol (format " rt-asm-immediate-~a" i)))
         (if (hash-has-key? by-name cand)
             (loop (add1 i))
             cand))))

(define (resolve-and-validate! insn by-name placeholder)
  (define tokens
    (call-reference
     (format "asm instruction ~a" (car insn))
     (lambda () (rv64-asm-resolve-native insn))))
  (when (pair? tokens)
    (validate-raw-token-operands! (car insn) tokens (cdr insn)
                                  by-name placeholder))
  tokens)

(define (effect-side-names eff side op)
  (define side-data (cdr (assq side eff)))
  (define fpr (cdr (assq 'fpr side-data)))
  (define vec (cdr (assq 'vector side-data)))
  (unless (null? fpr)
    (asm-error "asm instruction ~a uses unsupported fpr operands" op))
  (unless (null? vec)
    (asm-error "asm instruction ~a uses unsupported vector operands" op))
  (values (cdr (assq 'gpr side-data))
          (cdr (assq 'csr side-data))))

(define (effect-register->binding name op placeholder by-name)
  (cond
    [(and placeholder (eq? name placeholder)) #f]
    [(binding-name? by-name name) name]
    [(physical-or-reserved-register? name)
     (asm-error
      "asm instruction ~a implicitly accesses physical register ~a; use fixed-reg"
      op name)]
    [else
     (asm-error "asm instruction ~a references unbound asm-name ~a" op name)]))

(define (asm-binding-type-size b)
  (define ty (binding-type b))
  (cond
    [(eq? ty 'bool) 1]
    [(rt-int-type? ty) (quotient (rt-int-width ty) 8)]
    [(or (eq? ty 'addr) (ptr-type? ty) (lambda-ptr-type? ty)) 8]
    [else (asm-error "asm binding has non-scalar type ~s" ty)]))

(define (check-structured-mem-type! op width operand by-name)
  (define b (hash-ref by-name operand #f))
  (unless b
    (asm-error "asm instruction ~a operand ~a is not a bound asm-name: ~a"
               op (if (eq? op 'load) "rd" "rs2") operand))
  (define actual (asm-binding-type-size b))
  (unless (= actual width)
    (asm-error "asm instruction ~a width ~a does not match operand ~a type size ~a"
               op width operand actual)))

(define (analyze-raw-instr op raw-ops by-name)
  (unless (symbol? op)
    (asm-error "asm raw instruction opcode must be a symbol, got ~s" op))
  (when (forbidden-asm-op? op)
    (asm-error "forbidden asm instruction: ~a" op))
  (define n (vector-length raw-ops))
  (define-values (norm-op ref-ops placeholder)
    (cond
      [(eq? op 'load)
       (unless (= n 4)
         (asm-error "asm structured load expects 4 operands, got ~a" n))
       (define width (vector-ref raw-ops 0))
       (unless (memq width '(1 2 4 8))
         (asm-error "asm load width must be 1/2/4/8, got ~a" width))
       (define base (vector-ref raw-ops 1))
       (define offset (vector-ref raw-ops 2))
       (unless (exact-integer? offset)
         (asm-error "asm load offset must be an immediate integer, got ~s"
                    offset))
       (define dst (vector-ref raw-ops 3))
       (define lop (case width [(1) 'lb] [(2) 'lh] [(4) 'lw] [(8) 'ld]))
       (define insn (list lop dst base offset))
       (resolve-and-validate! insn by-name #f)
       (check-structured-mem-type! 'load width dst by-name)
       (values lop (cdr insn) #f)]
      [(eq? op 'store)
       (unless (= n 4)
         (asm-error "asm structured store expects 4 operands, got ~a" n))
       (define width (vector-ref raw-ops 0))
       (unless (memq width '(1 2 4 8))
         (asm-error "asm store width must be 1/2/4/8, got ~a" width))
       (define base (vector-ref raw-ops 1))
       (define offset (vector-ref raw-ops 2))
       (unless (exact-integer? offset)
         (asm-error "asm store offset must be an immediate integer, got ~s"
                    offset))
       (define value (vector-ref raw-ops 3))
       (define sop (case width [(1) 'sb] [(2) 'sh] [(4) 'sw] [(8) 'sd]))
       (define insn (list sop offset base value))
       (resolve-and-validate! insn by-name #f)
       (check-structured-mem-type! 'store width value by-name)
       (values sop (cdr insn) #f)]
      [(eq? op 'li)
       (unless (= n 2)
         (asm-error "asm instruction li expects 2 operands, got ~a" n))
       (define rd (vector-ref raw-ops 0))
       (define imm (vector-ref raw-ops 1))
       (validate-register-operand! 'li 'rd rd by-name #f #t)
       (unless (exact-integer? imm)
         (asm-error "asm instruction li immediate must be an integer, got ~s"
                    imm))
       (values 'li (list rd imm) #f)]
      [(memq op unbound-zero-arity-ops)
       (unless (= n 0)
         (asm-error "asm instruction ~a expects 0 operands, got ~a" op n))
       (values op '() #f)]
      [else
       (define placeholder (make-placeholder op raw-ops by-name))
       (define ops
         (for/list ([i (in-range n)])
           (define v (vector-ref raw-ops i))
           (if (and placeholder (= i 2)) placeholder v)))
       (define insn (cons op ops))
       (resolve-and-validate! insn by-name placeholder)
       (values op ops placeholder)]))
  (define ref-insn (cons norm-op ref-ops))
  (define eff
    (call-reference
     (format "asm instruction ~a" norm-op)
     (lambda () (rv64-asm-instruction-effect ref-insn))))
  (define-values (read-gprs read-csrs)
    (effect-side-names eff 'reads norm-op))
  (define-values (write-gprs write-csrs)
    (effect-side-names eff 'writes norm-op))
  (define reads
    (filter values
            (for/list ([name (in-list read-gprs)])
              (effect-register->binding name norm-op placeholder by-name))))
  (define writes
    (filter values
            (for/list ([name (in-list write-gprs)])
              (effect-register->binding name norm-op placeholder by-name))))
  (define csr-effects
    (append (if (pair? read-csrs) '(csr-read) '())
            (if (pair? write-csrs) '(csr-write) '())))
  (define actual-effects
    (sort (remove-duplicates
           (append (instruction-platform-effects norm-op) csr-effects))
          symbol<?))
  (values reads writes actual-effects))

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
    (when (physical-or-reserved-register? name)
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
    (define raw-ops (as-vector (lir-asm-instr-operands ri)
                               (format "asm instruction ~a operands" op)))
    (define-values (reads writes effects)
      (analyze-raw-instr op raw-ops by-name))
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
