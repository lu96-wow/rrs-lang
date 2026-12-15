#lang racket/base

;; Inline asm analysis.
;;
;; The frontend/lower only gives us names, modes and raw native instructions.
;; This pass asks the RISC-V instruction-effects tool what each raw instruction
;; reads and writes, then maps asm-names to core vreg ids.
;;
;; Everything is printable data.  Semantic problems become diagnostics; they
;; never escape as exceptions from instruction-effects.

(provide asm-analysis
         asm-check
         asm-bind-name->id
         asm-bind-name->mode
         asm-bind-id->name
         asm-fixed-id->preg
         asm-fixed-id->name
         asm-instrs-plain
         asm-raw-operand-symbols
         asm-datum-has-vreg?)

(require racket/list
         racket/string
         "../common/diagnostic.rkt"
         "ir.rkt"
         "registers.rkt"
         "riscv-api.rkt")

;; ---------------------------------------------------------------------------
;; bind / fixed views

(define (asm-bind-name->id bind)
  (for/list ([b (in-list bind)]) (cons (car b) (cadr b))))

(define (asm-bind-name->mode bind)
  (for/list ([b (in-list bind)]) (cons (car b) (caddr b))))

(define (asm-bind-id->name bind)
  (for/list ([b (in-list bind)]) (cons (cadr b) (car b))))

(define (asm-fixed-id->preg fixed)
  (for/list ([f (in-list fixed)]) (cons (car f) (cadr f))))

(define (asm-fixed-id->name fixed bind)
  (define names (asm-bind-id->name bind))
  (for/list ([f (in-list fixed)])
    (define p (assoc (car f) names))
    (and p (list (cdr p) (cadr f)))))

(define (asm-instrs-plain instrs)
  (for/list ([pair (in-list instrs)]) (car pair)))

