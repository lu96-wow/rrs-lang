#lang racket/base

;; call / asm / safepoint 前后的 live value save/restore。
;;
;; 这一步在 RA 之前执行：它把 vreg 的生命期在 barrier 处切开，
;; 使 RA 不需要在分配后再按 home 表补 clobber spill。

(provide insert-barrier-saves
         insert-barrier-saves-module)

(require racket/list
         racket/match
         "../common/api.rkt"
         "mir.rkt"
         "liveness.rkt")

(define (errorf fmt . args) (apply error 'mir-barrier fmt args))

(define (barrier-op? op)
  (memq op '(call call-jump safepoint)))

(define (save-restore-src i)
  (or (mir-instr-src i) #f))

(define (savable-vregs live-after defs)
  (define vs
    (for/list ([k (in-hash-keys live-after)]
               #:when (and (mir-vreg? k)
                           (not (hash-has-key? defs k))
                           (mir-vreg-has-backup? k)
                           (not (eq? (mir-vreg-kind k) 'scratch))
                           (not (eq? (mir-vreg-kind k) 'fixed))))
      k))
  (sort vs < #:key mir-vreg-id))

(define (insert-barrier-saves c)
  (define lv (mir-liveness c))
  (define pos-of (make-hasheq))
  (for ([p (in-vector (mir-liveness-info-positions lv))])
    (hash-set! pos-of (mir-position-instr p) (mir-position-idx p)))
  (define live-after (mir-liveness-info-live-after lv))

  (define (barrier-saves i)
    (define pos (hash-ref pos-of i #f))
    (unless pos (errorf "barrier has no liveness position"))
    (define-values (_u d) (mir-instr-use-def i))
    (define defs (for/hash ([x (in-list d)]) (values x #t)))
    (savable-vregs (vector-ref live-after pos) defs))

  (define (save-instr v src origin)
    (mir-instr 'save (list (m-vreg v) (mir-vreg-backup v)) src origin))
  (define (restore-instr v src origin)
    (mir-instr 'restore (list (m-vreg v) (mir-vreg-backup v)) src origin))

  (define (rewrite-instrs instrs)
    ;; 返回新的 instrs。call 的 restore 放在紧跟的 label 后面。
    (let loop ([xs instrs] [out '()])
      (cond
        [(null? xs) (reverse out)]
        [else
         (define i (car xs))
         (cond
           [(and (mir-instr? i) (barrier-op? (mir-instr-op i)))
            (define vs (barrier-saves i))
            (define src (save-restore-src i))
            (define saves (for/list ([v (in-list vs)])
                            (save-instr v src (mir-instr-origin i))))
            (cond
              [(memq (mir-instr-op i) '(call call-jump))
               ;; select 在 call 后面放了 ret label；restore 必须在 label 之后。
               (define next (and (pair? (cdr xs)) (cadr xs)))
               (define label? (and next (mir-instr? next)
                                   (eq? (mir-instr-op next) 'label)))
               (define restores (for/list ([v (in-list vs)])
                                  (restore-instr v src (mir-instr-origin i))))
               (if label?
                   (loop (cddr xs)
                         (append (reverse restores)
                                 (list next)
                                 (list i)
                                 (reverse saves)
                                 out))
                   (loop (cdr xs)
                         (append (reverse restores)
                                 (list i)
                                 (reverse saves)
                                 out)))]
              [else
               (define restores (for/list ([v (in-list vs)])
                                   (restore-instr v src (mir-instr-origin i))))
               (loop (cdr xs)
                     (append (reverse restores)
                             (list i)
                             (reverse saves)
                             out))])]
           [else (loop (cdr xs) (cons i out))])])))

  (define blocks
    (for/list ([b (in-list (mir-code-blocks c))])
      (define new-instrs (rewrite-instrs (mir-block-instrs b)))
      (define t (mir-block-term b))
      ;; tailcall 是 term，不返回，不做 restore。其它 term 没有 barrier。
      (mir-block (mir-block-label b) new-instrs t (mir-block-src b))))

  (struct-copy mir-code c [blocks blocks]))

(define (insert-barrier-saves-module m)
  (mir-module (mir-module-path m)
              (mir-module-globals m)
              (for/list ([c (in-list (mir-module-codes m))])
                (insert-barrier-saves c))))
