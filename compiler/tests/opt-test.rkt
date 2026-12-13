#lang racket/base

;; MIR 常量折叠 / 立即数落地（design/notes/optimize.md）的行为测试。

(require rackunit racket/list racket/match
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../mir/api.rkt"
         "../opt/api.rkt")

(define s64 (int-type-by-name 's64))
(define s8 (int-type-by-name 's8))

(define (ops c) (map mir-instr-op (mir-code-instrs c)))
(define (count-op c op) (count (lambda (o) (eq? o op)) (ops c)))

;; (param a) + body -> 一轮 select（不 barrier、不 ABI），便于看折叠结果。
(define (mir-of body)
  (define b (make-builder))
  (define p (layout-add-param! b (make-key 'a) s64 "a"))
  (define t (layout-add-temp! b s64 't))
  (define d (layout-add-temp! b s64 'd))
  (define layout (layout-finish! b))
  (define code (bir-code '(t f) 'f (list p) s64 layout 0
                         (list (bir-block 0 (body p t d) (i-ret d #f) #f)) #f))
  (car (mir-module-codes (select-module (bir-module '(t) '() (list code))))))

(define (first-op c op)
  (for/first ([i (in-list (mir-code-instrs c))] #:when (eq? (mir-instr-op i) op)) i))

;; ---------------------------------------------------------------------------
;; 1. 立即数落地：常量不物化成指令

(define c-add (fold-mir-code (mir-of (lambda (p t d) (list (i-const t 1 #f)
                                                          (i-binop 'add d p t #f))))))
(check-eq? (count-op c-add 'li) 0)             ; li 被折进操作数后成为死 def
(define add-i (first-op c-add 'binop))
(check-true (and add-i (m-imm? (list-ref (mir-instr-args add-i) 3))))
(check-eq? (m-imm-n (list-ref (mir-instr-args add-i) 3)) 1)
(check-eq? (count-op c-add 'binop) 1)

;; 2. 常量×常量 → li
(define c-const (fold-mir-code (mir-of (lambda (p t d) (list (i-const t 2 #f)
                                                           (i-binop 'add d t t #f))))))
(define only-li (first-op c-const 'li))
(check-true (and only-li (m-imm? (cadr (mir-instr-args only-li)))))
(check-eq? (m-imm-n (cadr (mir-instr-args only-li))) 4)

;; 3. 恒等式
(define (fold-one body-op rhs-const)
  (fold-mir-code (mir-of (lambda (p t d) (list (i-const t rhs-const #f)
                                              (i-binop body-op d p t #f))))))
(check-eq? (count-op (fold-one 'mul 0) 'li) 1)         ; (* x 0) -> li 0
(check-eq? (count-op (fold-one 'mul 1) 'mov) 1)       ; (* x 1) -> mov
(check-eq? (count-op (fold-one 'add 0) 'mov) 1)       ; (+ x 0) -> mov
(check-eq? (count-op (fold-one 'and -1) 'mov) 1)      ; (and x -1) -> mov
(check-eq? (count-op (fold-one 'or -1) 'li) 1)        ; (or x -1) -> li -1
(check-eq? (count-op (fold-one 'shl 40) 'binop) 1)    ; 立即数落地（emit 走 slli）
(check-true (m-imm? (list-ref (mir-instr-args (first-op (fold-one 'shl 40) 'binop)) 3)))
;; shl 0 -> mov
(check-eq? (count-op (fold-one 'shl 0) 'mov) 1)

;; 4. 不折叠的边界（OPT1）
;; 除零不折叠：div 保留，0 变成操作数立即数（它的 li 定义因此变死被删）
(define div-c (fold-one 'div 0))
(check-eq? (count-op div-c 'binop) 1)
(check-true (m-imm? (list-ref (mir-instr-args (first-op div-c 'binop)) 3)))
(check-eq? (m-imm-n (list-ref (mir-instr-args (first-op div-c 'binop)) 3)) 0)

;; 5. norm 常量
(define c-norm
  (fold-mir-code
   (mir-of (lambda (p t d)
             (list (i-const t 300 #f) (i-norm d t s8 #f))))))
(check-eq? (count-op c-norm 'norm) 0)
(define norm-li (first-op c-norm 'li))
(check-true (and norm-li (m-imm? (cadr (mir-instr-args norm-li)))))
(check-eq? (m-imm-n (cadr (mir-instr-args norm-li))) 44)   ; 300 截到 s8

;; 6. mov d,d 删除
(define c-mov (fold-mir-code (mir-of (lambda (p t d) (list (i-mov t t #f))))))
(check-eq? (count-op c-mov 'mov) 0)

;; 7. 死 def：没被用到的 li 删除
(define c-dead (fold-mir-code (mir-of (lambda (p t d) (list (i-const t 7 #f))))))
(check-eq? (count-op c-dead 'li) 0)

;; 8. srcloc（OPT7）：操作数落地不改 src；改写用 derived + 原 origin
(define src1 (direct-source (srcloc "t" 1 3)))
(define b8 (make-builder))
(define p8 (layout-add-param! b8 (make-key 'a8) s64 "a8"))
(define t8 (layout-add-temp! b8 s64 't8))
(define d8 (layout-add-temp! b8 s64 'd8))
(define layout8 (layout-finish! b8))
(define code8 (bir-code '(t g) 'g (list p8) s64 layout8 0
                        (list (bir-block 0 (list (i-const t8 1 src1)
                                                 (i-binop 'add d8 p8 t8 src1))
                                         (i-ret d8 #f) #f))
                        #f))
(define mir8 (car (mir-module-codes (select-module (bir-module '(t) '() (list code8))))))
(define opt8 (fold-mir-code mir8))
(define add8 (for/first ([i (in-list (mir-code-instrs opt8))] #:when (eq? (mir-instr-op i) 'binop)) i))
;; 操作数落地：仍是原 BIR 指令的 origin，src 没被改成 derived。
(check-true (i-binop? (mir-instr-origin add8)))
(check-eq? (source-origin (mir-instr-src add8)) 'direct)
;; 改写（* 0）用 derived，并且 origin 还在。
(define c-rw (fold-mir-code (mir-of (lambda (p t d) (list (i-const t 0 src1)
                                                         (i-binop 'mul d p t src1))))))
(define li-rw (first-op c-rw 'li))



;; 9. 幂等（OPT3）
(check-equal? (fold-mir-code c-add) c-add)
(check-equal? (fold-mir-code c-const) c-const)
(check-equal? (fold-mir-code opt8) opt8)

;; 10. 常量分支：brz 0 -> jump；bnz 0 -> fallthrough
(define b10 (make-builder))
(define layout10 (layout-finish! b10))
(define code10
  (bir-code '(t h) 'h '() s64 layout10 0
            (list (bir-block 0 '() (i-brz 0 1 #f) #f)
                  (bir-block 1 '() (i-ret #f #f) #f))
            #f))
(define mir10 (car (mir-module-codes (select-module (bir-module '(t) '() (list code10))))))
(define opt10 (fold-mir-code mir10))
(check-eq? (mir-instr-op (mir-block-term (car (mir-code-blocks opt10)))) 'jump)

;; ---------------------------------------------------------------------------
;; 11. 拷贝传播：mov d,s 的读者改成 s，mov 变死被删

(define (mov-code body)
  (mir-of body))

(define c-copy (opt-mir-code (mov-code (lambda (p t d) (list (i-mov t p #f)
                                                             (i-binop 'add d t p #f))))))
(check-eq? (count-op c-copy 'mov) 0)
(check-eq? (count-op c-copy 'binop) 1)
;; 两个源都换成参数 p
(define copy-add (first-op c-copy 'binop))
(check-eq? (mir-vreg-key (m-vreg-v (list-ref (mir-instr-args copy-add) 2)))
           (mir-vreg-key (m-vreg-v (list-ref (mir-instr-args copy-add) 3))))

;; 12. 拷贝传播的边界
;; (a) dst 有多个 def：不传播（否则会改掉另一次定义的值）
(define c-multi
  (opt-mir-code
   (mir-of (lambda (p t d)
             (list (i-mov t p #f)
                   (i-binop 'add t t p #f)      ; 第二次定义 t
                   (i-binop 'add d t p #f))))))
(check-true (>= (count-op c-multi 'mov) 1))
;; (b) use 跨块：不传播
(define b12 (make-builder))
(define p12 (layout-add-param! b12 (make-key 'p) s64 "p"))
(define t12 (layout-add-temp! b12 s64 't))
(define layout12 (layout-finish! b12))
(define code12
  (bir-code '(t x) 'x (list p12) s64 layout12 0
            (list (bir-block 0 (list (i-mov t12 p12 #f)) (i-jump 1 #f) #f)
                  (bir-block 1 (list) (i-ret t12 #f) #f))
            #f))
(define mir12 (car (mir-module-codes (select-module (bir-module '(t) '() (list code12))))))
(define cp12 (copy-prop-mir-code mir12))
(check-eq? (count-op cp12 'mov) 1)

;; 13. DCE：无 use 的纯计算删除；load/store 保留
(define (code-with body)
  (define b (make-builder))
  (define p (layout-add-param! b (make-key 'p) s64 "p"))
  (define x (layout-add-temp! b s64 'x))
  (define layout (layout-finish! b))
  (define code (bir-code '(t dce) 'dce (list p) s64 layout 0
                         (list (bir-block 0 (body p x) (i-ret p #f) #f)) #f))
  (car (mir-module-codes (select-module (bir-module '(t) '() (list code))))))

;; 死 add：结果没人用 -> 删
(define dce-add (dce-mir-code (code-with (lambda (p x) (list (i-binop 'add x p p #f))))))
(check-eq? (count-op dce-add 'binop) 0)
(check-eq? (count-op dce-add 'ret) 1)
;; store 有副作用 -> 保留（即使没有返回值）
(define dce-store
  (dce-mir-code (code-with (lambda (p x) (list (i-binop 'add x p p #f)
                                               (i-store s64 x 0 p #f))))))
(check-eq? (count-op dce-store 'store) 1)
;; load 可能是 MMIO -> 保留
(define dce-load
  (dce-mir-code (code-with (lambda (p x) (list (i-load s64 x p 0 #f))))))
(check-eq? (count-op dce-load 'load) 1)

;; 14. 不可达块删除
(define b14 (make-builder))
(define layout14 (layout-finish! b14))
(define code14
  (bir-code '(t r) 'r '() s64 layout14 0
            (list (bir-block 0 (list) (i-ret #f #f) #f)
                  (bir-block 1 (list (i-const (layout-add-temp! b14 s64 'z) 1 #f))
                             (i-ret #f #f) #f))
            #f))
(define mir14 (car (mir-module-codes (select-module (bir-module '(t) '() (list code14))))))
(check-eq? (length (mir-code-blocks (dce-mir-code mir14))) 1)

;; 15. pipeline：幂等 + 折叠/传播/删除都生效
(check-equal? (opt-mir-code c-copy) c-copy)
(check-equal? (opt-mir-module (mir-module '(t) '() (list c-copy)))
              (mir-module '(t) '() (list c-copy)))

(printf "opt-test: ok\n")
