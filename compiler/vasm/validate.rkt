#lang racket/base

;; vasm 直线块校验（0011 §5.6）

(provide validate-asm-block)

(require racket/list
         racket/match
         "model.rkt")

(define (errorf fmt . args) (apply error 'vasm-validate fmt args))

(define forbidden-heads
  '(b j beq bne blt bge bltu bgeu beqz bnez blez bgez bltz bgtz
    jal jalr jr call ret))

(define (validate-asm-block bind-entries effects instrs
                            #:effects [effect-fn #f]
                            #:normalize-preg [normalize values]
                            #:initial-defined [initial-defined '()])
  (unless effect-fn (errorf "validate-asm-block needs #:effects"))
  (define vregs (make-hash))
  (define binds-rev '())
  (for ([e (in-list bind-entries)])
    (match e
      [(list name mode source type)
       (unless (symbol? name) (errorf "vreg name must be a symbol: ~a" name))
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
          (when (hash-has-key? fixed-pregs p)
            (errorf "two vregs fixed to ~a" p))
          (hash-set! fixed-pregs p v)
          (hash-set! fixed v p)
          ;; fixed-reg 让 vreg 在入口就拥有物理寄存器的当前值。
          (hash-set! defined v #t)]
         [_ (errorf "bad fixed-reg: ~a" i)])]
      [else
       (let-values ([(reads writes) (effect-fn i)])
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
