#lang racket/base

;; asm-region 校验：bind / fixed / effects / 物理寄存器边界。

(provide validate-region
         default-effect-tags)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../core/api.rkt"
         "region-model.rkt")

(define (errorf fmt . args) (apply error 'asm-region-validate fmt args))

(define known-effects
  '(:memory-read :memory-write :memory :trap
    :csr-read :csr-write :csr))

(define (gpr-name? x)
  (and (symbol? x)
       (regexp-match? #rx"^x([0-9]|[12][0-9]|3[01])$" (symbol->string x))))

(define (reserved-fixed? x)
  (memq x '(x0 x1 x2)))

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

;; 独立原型的默认 effect 回调：只识别最基础的指令，真实接入时由 backend 注入。
(define (default-effect-tags instr)
  (match instr
    [(list 'li d _) (values '() (list d) '())]
    [(list 'move d s) (values (list s) (list d) '())]
    [(list 'add d a b) (values (list a b) (list d) '())]
    [(list 'sub d a b) (values (list a b) (list d) '())]
    [(list 'load size d addr off)
     (values (list addr off) (list d) '(:memory-read))]
    [(list 'store size addr off s)
     (values (list addr off s) '() '(:memory-write))]
    [(list 'amo _ _ _) (values '() '() '(:memory-read :memory-write))]
    [_ (errorf "default effect function does not know instruction: ~a" instr)]))

(define (validate-region r
                         #:effects [effect-fn default-effect-tags]
                         #:physical-register? [physical-register? (lambda (_x) #f)]
                         #:normalize-preg [normalize values])
  (define id (ar-region-id r))
  (define binds (ar-region-binds r))
  (define fixed (ar-region-fixed r))
  (define effects (ar-region-effects r))

  (for ([e (in-list effects)])
    (unless (memq e known-effects)
      (errorf "unknown asm effect: ~a" e)))

  ;; 1. bind
  (define vregs (make-hash))
  (for ([b (in-list binds)])
    (match-define (ar-bind name mode source type) b)
    (unless (symbol? name) (errorf "vreg name must be a symbol: ~a" name))
    (when (physical-register? name)
      (errorf "vreg ~a shadows a physical register" name))
    (unless (memq mode '(in out inout temp)) (errorf "bad bind mode ~a" mode))
    (when (hash-has-key? vregs name) (errorf "duplicate vreg ~a" name))
    (when (and (eq? mode 'temp) source)
      (errorf "temp vreg ~a must not have a boundary source" name))
    (when (and (not (eq? mode 'temp)) (not source))
      (errorf "bound vreg ~a needs a boundary source" name))
    (hash-set! vregs name #t))

  ;; 2. fixed
  (define fixed-map (make-hash))
  (define fixed-pregs (make-hash))
  (for ([f (in-list fixed)])
    (match-define (ar-fixed name preg) f)
    (unless (hash-has-key? vregs name)
      (errorf "fixed-reg for unknown vreg ~a" name))
    (when (hash-has-key? fixed-map name)
      (errorf "duplicate fixed-reg for vreg ~a" name))
    (define p (normalize preg))
    (unless (gpr-name? p)
      (errorf "fixed-reg ~a: ~a is not a GPR" name p))
    (when (reserved-fixed? p)
      (errorf "fixed-reg ~a: ~a is reserved" name p))
    (when (hash-has-key? fixed-pregs p)
      (errorf "two vregs fixed to ~a" p))
    (hash-set! fixed-pregs p name)
    (hash-set! fixed-map name p))

  ;; 3. instructions
  (define defined (make-hash))
  (for ([b (in-list binds)]
        #:when (memq (ar-bind-mode b) '(in inout)))
    (hash-set! defined (ar-bind-name b) #t))
  (for ([(name _p) (in-hash fixed-map)])
    (hash-set! defined name #t))

  (define written (make-hash))
  (define out (for/hash ([b (in-list binds)]
                         #:when (memq (ar-bind-mode b) '(out inout)))
                (values (ar-bind-name b) #t)))

  (define instrs*
    (for/list ([ai (in-list (ar-region-instrs r))])
      (define i (asm-instr-datum ai))
      (define head (and (pair? i) (car i)))
      (when (memq head '(b j beq bne blt bge bltu bgeu
                         jal jalr jr call ret
                         c.j c.jal c.jr c.jalr c.beqz c.bnez c.ret
                         mret sret uret dret mnret))
        (errorf "asm region must be straight-line; forbidden instruction ~a" i))
      (let-values ([(reads writes required) (effect-fn i)])
        (check-effects! effects required i)
        ;; 指令里只能出现 vreg；物理寄存器只能出现在 fixed 声明里。
        ;; x0 是常量零，允许。
        (for ([x (in-list (append reads writes))])
          (when (and (physical-register? x) (not (eq? x 'x0)))
            (errorf "asm instruction ~a uses raw physical register ~a" i x)))
        (for ([x (in-list reads)])
          (unless (hash-has-key? defined x)
            (errorf "vreg ~a read before definition" x)))
        (for ([x (in-list writes)])
          (hash-set! defined x #t)
          (hash-set! written x #t))
        (ar-instr i reads writes required (asm-instr-src ai)))))
  (for ([name (in-hash-keys out)])
    (unless (hash-has-key? written name)
      (errorf "out/inout vreg ~a is not written in region" name)))

  ;; fixed-reg 默认存活到 region 结束：不分析它的最后使用点。
  ;; 这样 fixed vreg 覆盖整个 region，其它 vreg 不会复用该物理寄存器。
  (define end-live
    (remove-duplicates (append (hash-keys out) (hash-keys fixed-map))))
  (ar-checked-region id binds fixed effects instrs* end-live))
