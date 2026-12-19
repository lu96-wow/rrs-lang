#lang racket/base

(require racket/list
         "../common/sexp.rkt")

;; Core IR: printable s-exp data only.
;;
;;   (module path globals funs)
;;   (global label type init)
;;   (fun label name params ret vregs slots entry blocks src)
;;   (param slot-id)
;;   (vreg id type kind name key)
;;   (slot id type kind name)
;;   (block label instrs term src)
;;
;; Instructions are (op src arg ...).  Operands are:
;;
;;   (v id)  vreg
;;   (s id)  frame slot
;;   (g l)   global
;;   (c l)   code
;;   (i n)   immediate
;;   (p r)   physical register (final IR only)
;;
;; Block labels and call return labels are raw data (symbol / integer /
;; string), not wrapped operands.

(provide
 (struct-out core-error)
 core-module? make-core-module
 core-module-path core-module-globals core-module-funs
 core-global? make-core-global
 core-global-label core-global-type core-global-init
 core-fun? make-core-fun
 core-fun-label core-fun-name core-fun-params core-fun-ret
 core-fun-vregs core-fun-slots core-fun-entry core-fun-blocks core-fun-src
 core-fun-meta core-fun-with-meta core-fun-scheme? core-fun-scheme-meta
 core-scheme-meta? make-core-scheme-meta
 core-scheme-meta-n-param core-scheme-meta-n-env core-scheme-meta-flags
 core-scheme-arity-info
 scheme-frame-layout-label scheme-code-desc-label scheme-live-map-label
 scheme-case-desc-label scheme-empty-case-desc-label
 scheme-app-args-label
 scheme-point-label
 core-param? make-core-param
 core-param-slot
 core-vreg? make-core-vreg
 core-vreg-id core-vreg-type core-vreg-kind core-vreg-name core-vreg-key
 core-slot? make-core-slot
 core-slot-id core-slot-type core-slot-kind core-slot-name
 core-block? make-core-block
 core-block-label core-block-instrs core-block-term core-block-src
 core-instr? core-instr
 core-instr-op core-instr-src core-instr-args
 core-v core-s core-g core-c core-i core-p
 core-operand?
 core-operand-vreg? core-operand-vreg-id
 core-operand-slot? core-operand-slot-id
 core-operand-global? core-operand-global-label
 core-operand-code? core-operand-code-label
 core-operand-imm? core-operand-imm-value
 core-operand-preg? core-operand-preg-name
 core-label?
 core-asm? core-asm-field
 core-asm-bind core-asm-fixed core-asm-effects
 core-asm-reads core-asm-writes core-asm-instrs core-asm-raw-instrs
 core-term-op? core-term?
 core-block-instrs+term
 core-fun-nvregs core-fun-nslots
 core-fun-vreg-by-id core-fun-slot-by-id core-fun-block
 core-fun-instrs
 core-fun-with-vregs core-fun-with-slots core-fun-with-blocks
 call-desc-label call-abi-sig?)

