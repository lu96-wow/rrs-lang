#lang racket/base

;; rt inline asm surface parsing.

(provide parse-asm)

(require racket/list
         racket/match
         "../../compiler/common/api.rkt"
         "../datum.rkt"
         "../errors.rkt"
         "context.rkt")

;; ---------------------------------------------------------------------------
;; asm

(define (parse-asm c s src)
  (match (syntax-list-elements s)
    [(list _ bind-form effects-form instr ...)
     (define binds (parse-asm-bind c bind-form src))
     (define effects (parse-asm-effects effects-form src))
     (define-values (fixed-rev instrs-rev)
       (for/fold ([fixed-rev '()] [instrs-rev '()]) ([i (in-list instr)])
         (define h (syntax-head-symbol i))
         (cond
           [(eq? h 'fixed-reg)
            (match (syntax-list-elements i)
              [(list _ v preg)
               (unless (and (identifier? v)
                            (or (identifier? preg) (symbol? (stx-e preg))))
                 (rt-fail 'rt-parse "bad fixed-reg" (stx->datum i) (src-of i src)))
               (values (cons (list (stx-e v) (stx-e preg)) fixed-rev)
                       instrs-rev)]
              [_ (rt-fail 'rt-parse "bad fixed-reg" (stx->datum i) (src-of i src))])]
           [else
            (values fixed-rev
                    (cons (list (stx->datum i) (src-of i src)) instrs-rev))])))
     (ast-asm src #f binds (reverse fixed-rev) effects (reverse instrs-rev))]
    [_ (rt-fail 'rt-parse "bad asm" (stx->datum s) src)]))

(define (parse-asm-bind c bind-form src)
  (match (syntax-list-elements bind-form)
    [(list _ entries)
     (define es (syntax-list-elements entries))
     (for/list ([entry (in-list (or es '()))])
       (define ee (syntax-list-elements entry))
       (cond
         [(and ee (eq? (stx-e (car ee)) 'temp))
          (match ee
            [(list _ v tform)
             (unless (identifier? v)
               (rt-fail 'rt-parse "asm temp vreg must be an identifier"
                        (stx->datum v) (src-of entry src)))
             ;; Surface syntax is `(temp name (type))`; also accept a bare type.
             (define te (syntax-list-elements tform))
             (define tform* (if (and te (= (length te) 1)) (car te) tform))
             (list (stx-e v) 'temp #f (parse-type-in c tform*))]
            [_ (rt-fail 'rt-parse "bad asm temp bind" (stx->datum entry) (src-of entry src))])]
         [else
          (match ee
            [(list mode var v)
             (define m (stx-e mode))
             (unless (memq m '(in out inout))
               (rt-fail 'rt-parse "asm bind mode must be in/out/inout/temp"
                        (stx->datum entry) (src-of entry src)))
             (unless (identifier? var)
               (rt-fail 'rt-parse "asm bind rt variable must be an identifier"
                        (stx->datum var) (src-of var src)))
             (unless (identifier? v)
               (rt-fail 'rt-parse "asm vreg must be an identifier"
                        (stx->datum v) (src-of v src)))
             (define-values (key type) (resolve-value var c))
             (list (stx-e v) m key type)]
            [_ (rt-fail 'rt-parse "bad asm bind entry" (stx->datum entry) (src-of entry src))])]))]
    [_ (rt-fail 'rt-parse "bad asm bind" (stx->datum bind-form) src)]))

(define (parse-asm-effects effects-form src)
  (define ee (syntax-list-elements effects-form))
  (if (and ee (eq? (stx-e (car ee)) 'effects))
      (for/list ([x (in-list (cdr ee))])
        (define e (stx-e x))
        (unless (memq e '(:memory-read :memory-write :memory :trap
                          :csr-read :csr-write :csr))
          (rt-fail 'rt-parse (format "unknown asm effect: ~a" e) e (src-of x src)))
        e)
      (rt-fail 'rt-parse "bad asm effects" (stx->datum effects-form) src)))
