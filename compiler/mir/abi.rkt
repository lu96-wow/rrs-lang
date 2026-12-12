#lang racket/base

;; MIR ABI 展开：call / tailcall -> 显式 frame setup、参数复制、call-jump。
;;
;; 展开后 MIR 不再有 call/tailcall macro；call-jump / tailjump 是 barrier 点，
;; 由后续 barrier save/restore、RA、emit 处理。

(provide expand-mir-abi
         expand-mir-code-abi)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "mir.rkt")

(define (errorf fmt . args) (apply error 'mir-abi fmt args))

(define word-type (int-type-by-name 's64))

(define (all-instrs c)
  (append*
   (for/list ([b (in-list (mir-code-blocks c))])
     (append (mir-block-instrs b)
             (if (mir-block-term b) (list (mir-block-term b)) '())))))

(define (max-vreg-id c)
  (for/fold ([m -1]) ([i (in-list (all-instrs c))])
    (for/fold ([m m]) ([v (in-list (mir-instr-vregs i))])
      (max m (mir-vreg-id v)))))

(define (mir-type->type x)
  (and (m-type? x) (m-type-t x)))

(define (aggregate-type? t)
  (and t (or (type-struct? t) (type-array? t))))

(define (label-chain c id)
  (append (mir-code-label c) (list 'l id)))

(define (callee-of by-sym s)
  (or (hash-ref by-sym s #f)
      (errorf "call to unknown code: ~a" s)))

(define (expand-mir-code-abi c by-sym)
  (define size (frame-layout-size (mir-code-layout c)))
  (define next-id (box (add1 (max-vreg-id c))))
  (define (new-temp!)
    (define id (unbox next-id))
    (set-box! next-id (add1 id))
    (mir-vreg id 'temp 'gpr #f #f #f #f (format "t:~a" id)))
  (define (reg p) (m-preg p))
  (define (imm n) (m-imm n))
  (define (sym x) (m-sym x))
  (define (store-type t) (m-type t))

  ;; 目标帧中复制一个实参。
  (define (copy-arg! out target-base target-off param-type rand src origin)
    (cond
      [(aggregate-type? param-type)
       (define src-addr (new-temp!))
       (define dst-addr (new-temp!))
       (define out1
         (cons (mir-instr 'lea-frame (list (m-vreg src-addr) rand) src origin) out))
       (define out2
         (cons (mir-instr 'lea (list (m-vreg dst-addr) target-base (imm target-off)) src origin)
               out1))
       (cons (mir-instr 'copy-bytes
                        (list (m-vreg dst-addr) (m-vreg src-addr)
                              (imm (type-size param-type)))
                        src origin)
             out2)]
      [else
       (define tmp (new-temp!))
       (define out1
         (cond
           [(m-vreg? rand)
            (cons (mir-instr 'mov (list (m-vreg tmp) rand) src origin) out)]
           [(m-frame? rand)
            (cons (mir-instr 'load
                             (list (store-type param-type) (m-vreg tmp) rand (imm 0))
                             src origin)
                  out)]
           [(m-imm? rand)
            (cons (mir-instr 'li (list (m-vreg tmp) rand) src origin) out)]
           [else (errorf "bad call rand: ~a" rand)]))
       (cons (mir-instr 'store
                        (list (store-type param-type) target-base (imm target-off)
                              (m-vreg tmp))
                        src origin)
             out1)]))

  (define (copy-args! out target-base callee rands src origin)
    (for/fold ([out out])
              ([rand (in-list rands)]
               [p (in-list (mir-code-param-slots callee))])
      (copy-arg! out target-base (slot-off p) (slot-type p) rand src origin)))

  ;; 建目标帧：t0 = s11 + caller-size；SFP[0/1/2] 写入。
  (define (frame-setup! out callee ret-id src origin)
    (define nf (new-temp!))
    (define t1 (new-temp!))
    (define out1
      (cons (mir-instr 'binop
                       (list 'add (m-vreg nf) (reg 's11) (imm size))
                       src origin)
            out))
    (define out2
      (cons (mir-instr 'li
                       (list (m-vreg t1) (sym (label-chain c ret-id)))
                       src origin)
            out1))
    (define out3
      (cons (mir-instr 'store
                       (list (store-type word-type) (m-vreg nf) (imm 0) (m-vreg t1))
                       src origin)
            out2))
    (define out4
      (cons (mir-instr 'li
                       (list (m-vreg t1) (sym (append (mir-code-label callee) '(layout))))
                       src origin)
            out3))
    (define out5
      (cons (mir-instr 'store
                       (list (store-type word-type) (m-vreg nf) (imm 8) (m-vreg t1))
                       src origin)
            out4))
    (define out6
      (cons (mir-instr 'binop
                       (list 'sub (m-vreg t1) (reg 's11) (reg 's7))
                       src origin)
            out5))
    (define out7
      (cons (mir-instr 'store
                       (list (store-type word-type) (m-vreg nf) (imm 16) (m-vreg t1))
                       src origin)
            out6))
    (values out7 nf))

  (define (expand-call i)
    (match-define (list dst dst-type sym* rands ret-id*) (mir-instr-args i))
    (define ret-id (m-label-id ret-id*))
    (define src (mir-instr-src i))
    (define origin (mir-instr-origin i))
    (define callee (callee-of by-sym (m-sym-s sym*)))
    (define-values (out0 nf) (frame-setup! '() callee ret-id src origin))
    (define out1 (copy-args! out0 (m-vreg nf) callee rands src origin))
    ;; s11 = new frame
    (define out2
      (cons (mir-instr 'mov (list (reg 's11) (m-vreg nf)) src origin) out1))
    (define out3
      (cons (mir-instr 'call-jump (list (sym (mir-code-label callee))) src origin)
            out2))
    ;; 返回 label 必须在返回值搬移之前：callee 返回到 label，然后 caller
    ;; 才能从 a0 写 dst。select 已有的同名 label 在 block 展开时跳过。
    (define out4
      (cons (mir-instr 'label (list (m-label ret-id)) src origin) out3))
    ;; 标量返回值在 a0；聚合返回已经由 callee 写入 hidden sret。
    (define dst-ty (mir-type->type dst-type))
    (define out5
      (cond
        [(or (not dst) (aggregate-type? dst-ty)) out4]
        [(m-vreg? dst)
         (cons (mir-instr 'mov (list dst (reg 'a0)) src origin) out4)]
        [(m-frame? dst)
         (cons (mir-instr 'store
                          (list (store-type dst-ty) dst (imm 0) (reg 'a0))
                          src origin)
               out4)]
        [else (errorf "bad call dst: ~a" dst)]))
    (values (reverse out5) ret-id))

  (define (expand-tailcall-term t)
    (match-define (list sym* rands ret-id*) (mir-instr-args t))
    (define ret-id (m-label-id ret-id*))
    (define src (mir-instr-src t))
    (define origin (mir-instr-origin t))
    (define callee (callee-of by-sym (m-sym-s sym*)))
    (define target-size (frame-layout-size (mir-code-layout callee)))
    (cond
      [(<= target-size size)
       ;; 原地重建：只覆盖本帧 layout 指针，参数复制到当前帧。
       (define t1 (new-temp!))
       (define out0
         (cons (mir-instr 'li
                          (list (m-vreg t1) (sym (append (mir-code-label callee) '(layout))))
                          src origin)
               '()))
       (define out1
         (cons (mir-instr 'store
                          (list (store-type word-type) (reg 's11) (imm 8) (m-vreg t1))
                          src origin)
               out0))
       (define out2 (copy-args! out1 (reg 's11) callee rands src origin))
       (values (reverse out2)
               (mir-instr 'tailjump (list (sym (mir-code-label callee))) src origin))]
      [else
       ;; 目标帧更大：普通调用 + 当前帧返回（语义仍是尾调用）。
       (define-values (out0 nf) (frame-setup! '() callee ret-id src origin))
       (define out1 (copy-args! out0 (m-vreg nf) callee rands src origin))
       (define out2
         (cons (mir-instr 'mov (list (reg 's11) (m-vreg nf)) src origin) out1))
       (define out3
         (cons (mir-instr 'call-jump (list (sym (mir-code-label callee))) src origin)
               out2))
       (define out4
         (cons (mir-instr 'label (list (m-label ret-id)) src origin) out3))
       (values (reverse out4)
               (mir-instr 'ret (list #f #f) src origin))]))

  (define (expand-instrs xs)
    ;; 返回展开后的 forward 指令列表。call 展开会自带 ret label；
    ;; 原来的同名 label 跳过，避免重复。
    (let loop ([xs xs] [out '()])
      (cond
        [(null? xs) out]
        [else
         (define i (car xs))
         (case (mir-instr-op i)
           [(call)
            (define-values (is skip-id) (expand-call i))
            (define rest
              (if (and (pair? (cdr xs))
                       (let ([n (cadr xs)])
                         (and (mir-instr? n)
                              (eq? (mir-instr-op n) 'label)
                              (= (m-label-id (car (mir-instr-args n))) skip-id))))
                  (cddr xs)
                  (cdr xs)))
            (loop rest (append out is))]
           [else (loop (cdr xs) (append out (list i)))])])))

  (define blocks
    (for/list ([b (in-list (mir-code-blocks c))])
      (define body (expand-instrs (mir-block-instrs b)))
      (define-values (pre term)
        (cond
          [(and (mir-block-term b)
                (eq? (mir-instr-op (mir-block-term b)) 'tailcall))
           (expand-tailcall-term (mir-block-term b))]
          [else (values '() (mir-block-term b))]))
      (mir-block (mir-block-label b)
                 (append body pre)
                 term
                 (mir-block-src b))))

  (define max-after (unbox next-id))
  (struct-copy mir-code c [blocks blocks]))

(define (expand-mir-abi m)
  (define by-sym (for/hash ([c (in-list (mir-module-codes m))])
                   (values (mir-code-sym c) c)))
  (mir-module (mir-module-path m)
              (mir-module-globals m)
              (for/list ([c (in-list (mir-module-codes m))])
                (expand-mir-code-abi c by-sym))))
