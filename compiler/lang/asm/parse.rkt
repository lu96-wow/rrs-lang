#lang racket/base

;; asm 表面语法 -> asm-module
;;
;;   (module boot asm
;;     (require rt)
;;     (provide start)
;;     (label start)
;;     (la s7 (layout-label arena))
;;     (addi s11 s7 64)
;;     (j boot))
;;
;; `(layout-label <name>)` 引用编译器生成的 boot data 标签；内部 label chain
;; 由 driver/compile-image 在装配 b-section 时解析。
;;
;; 第一版只支持扁平流 + 四种指令：
;;   (la   rd label)
;;   (li   rd imm)
;;   (addi rd rs imm)
;;   (add  rd rs rt)
;;   (j    label)
;;
;; label 解析：
;;   - 本 module 的 label 优先；
;;   - 其次查 require 进来的 label（imports: name -> label-chain）；
;;   - 显式 (a b c) 直接作为 label chain。
;;
;; 本地 label 的 chain = module path + label name。

(provide parse-asm-module)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "asm-module.rkt")

(define (err fmt . args)
  (apply error 'asm (string-append "asm: " fmt) args))

(define (path-list p) (if (symbol? p) (list p) p))

(define (label-chain? x)
  (and (list? x) (pair? x) (andmap symbol? x)))

;; provides : raw provide specs（scan 后的列表）
;; imports  : hash name -> label-chain
(define (parse-asm-module path body provides imports)
  (define p (path-list path))
  (define forms body)

  ;; 1) 本地 label 定义。先收集，保证前向引用。
  (define local (make-hash))
  (for ([d (in-list forms)])
    (match d
      [(list 'label name)
       (unless (symbol? name) (err "label name must be a symbol: ~a" name))
       (when (eq? name 'text)
         (err "asm label `text` is reserved for the section head"))
       (when (hash-has-key? local name)
         (err "duplicate asm label ~a" name))
       (hash-set! local name (append p (list name)))]
      [_ (void)]))

  (define (resolve-label name)
    (or (hash-ref local name #f)
        (hash-ref imports name #f)
        (err "asm: unbound label ~a" name)))

  (define (layout-label-form? x)
    (and (pair? x) (eq? (car x) 'layout-label)))

  (define (resolve-lref x)
    (cond
      [(symbol? x) (resolve-label x)]
      [(layout-label-form? x)
       (unless (and (list? x) (= 2 (length x)) (symbol? (cadr x)))
         (err "bad layout-label: ~a" x))
       x]
      [(label-chain? x) x]
      [else (err "asm: bad label reference ~a" x)]))

  (define (formal-reg? x) (symbol? x))

  (define (parse-instr op args)
    (case op
      [(la)
       (match args
         [(list rd lref)
          (unless (formal-reg? rd) (err "la: destination must be a register: ~a" rd))
          (list 'la-pcrel rd (resolve-lref lref))]
         [_ (err "la expects (la rd label): ~a" (cons op args))])]
      [(li)
       (match args
         [(list rd imm)
          (unless (formal-reg? rd) (err "li: destination must be a register: ~a" rd))
          (unless (exact-integer? imm) (err "li: immediate must be an integer: ~a" imm))
          (list 'li rd imm)]
         [_ (err "li expects (li rd imm): ~a" (cons op args))])]
      [(addi)
       (match args
         [(list rd rs imm)
          (unless (formal-reg? rd) (err "addi: destination must be a register: ~a" rd))
          (unless (formal-reg? rs) (err "addi: source must be a register: ~a" rs))
          (unless (exact-integer? imm) (err "addi: immediate must be an integer: ~a" imm))
          (list 'addi rd rs imm)]
         [_ (err "addi expects (addi rd rs imm): ~a" (cons op args))])]
      [(add)
       (match args
         [(list rd rs rt)
          (unless (formal-reg? rd) (err "add: destination must be a register: ~a" rd))
          (unless (formal-reg? rs) (err "add: source must be a register: ~a" rs))
          (unless (formal-reg? rt) (err "add: source must be a register: ~a" rt))
          (list 'add rd rs rt)]
         [_ (err "add expects (add rd rs rt): ~a" (cons op args))])]
      [(j)
       (match args
         [(list target) (list 'j (resolve-lref target))]
         [_ (err "j expects (j label): ~a" (cons op args))])]
      [else (err "unsupported asm instruction: ~a" (cons op args))]))

  ;; 2) 按 label 切块；body 必须以 (label …) 开始。
  (define blocks-rev '())
  (define cur-label #f)
  (define cur-instrs '())
  (define (finish-block!)
    (when cur-label
      (set! blocks-rev (cons (asm-block cur-label (reverse cur-instrs)) blocks-rev)))
    (set! cur-instrs '()))
  (for ([d (in-list forms)])
    (match d
      [(list 'label name)
       (finish-block!)
       (set! cur-label (hash-ref local name))]
      [(list op args ...)
       (unless cur-label (err "asm instructions must follow a (label …): ~a" d))
       (set! cur-instrs (cons (parse-instr op args) cur-instrs))]
      [_ (err "bad asm form: ~a" d)]))
  (finish-block!)
  (when (null? blocks-rev)
    (err "asm module needs at least one (label …) and instruction"))

  ;; 3) provide：只允许本地 label。
  (define provided
    (for/list ([spec (in-list provides)])
      (define name
        (cond
          [(symbol? spec) spec]
          [(match spec [(list 'label n) n] [_ #f])]
          [else (err "bad asm provide spec: ~a" spec)]))
      (unless (symbol? name) (err "bad asm provide spec: ~a" spec))
      (unless (hash-has-key? local name)
        (err "asm provides undefined label ~a" name))
      name))
  (define seen-provide (make-hash))
  (for ([name (in-list provided)])
    (when (hash-has-key? seen-provide name)
      (err "duplicate asm provide ~a" name))
    (hash-set! seen-provide name #t))
  (define exports
    (for/hash ([name (in-list provided)])
      (values name (hash-ref local name))))

  (asm-module p exports (reverse blocks-rev)))