(define (asm-datum-has-vreg? x)
  (cond
    [(and (pair? x) (eq? (car x) 'v)) #t]
    [(pair? x) (ormap asm-datum-has-vreg? x)]
    [else #f]))

;; all symbols below the instruction head, recursively
(define (asm-raw-operand-symbols datum)
  (define (walk x)
    (cond
      [(symbol? x) (list x)]
      [(pair? x) (append* (map walk x))]
      [else '()]))
  (append* (map walk (cdr datum))))

;; ---------------------------------------------------------------------------
;; memory-effect classification
;;
;; instruction-effects reports registers and CSRs, not memory.  Inline asm owns
;; a small mnemonic table so declared effects can be checked.

(define plain-loads
  '(lb lbu lh lhu lw lwu ld lq
    flw fld flh flq
    c.lw c.ld c.lq c.lwsp c.ldsp c.lqsp
    c.flw c.fld))

(define plain-stores
  '(sb sh sw sd sq
    fsw fsd fsh fsq
    c.sw c.sd c.sq c.swsp c.sdsp c.sqsp
    c.fsw c.fsd))

(define (symbol-string x) (symbol->string x))

(define (asm-instr-memory-effects datum)
  (define name (car datum))
  (define s (symbol-string name))
  (define read?
    (or (memq name plain-loads)
        (string-prefix? s "lr.")
        (string-prefix? s "amo")))
  (define write?
    (or (memq name plain-stores)
        (string-prefix? s "sc.")
        (string-prefix? s "amo")))
  (append (if read? '(:memory-read) '())
          (if write? '(:memory-write) '())))

(define known-effects '(:memory-read :memory-write))

;; ASM1/ASM11: inline asm is a single basic block with no labels or control
;; flow, and it does not provide `la` (use rt get-addr/explicit address math).
(define forbidden-mnemonics
  '(label
    j jal jalr jr ret mret sret call
    beq bne blt bge bltu bgeu beqz bnez blez bgtz ble bleu bgt bgtu
    branch-jal branch-auipc-jalr jump-auipc-jalr
    c.j c.jal c.jr c.jalr c.beqz c.bnez
    la la-pcrel))

;; ---------------------------------------------------------------------------
;; per-instruction scan

(define (drop-x0 xs)
  (remove 'x0 (filter (lambda (x) (not (eq? x #f))) xs)))

(define (scan-physical! datum diag!)
  (for ([x (in-list (asm-raw-operand-symbols datum))])
    (when (and (not (eq? x 'x0))
               (physical-register? x))
      (diag! "inline asm raw operand uses a physical register" x))))

;; -> (values read-names write-names order required diags)
;; order : ((reads writes) ...) in instruction order
(define (valid-asm-instr-pair? pair)
  (and (list? pair)
       (= 2 (length pair))
       (list? (car pair))
       (pair? (car pair))
       (symbol? (caar pair))))

(define (scan-instrs instrs diag!)
  (define-values (read-names write-names order-rev required)
    (for/fold ([read-names '()] [write-names '()]
               [order-rev '()] [required '()])
              ([pair (in-list instrs)])
      (cond
        [(not (valid-asm-instr-pair? pair))
         (diag! "asm instruction must be (datum src)" pair)
         (values read-names write-names order-rev required)]
        [else
         (define datum (car pair))
         (when (memq (car datum) forbidden-mnemonics)
           (diag! "inline asm may not contain control flow or la"
                  (car datum)))
         (scan-physical! datum diag!)
         (define-values (rr ww)
           (with-handlers ([exn:fail?
                            (lambda (e)
                              (diag! "asm instruction-effects failed"
                                     (list (car datum) (exn-message e)))
                              (values '() '()))])
             (values (drop-x0 (riscv-instruction-reads datum))
                     (drop-x0 (riscv-instruction-writes datum)))))
         (values
          (append rr read-names)
          (append ww write-names)
          (cons (list rr ww) order-rev)
          (append (asm-instr-memory-effects datum) required))])))
  (values (remove-duplicates read-names)
          (remove-duplicates write-names)
          (reverse order-rev)
          (remove-duplicates required)
          '()))

;; Liveness wants reads that happen before the asm defines the name.  A temp
;; written by `li` and then read by `addi` inside the same asm is not live-in.
(define (exposed-read-names order)
  (let loop ([order order] [defined '()] [acc '()])
    (cond
      [(null? order) (remove-duplicates acc)]
      [else
       (define rr (car (car order)))
       (define ww (cadr (car order)))
       (define exposed (filter (lambda (r) (not (member r defined))) rr))
       (loop (cdr order)
             (append ww defined)
             (append exposed acc))])))

;; ---------------------------------------------------------------------------
;; checks

(define valid-modes '(in out inout temp))

(define (asm-name-mode name name->mode)
  (define p (assoc name name->mode))
  (and p (cdr p)))

(define (asm-names->ids bind-id names)
  (for/fold ([acc '()]) ([name (in-list names)])
    (define p (assoc name bind-id))
    (if p (cons (cdr p) acc) acc)))

(define (fixed-bound-ids bind-id fixed)
  (for/list ([f (in-list fixed)])
    (define p (assoc (car f) bind-id))
    (and p (cdr p))))

(define (sorted-unique-ids xs)
  (sort (remove-duplicates (filter exact-nonnegative-integer? xs)) <))

(define (valid-fixed-preg? p)
  (and (symbol? p)
       (regexp-match? #rx"^x([3-9]|[12][0-9]|3[01])$" (symbol->string p))
       (not (abi-fixed-role-register? p))))

;; bind-id    : ((name . id) ...)
;; fixed      : ((name preg) ...)
;; name->mode : ((name . mode) ...)
;; effects    : (effect ...)
;; instrs     : ((datum src) ...)
;; -> (values reads writes diags)
(define (asm-check bind-id fixed name->mode effects instrs
                    #:srcloc [default-loc #f])
  (define ds '())
  (define (diag! msg form)
    (set! ds (cons (make-diagnostic 'asm-verify msg form
                                    #:srcloc default-loc)
                   ds)))
  (define-values (read-names write-names order required _scan-ds)
    (scan-instrs instrs diag!))

  ;; bind names are region-local and must not shadow a physical register
  (for/fold ([seen '()]) ([entry (in-list name->mode)])
    (define name (car entry))
    (when (member name seen)
      (diag! "asm bind duplicates an asm-name" name))
    (when (physical-register? name)
      (diag! "asm-name must not be a physical register" name))
    (cons name seen))

  ;; unknown asm-names
  (define (bound? name) (and (assoc name bind-id) #t))
  (for ([n (in-list (append read-names write-names))])
    (unless (bound? n)
      (diag! "asm name is not bound in this asm" n)))

  ;; mode / direction
  (for ([entry (in-list name->mode)])
    (define name (car entry))
    (define mode (cdr entry))
    (define read? (and (member name read-names) #t))
    (define written? (and (member name write-names) #t))
    (unless (memq mode valid-modes)
      (diag! "unknown asm binding mode" entry))
    (case mode
      [(in)
       (when written? (diag! "asm in binding is written" name))]
      [(out)
       (when read? (diag! "asm out binding is read" name))
       (unless written? (diag! "asm out binding is never written" name))]
      [(inout)
       (unless written? (diag! "asm inout binding is never written" name))]
      [(temp) (void)]
      [else (void)]))

  ;; temp must be defined before each read
  (for/fold ([defined '()]) ([entry (in-list order)])
    (for ([r (in-list (car entry))])
      (define mode (asm-name-mode r name->mode))
      (when (and (eq? mode 'temp) (not (member r defined)))
        (diag! "asm temp is read before it is defined" r)))
    (append (cadr entry) defined))

  ;; fixed
  (define (valid-fixed-entry? f)
    (and (list? f)
         (= 2 (length f))
         (symbol? (car f))
         (symbol? (cadr f))))
  (for/fold ([seen-pregs '()] [seen-names '()]) ([f (in-list fixed)])
    (cond
      [(not (valid-fixed-entry? f))
       (diag! "asm fixed-reg must be (asm-name preg)" f)
       (values seen-pregs seen-names)]
      [else
       (define name (car f))
       (define preg (cadr f))
       (define mode (asm-name-mode name name->mode))
       (unless (eq? mode 'temp)
         (diag! "asm fixed-reg is only allowed on temp" f))
       (unless (valid-fixed-preg? preg)
         (diag! "asm fixed-reg needs a non-ABI GPR x3..x31" f))
       (when (member preg seen-pregs)
         (diag! "asm fixed-reg duplicates a physical register" f))
       (when (member name seen-names)
         (diag! "asm fixed-reg duplicates an asm-name" f))
       (values (cons preg seen-pregs) (cons name seen-names))]))

  ;; effects
  (for ([e (in-list effects)])
    (unless (memq e known-effects)
      (diag! "unknown asm effect" e)))
  (for ([e (in-list required)])
    (unless (memq e effects)
      (diag! "asm effects do not cover the raw instructions" e)))

  ;; Map to vreg ids, then add fixed temps as writes.  `reads` is the
  ;; upward-exposed set (read before first write inside the asm).
  (define read-ids
    (asm-names->ids bind-id (exposed-read-names order)))
  (define write-ids
    (append (asm-names->ids bind-id write-names)
            (fixed-bound-ids bind-id fixed)))
  (define writes* (sorted-unique-ids write-ids))
  (define reads* (sorted-unique-ids read-ids))
  (values reads* writes* (reverse ds)))

;; ---------------------------------------------------------------------------
;; public

;; Same contract as the design page: reads / writes / required effects.
;; Diagnostics are available through `asm-check`; this entry is for callers
;; that already validated the form.
(define (asm-analysis bind-id fixed instrs)
  (define-values (read-names write-names order required _ds)
    (scan-instrs instrs (lambda (_msg _form) (void))))
  (define reads*
    (sorted-unique-ids
     (asm-names->ids bind-id (exposed-read-names order))))
  (define writes*
    (sorted-unique-ids
     (append (asm-names->ids bind-id write-names)
             (fixed-bound-ids bind-id fixed))))
  (values reads* writes* required))
