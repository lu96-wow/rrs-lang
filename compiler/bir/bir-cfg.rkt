#lang racket/base

;; BIR CFG（0011 §10.6）
;;
;; BIR 已经是显式 blocks；这里只做：
;;   - block 结构校验（label/目标/fallthrough）
;;   - 可达性 / 不可达块
;;   - successors
;;
;; no-alloc / safepoint / liveness 后续加在同一层。

(provide bir-successors
         bir-reachable
         bir-unreachable
         bir-check!)

(require racket/list
         racket/match
         "../common/api.rkt")

(define (errorf fmt . args) (apply error 'bir-cfg fmt args))

(define (block-map code)
  (for/hash ([b (in-list (bir-code-blocks code))]) (values (bir-block-label b) b)))

(define (block-order code)
  (map bir-block-label (bir-code-blocks code)))

(define (next-label code id)
  (define rest (memq id (block-order code)))
  (and rest (pair? (cdr rest)) (cadr rest)))

(define (bir-successors code b)
  (define next (next-label code (bir-block-label b)))
  (match (bir-block-term b)
    [(? i-jump?) (list (i-jump-id (bir-block-term b)))]
    [(? i-brz?) (append (list (i-brz-id (bir-block-term b))) (if next (list next) '()))]
    [(? i-brnz?) (append (list (i-brnz-id (bir-block-term b))) (if next (list next) '()))]
    [(? i-ret?) '()]
    [(? i-tailcall?) '()]
    [(? i-trap?) '()]
    [#f (if next (list next) '())]
    [_ '()]))

(define (bir-reachable code)
  (define by-id (block-map code))
  (define seen (make-hash))
  (define (walk id)
    (unless (hash-has-key? seen id)
      (hash-set! seen id #t)
      (define b (hash-ref by-id id #f))
      (when b (for ([s (in-list (bir-successors code b))]) (walk s)))))
  (walk (bir-code-entry code))
  seen)

(define (bir-unreachable code)
  (define reachable (bir-reachable code))
  (for/list ([id (in-list (block-order code))] #:unless (hash-has-key? reachable id))
    id))

(define (bir-check! code)
  (define ids (block-order code))
  (define id-set (for/hash ([id (in-list ids)]) (values id #t)))
  (when (duplicate? ids) (errorf "duplicate BIR block label"))
  (unless (hash-has-key? id-set (bir-code-entry code))
    (errorf "BIR entry block ~a does not exist" (bir-code-entry code)))
  (for ([b (in-list (bir-code-blocks code))])
    (define t (bir-block-term b))
    (match t
      [(? i-jump?) (check-target! id-set (i-jump-id t) b)]
      [(? i-brz?) (check-target! id-set (i-brz-id t) b)]
      [(? i-brnz?) (check-target! id-set (i-brnz-id t) b)]
      [#f
       (unless (next-label code (bir-block-label b))
         (errorf "last BIR block ~a falls through" (bir-block-label b)))]
      [_ (void)]))
  (void))

(define (check-target! id-set target b)
  (unless (hash-has-key? id-set target)
    (errorf "block ~a branches to missing label ~a" (bir-block-label b) target)))

(define (duplicate? xs)
  (define seen (make-hash))
  (for/or ([x (in-list xs)])
    (if (hash-has-key? seen x) #t (begin (hash-set! seen x #t) #f))))
