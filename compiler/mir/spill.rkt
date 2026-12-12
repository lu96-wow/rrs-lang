#lang racket/base

;; MIR spill 改写。
;;
;; 输入是 baseline MIR（已经插好 barrier save/restore）和一个 spill set。
;; 对每个 spilled vreg：
;;   - use:  backup -> temp load
;;   - def:  temp -> backup store
;;   - save/restore 删除（spilled vreg 本来就在帧槽）
;;
;; temp 是 unspillable；如果 RA 放不下 temp，只能 spill 更多 vreg 再重来。

(provide rewrite-spills
         max-vreg-id
         collect-mir-vregs)

(require racket/list
         racket/match
         "../common/api.rkt"
         "mir.rkt"
         "liveness.rkt")

(define (errorf fmt . args) (apply error 'mir-spill fmt args))

(define (all-instrs c)
  (append*
   (for/list ([b (in-list (mir-code-blocks c))])
     (append (mir-block-instrs b)
             (if (mir-block-term b) (list (mir-block-term b)) '())))))

(define (collect-mir-vregs c)
  (define h (make-hash))
  (for ([i (in-list (all-instrs c))])
    (for ([v (in-list (mir-instr-vregs i))])
      (hash-set! h v #t)))
  (hash-keys h))

(define (max-vreg-id c)
  (for/fold ([m -1]) ([v (in-list (collect-mir-vregs c))])
    (max m (mir-vreg-id v))))

(define (replace-vregs x map)
  (cond
    [(m-vreg? x)
     (define v (hash-ref map (m-vreg-v x) #f))
     (if v (m-vreg v) x)]
    [(pair? x) (cons (replace-vregs (car x) map)
                     (replace-vregs (cdr x) map))]
    [(vector? x) (for/vector ([y (in-vector x)]) (replace-vregs y map))]
    [(hash? x)
     (for/hash ([(k v) (in-hash x)])
       (values k (replace-vregs v map)))]
    [else x]))

(define (vreg-type! v)
  (or (mir-vreg-type v)
      (errorf "spilled vreg ~a has no type" (mir-vreg-id v))))

(define (backup! v)
  (or (mir-vreg-backup v)
      (errorf "spilled vreg ~a has no backup" (mir-vreg-id v))))

(define (spill-load v temp src origin)
  (mir-instr 'load
             (list (m-type (vreg-type! v)) (m-vreg temp) (backup! v) (m-imm 0))
             src origin))

(define (spill-store v temp src origin)
  (mir-instr 'store
             (list (m-type (vreg-type! v)) (backup! v) (m-imm 0) (m-vreg temp))
             src origin))

(define (rewrite-spills c spilled)
  (define next-id (add1 (max-vreg-id c)))
  (define (fresh-temp!)
    (define id next-id)
    (set! next-id (add1 next-id))
    (mir-vreg id 'temp 'gpr #f #f #f #f (format "t:~a" id)))

  (define (spilled? v) (and (mir-vreg? v) (hash-has-key? spilled v)))
  (define (vregs-in xs) (remove-duplicates (filter mir-vreg? xs)))

  (define (rewrite-normal i)
    (define src (mir-instr-src i))
    (define origin (mir-instr-origin i))
    (define-values (u d) (mir-instr-use-def i))
    (define us (remove-duplicates (filter spilled? (filter mir-vreg? u))))
    (define ds (remove-duplicates (filter spilled? (filter mir-vreg? d))))
    (define all (remove-duplicates (append us ds)))
    (define temp-map (make-hash))
    (for ([v (in-list all)])
      (hash-set! temp-map v (fresh-temp!)))
    (define pre
      (for/list ([v (in-list us)])
        (spill-load v (hash-ref temp-map v) src origin)))
    (define post
      (for/list ([v (in-list ds)])
        (spill-store v (hash-ref temp-map v) src origin)))
    (define args* (replace-vregs (mir-instr-args i) temp-map))
    (append pre
            (list (struct-copy mir-instr i [args args*]))
            post))

  ;; asm 特殊：name->vreg 中的 spilled 名字换成一个 temp；raw 指令仍按名字。
  (define (rewrite-asm i)
    (define args (mir-instr-args i))
    (match-define (list raw name->vreg uses defs clobbers) args)
    (define end-live '())
    (define effects '())
    (define vreg->names (make-hash))
    (for ([(name x) (in-hash name->vreg)])
      (define v (m-vreg-v x))
      (hash-update! vreg->names v (lambda (xs) (cons name xs)) '()))
    (define (raw-vregs xs)
      (for/list ([x (in-list xs)] #:when (m-vreg? x)) (m-vreg-v x)))
    (define uses-v (raw-vregs uses))
    (define defs-v (raw-vregs defs))
    (define end-v (raw-vregs end-live))
    (define spilled-vs
      (remove-duplicates
       (append (filter spilled? (hash-keys vreg->names))
               (filter spilled? (append uses-v defs-v end-v)))))
    (cond
      [(null? spilled-vs) (list i)]
      [else
       (define temp-map (make-hash))
       (for ([v (in-list spilled-vs)])
         (hash-set! temp-map v (fresh-temp!)))
       (define pre
         (for/list ([v (in-list spilled-vs)]
                    #:when (memq v uses-v))
           (spill-load v (hash-ref temp-map v) (mir-instr-src i) (mir-instr-origin i))))
       (define post
         (for/list ([v (in-list spilled-vs)]
                    #:when (memq v defs-v))
           (spill-store v (hash-ref temp-map v) (mir-instr-src i) (mir-instr-origin i))))
       (define name->vreg*
         (for/hash ([(name x) (in-hash name->vreg)])
           (values name (m-vreg (hash-ref temp-map (m-vreg-v x) (m-vreg-v x))))))
       (define uses* (replace-vregs uses temp-map))
       (define defs* (replace-vregs defs temp-map))
       (define end-live* (replace-vregs end-live temp-map))
       (append pre
               (list (struct-copy mir-instr i
                                  [args (list raw name->vreg* uses* defs* clobbers)]))
               post)]))

  (define (rewrite-one i)
    (case (mir-instr-op i)
      [(save restore)
       (define v (m-vreg-v (car (mir-instr-args i))))
       (if (spilled? v) '() (list i))]
      [(asm) (rewrite-asm i)]
      [else (rewrite-normal i)]))

  (define (rewrite-term t)
    (cond
      [(not t) (values '() #f)]
      [else
       (define src (mir-instr-src t))
       (define origin (mir-instr-origin t))
       (define-values (u d) (mir-instr-use-def t))
       (define us (remove-duplicates (filter spilled? (filter mir-vreg? u))))
       (define ds (remove-duplicates (filter spilled? (filter mir-vreg? d))))
       (define temp-map (make-hash))
       (for ([v (in-list (remove-duplicates (append us ds)))])
         (hash-set! temp-map v (fresh-temp!)))
       (define pre
         (for/list ([v (in-list us)])
           (spill-load v (hash-ref temp-map v) src origin)))
       (define post
         (for/list ([v (in-list ds)])
           (spill-store v (hash-ref temp-map v) src origin)))
       (values pre (struct-copy mir-instr t [args (replace-vregs (mir-instr-args t) temp-map)]))]))

  (define blocks
    (for/list ([b (in-list (mir-code-blocks c))])
      (define rev
        (for/fold ([out '()]) ([i (in-list (mir-block-instrs b))])
          (append (reverse (rewrite-one i)) out)))
      (define-values (pre term) (rewrite-term (mir-block-term b)))
      (mir-block (mir-block-label b)
                 (append (reverse rev) pre)
                 term
                 (mir-block-src b))))

  (struct-copy mir-code c [blocks blocks]))