(struct core-error exn:fail (message form) #:transparent)


;; ---------------------------------------------------------------------------
;; module / global / function

(define (core-module? x) (tagged-list? x 'module))
(define (make-core-module path globals funs)
  (list 'module path globals funs))
(define (core-module-path m) (list-ref m 1))
(define (core-module-globals m) (list-ref m 2))
(define (core-module-funs m) (list-ref m 3))

(define (core-global? x) (tagged-list? x 'global))
(define (make-core-global label type init)
  (list 'global label type init))
(define (core-global-label g) (list-ref g 1))
(define (core-global-type g) (list-ref g 2))
(define (core-global-init g) (list-ref g 3))

(define (core-fun? x) (tagged-list? x 'fun))
(define (make-core-fun label name params ret vregs slots entry blocks src
                       [meta #f])
  (if meta
      (list 'fun label name params ret vregs slots entry blocks src meta)
      (list 'fun label name params ret vregs slots entry blocks src)))
(define (core-fun-label f) (list-ref f 1))
(define (core-fun-name f) (list-ref f 2))
(define (core-fun-params f) (list-ref f 3))
(define (core-fun-ret f) (list-ref f 4))
(define (core-fun-vregs f) (list-ref f 5))
(define (core-fun-slots f) (list-ref f 6))
(define (core-fun-entry f) (list-ref f 7))
(define (core-fun-blocks f) (list-ref f 8))
(define (core-fun-src f) (list-ref f 9))
(define (core-fun-meta f)
  (and (>= (length f) 11) (list-ref f 10)))

;; Optional scheme metadata: (scheme (n-param n) (n-env m) (flags ...)).
;; n-param is the user-visible arity; n-env is the number of hidden closure
;; free-variable frame params (0 for top-level functions).
(define (core-scheme-meta? x) (tagged-list? x 'scheme))
(define (make-core-scheme-meta n-param [n-env 0] [flags '()])
  (list 'scheme
        (list 'n-param n-param)
        (list 'n-env n-env)
        (list 'flags flags)))
(define (core-scheme-meta-n-param m) (tagged-field m 'n-param))
(define (core-scheme-meta-n-env m)
  (let ([p (assq 'n-env (cdr m))]) (if p (cadr p) 0)))
(define (core-scheme-meta-flags m) (tagged-field m 'flags))

;; Effective call arity metadata for code-desc:
;;   (list arity-flags required-arity)
;; arity-flags: 0 = fixed, 1 = rest.  Rest functions carry an `(arity rest N)`
;; flag; all other functions are fixed with required = n-param.
(define (core-scheme-arity-info meta)
  (define flags (and meta (core-scheme-meta-flags meta)))
  (define a (and (list? flags) (assq 'arity flags)))
  (if a
      (list (if (eq? (cadr a) 'rest) 1 0) (caddr a))
      (list 0 (core-scheme-meta-n-param meta))))
(define (core-fun-scheme-meta f)
  (define m (core-fun-meta f))
  (and (core-scheme-meta? m) m))
(define (core-fun-scheme? f)
  (and (core-fun? f) (core-fun-scheme-meta f) #t))

(define (label-chain x)
  (cond
    [(symbol? x) (list x)]
    [(string? x) (list x)]
    [(exact-integer? x) (list x)]
    [(pair? x) (append* (map label-chain x))]
    [else (list x)]))

;; Deterministic code/data metadata labels derived from a function label.
(define (scheme-frame-layout-label fun-label)
  (append (label-chain fun-label) (list 'frame-layout)))
(define (scheme-code-desc-label fun-label)
  (append (label-chain fun-label) (list 'code-desc)))
(define (scheme-case-desc-label fun-label)
  (append (label-chain fun-label) (list 'case-desc)))
(define scheme-empty-case-desc-label 'scheme-empty-case-desc)
(define (scheme-app-args-label fun-label ret-label)
  (append (label-chain fun-label) (list 'app-args) (label-chain ret-label)))
(define (scheme-point-label fun-label point-label)
  (append (label-chain fun-label) (label-chain point-label)))
(define (scheme-live-map-label fun-label point-label)
  (append (label-chain fun-label) (list 'live-map)
          (label-chain point-label)))

(define (core-param? x) (tagged-list? x 'param))
(define (make-core-param slot-id) (list 'param slot-id))
(define (core-param-slot p) (list-ref p 1))

(define (core-vreg? x) (tagged-list? x 'vreg))
(define (make-core-vreg id type kind name key)
  (list 'vreg id type kind name key))
(define (core-vreg-id v) (list-ref v 1))
(define (core-vreg-type v) (list-ref v 2))
(define (core-vreg-kind v) (list-ref v 3))
(define (core-vreg-name v) (list-ref v 4))
(define (core-vreg-key v) (list-ref v 5))

(define (core-slot? x) (tagged-list? x 'slot))
(define (make-core-slot id type kind name) (list 'slot id type kind name))
(define (core-slot-id s) (list-ref s 1))
(define (core-slot-type s) (list-ref s 2))
(define (core-slot-kind s) (list-ref s 3))
(define (core-slot-name s) (list-ref s 4))

(define (core-block? x) (tagged-list? x 'block))
(define (make-core-block label instrs term src)
  (list 'block label instrs term src))
(define (core-block-label b) (list-ref b 1))
(define (core-block-instrs b) (list-ref b 2))
(define (core-block-term b) (list-ref b 3))
(define (core-block-src b) (list-ref b 4))

;; ---------------------------------------------------------------------------
;; instructions / operands

(define (core-instr? x)
  (and (pair? x) (symbol? (car x)) (pair? (cdr x))))

(define (core-instr op src . args)
  (cons op (cons src args)))
(define (core-instr-op i) (car i))
(define (core-instr-src i) (cadr i))
(define (core-instr-args i) (cddr i))

(define (core-v id) (list 'v id))
(define (core-s id) (list 's id))
(define (core-g label) (list 'g label))
(define (core-c label) (list 'c label))
(define (core-i n) (list 'i n))
(define (core-p preg) (list 'p preg))

(define (core-operand? x)
  (and (pair? x)
       (memq (car x) '(v s g c i p))
       (pair? (cdr x))))

(define (core-operand-vreg? x) (and (pair? x) (eq? (car x) 'v)))
(define (core-operand-vreg-id x) (cadr x))
(define (core-operand-slot? x) (and (pair? x) (eq? (car x) 's)))
(define (core-operand-slot-id x) (cadr x))
(define (core-operand-global? x) (and (pair? x) (eq? (car x) 'g)))
(define (core-operand-global-label x) (cadr x))
(define (core-operand-code? x) (and (pair? x) (eq? (car x) 'c)))
(define (core-operand-code-label x) (cadr x))
(define (core-operand-imm? x) (and (pair? x) (eq? (car x) 'i)))
(define (core-operand-imm-value x) (cadr x))
(define (core-operand-preg? x) (and (pair? x) (eq? (car x) 'p)))
(define (core-operand-preg-name x) (cadr x))

(define (core-label? x)
  (or (symbol? x) (exact-integer? x) (string? x)
      (and (list? x) (andmap core-label? x))))

;; ---------------------------------------------------------------------------
;; inline asm
;;
;; pre-RA: (asm src (bind ((name id mode) ...)) (fixed ((id preg) ...))
;;              (effects (effect ...)) (reads (id ...)) (writes (id ...))
;;              (instrs ((datum src) ...)))
;; final:  (asm src (effects (effect ...)) (instrs ((datum src) ...)))

(define (core-asm? x)
  (and (core-instr? x) (eq? (core-instr-op x) 'asm)))

(define (core-asm-field x key)
  (define p (assq key (cddr x)))
  (and p (cadr p)))

(define (core-asm-bind x) (or (core-asm-field x 'bind) '()))
(define (core-asm-fixed x) (or (core-asm-field x 'fixed) '()))
(define (core-asm-effects x) (or (core-asm-field x 'effects) '()))
(define (core-asm-reads x) (or (core-asm-field x 'reads) '()))
(define (core-asm-writes x) (or (core-asm-field x 'writes) '()))
(define (core-asm-instrs x) (or (core-asm-field x 'instrs) '()))
(define (core-asm-raw-instrs x)
  (for/list ([pair (in-list (core-asm-instrs x))])
    (if (pair? pair) (car pair) pair)))

(define term-ops '(jump brz brnz ret tailcall tailcall-ptr tailcall-app tailcall-app-list trap))

(define (core-term-op? op) (memq op term-ops))
(define (core-term? x)
  (and (core-instr? x) (core-term-op? (core-instr-op x))))

(define (core-block-instrs+term b)
  (define t (core-block-term b))
  (if t (append (core-block-instrs b) (list t)) (core-block-instrs b)))

(define (core-fun-nvregs f) (length (core-fun-vregs f)))
(define (core-fun-block f id) (list-ref (core-fun-blocks f) id))
(define (core-fun-nslots f) (length (core-fun-slots f)))

(define (core-fun-vreg-by-id f id)
  (findf (lambda (v) (= id (core-vreg-id v))) (core-fun-vregs f)))

(define (core-fun-slot-by-id f id)
  (findf (lambda (s) (= id (core-slot-id s))) (core-fun-slots f)))

(define (core-fun-instrs f)
  (append* (for/list ([b (in-list (core-fun-blocks f))])
             (core-block-instrs+term b))))

(define (core-fun-with-vregs f vregs)
  (make-core-fun (core-fun-label f) (core-fun-name f)
                 (core-fun-params f) (core-fun-ret f)
                 vregs (core-fun-slots f) (core-fun-entry f)
                 (core-fun-blocks f) (core-fun-src f)
                 (core-fun-meta f)))

(define (core-fun-with-slots f slots)
  (make-core-fun (core-fun-label f) (core-fun-name f)
                 (core-fun-params f) (core-fun-ret f)
                 (core-fun-vregs f) slots (core-fun-entry f)
                 (core-fun-blocks f) (core-fun-src f)
                 (core-fun-meta f)))

(define (core-fun-with-blocks f blocks)
  (make-core-fun (core-fun-label f) (core-fun-name f)
                 (core-fun-params f) (core-fun-ret f)
                 (core-fun-vregs f) (core-fun-slots f) (core-fun-entry f)
                 blocks (core-fun-src f)
                 (core-fun-meta f)))

(define (core-fun-with-meta f meta)
  (make-core-fun (core-fun-label f) (core-fun-name f)
                 (core-fun-params f) (core-fun-ret f)
                 (core-fun-vregs f) (core-fun-slots f) (core-fun-entry f)
                 (core-fun-blocks f) (core-fun-src f)
                 meta))

;; Function pointer call descriptors are emitted as ordinary data labels next
;; to each function's code label.  The descriptor stores entry, frame-size and
;; one offset per ABI parameter (source params followed by hidden sret).
(define (call-desc-label fun-label)
  (append (if (list? fun-label) fun-label (list fun-label))
          (list '#%call-desc)))

(define (call-abi-param? x)
  (cond
    [(and (pair? x) (eq? (car x) 'raw) (= 2 (length x))
          (memv (cadr x) '(1 2 4 8))) #t]
    [(and (pair? x) (eq? (car x) 'agg) (= 2 (length x))
          (exact-positive-integer? (cadr x))) #t]
    [else #f]))

(define (call-abi-sig? x)
  (and (list? x) (andmap call-abi-param? x)))
