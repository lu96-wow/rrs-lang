#lang racket/base

;; vasm 直线块校验（0011 §5.6）

(provide validate-asm-block)

(require racket/list
         racket/match
         "model.rkt")

(define (errorf fmt . args) (apply error 'vasm-validate fmt args))

;; 普通分支/跳转/调用/返回和压缩控制流都不能出现在直线 asm 块里。
;; 特权返回（mret/sret/...）也改变控制流，同样禁止。
(define forbidden-heads
  '(b j beq bne blt bge bltu bgeu bgt ble bgtu bleu
    beqz bnez blez bgez bltz bgtz
    jal jalr jr call ret
    c.j c.jal c.jr c.jalr c.beqz c.bnez c.ret
    mret sret uret dret mnret))

;; 当前 vasm 只有 GPR 一类寄存器。x1=ra、x2=sp、x0 是保留/零寄存器。
(define gpr-registers
  (map (lambda (n) (string->symbol (format "x~a" n)))
       (range 0 32)))

(define reserved-fixed-registers '(x0 x1 x2))

(define (check-fixed-register! v preg)
  (unless (memq preg gpr-registers)
    (errorf "fixed-reg ~a: ~a is not a general-purpose register" v preg))
  (when (memq preg reserved-fixed-registers)
    (errorf "fixed-reg ~a: ~a is reserved (x0/ra/sp)" v preg)))

(define (effect-covered? declared required)
  (case required
    [(:memory-read) (or (memq ':memory-read declared) (memq ':memory declared))]
    [(:memory-write) (or (memq ':memory-write declared) (memq ':memory declared))]
    [(:csr-read) (or (memq ':csr-read declared) (memq ':csr declared))]
    [(:csr-write) (or (memq ':csr-write declared) (memq ':csr declared))]
    [(:trap) (and (memq ':trap declared) #t)]
    [else #f]))

(define (check-effects! declared required instr)
  (for ([r (in-list required)])
    (unless (effect-covered? declared r)
      (errorf "asm instruction ~a requires effect ~a; declared effects: ~a"
              instr r declared))))

(define (validate-asm-block bind-entries effects instrs
                            #:effects effect-fn
                            #:physical-register? physical-register?
                            #:normalize-preg [normalize values]
                            #:initial-defined [initial-defined '()])
  ;; 声明必须在 parse 后是已知标签；这里再做一次，挡住直接调用 API 的入口。
  (for ([e (in-list effects)])
    (unless (memq e '(:memory-read :memory-write :memory :trap
                      :csr-read :csr-write :csr))
      (errorf "unknown asm effect: ~a" e)))
  (define vregs (make-hash))
  (define binds-rev '())
  (for ([e (in-list bind-entries)])
    (match e
      [(list name mode source type)
       (unless (symbol? name) (errorf "vreg name must be a symbol: ~a" name))
       (when (physical-register? name)
         (errorf "vreg ~a shadows a physical register; use a non-physical vreg name and fixed-reg" name))
       (unless (memq mode '(in out inout temp)) (errorf "bad vbind mode ~a" mode))
       (when (hash-has-key? vregs name) (errorf "duplicate vreg ~a" name))
       (define v (vreg name type))
       (hash-set! vregs name v)
       (set! binds-rev (cons (vbind v mode source) binds-rev))]
      [_ (errorf "bad bind entry: ~a" e)]))
  (define binds (reverse binds-rev))

  ;; 入口定义的 vreg：in/inout 绑定 + 跨 asm temp 的 initial-defined。
  (define defined (make-hash))
  (for ([b (in-list binds)]
        #:when (memq (vbind-mode b) '(in inout)))
    (hash-set! defined (vreg-name (vbind-vreg b)) #t))
  (for ([n (in-list initial-defined)])
    (hash-set! defined n #t))

  (define written (make-hash))
  (define fixed (make-hash))        ; vreg-name -> preg
  (define fixed-pregs (make-hash))  ; preg -> vreg-name，检测同块重复钉住
  (define out (for/hash ([b (in-list binds)]
                         #:when (memq (vbind-mode b) '(out inout)))
                (values (vreg-name (vbind-vreg b)) #t)))
  (define vins-rev '())
  (for ([i (in-list instrs)])
    (define head (and (pair? i) (car i)))
    (when (memq head forbidden-heads)
      (errorf "vasm block must be straight-line; forbidden instruction ~a" i))
    (cond
      [(eq? head 'fixed-reg)
       (match i
         [(list 'fixed-reg v preg)
          (unless (hash-has-key? vregs v) (errorf "fixed-reg for unknown vreg ~a" v))
          (define p (normalize preg))
          (check-fixed-register! v p)
          (when (hash-has-key? fixed-pregs p)
            (errorf "two vregs fixed to ~a" p))
          (hash-set! fixed-pregs p v)
          (hash-set! fixed v p)
          ;; fixed-reg 让 vreg 在入口就拥有物理寄存器的当前值。
          (hash-set! defined v #t)]
         [_ (errorf "bad fixed-reg: ~a" i)])]
      [else
       (let-values ([(reads writes required) (effect-fn i)])
         (check-effects! effects required i)
         ;; 指令里只能出现 vreg；物理寄存器只能经 fixed-reg 进入分配状态。
         ;; x0 是常量零，允许作为普通操作数出现（instruction-effects 通常已把它丢掉）。
         (for ([r (in-list (append reads writes))])
           (when (and (physical-register? r) (not (eq? r 'x0)))
             (errorf "asm instruction ~a uses raw physical register ~a; use a vreg and fixed-reg" i r)))
         (define r* (for/list ([r (in-list reads)] #:when (hash-has-key? vregs r)) r))
         (define w* (for/list ([w (in-list writes)] #:when (hash-has-key? vregs w)) w))
         (for ([r (in-list r*)])
           (unless (hash-has-key? defined r)
             (errorf "vreg ~a read before definition" r)))
         (for ([w (in-list w*)])
           (hash-set! defined w #t)
           (hash-set! written w #t))
         (set! vins-rev (cons (vinstr i reads writes) vins-rev)))]))
  (for ([v (in-list (hash-keys out))])
    (unless (hash-has-key? written v)
      (errorf "out/inout vreg ~a is not written in block" v)))
  (vblock vregs binds effects (reverse vins-rev) fixed))
