#lang racket/base

;; Deterministic sexp/summary views for backend facets.
;;
;; Views are pure projections of facet values; they never read or mutate the
;; store except for the value supplied by the view runner.

(provide register-backend-views!)

(require racket/list
         racket/string
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in cir: "../core/ir.rkt")
         (prefix-in ct: "../core/types.rkt")
         (prefix-in ca: "../core/artifact.rkt")
         "../driver/session.rkt")

;; ---------------------------------------------------------------------------
;; small datum projections

(define (label-datum l)
  (cons 'label (ci:label->datum l)))

(define (srcloc-datum loc)
  (and loc (ci:srcloc->datum loc)))

(define (origin-datum o)
  (cond
    [(not o) #f]
    [(ci:origin? o)
     (list 'origin
           (ci:origin-kind o)
           (and (ci:origin-srcloc o) (ci:srcloc->datum (ci:origin-srcloc o)))
           (datum-of (ci:origin-parent o))
           (datum-of (ci:origin-reason o)))]
    [(ci:srcloc? o) (ci:srcloc->datum o)]
    [else (ci:printable-value o)]))

(define (core-type-datum t)
  (if (ct:core-type? t)
      (list 'core-type
            (ct:core-type-kind t)
            (for/list ([f (in-list (ct:core-type-fields t))])
              (datum-of f)))
      (ci:printable-value t)))

(define (raw-instr-datum x)
  (cond
    [(and (list? x) (= 2 (length x)))
     (list (datum-of (car x)) (datum-of (cadr x)))]
    [(and (pair? x) (not (list? x)))
     (list (datum-of (car x)) (datum-of (cdr x)))]
    [(ca:asm-raw-item? x)
     (list (datum-of (ca:asm-raw-item-datum x))
           (datum-of (ca:asm-raw-item-srcloc x)))]
    [else (datum-of x)]))

(define (inline-asm-datum a)
  (list 'inline-asm
        (list 'bindings
              (for/list ([b (in-list (cir:inline-asm-bindings a))])
                (if (cir:asm-bind? b)
                    (list (cir:asm-bind-name b)
                          (cir:asm-bind-id b)
                          (cir:asm-bind-mode b))
                    (datum-of b))))
        (list 'fixed
              (for/list ([x (in-list (cir:inline-asm-fixed a))])
                (cond
                  [(and (pair? x) (not (list? x)))
                   (list (car x) (cdr x))]
                  [else (datum-of x)])))
        (list 'effects (datum-of (cir:inline-asm-effects a)))
        (list 'reads (datum-of (cir:inline-asm-reads a)))
        (list 'writes (datum-of (cir:inline-asm-writes a)))
        (list 'instrs
              (for/list ([x (in-list (cir:inline-asm-instrs a))])
                (raw-instr-datum x)))))

(define (final-inline-asm-datum a)
  (list 'final-inline-asm
        (list 'effects (datum-of (cir:final-inline-asm-effects a)))
        (list 'instrs
              (for/list ([x (in-list (cir:final-inline-asm-instrs a))])
                (raw-instr-datum x)))))

(define (operand-datum o)
  (cond
    [(cir:vreg-operand? o) (list 'v (cir:vreg-operand-id o))]
    [(cir:slot-operand? o) (list 's (cir:slot-operand-id o))]
    [(cir:global-operand? o)
     (list 'g (label-datum (cir:global-operand-label o)))]
    [(cir:code-operand? o)
     (list 'c (label-datum (cir:code-operand-label o)))]
    [(cir:imm-operand? o) (list 'i (datum-of (cir:imm-operand-value o)))]
    [(cir:preg-operand? o) (list 'p (cir:preg-operand-preg o))]
    [(ct:core-type? o) (core-type-datum o)]
    [(ci:label? o) (label-datum o)]
    [(cir:inline-asm? o) (inline-asm-datum o)]
    [(cir:final-inline-asm? o) (final-inline-asm-datum o)]
    [else (datum-of o)]))

(define (datum-of v)
  (cond
    [(ct:core-type? v) (core-type-datum v)]
    [(ci:label? v) (label-datum v)]
    [(ci:srcloc? v) (ci:srcloc->datum v)]
    [(ci:origin? v) (origin-datum v)]
    [(cir:operand? v) (operand-datum v)]
    [(cir:inline-asm? v) (inline-asm-datum v)]
    [(cir:final-inline-asm? v) (final-inline-asm-datum v)]
    [(ci:function-id? v) (ci:function-id->datum v)]
    [(ci:global-id? v) (ci:global-id->datum v)]
    [(ci:module-id? v) (ci:entity-id->datum v)]
    [(ci:program-id? v) (list 'program-id (ci:program-id-key v))]
    [(ci:entity-id? v) (ci:entity-id->datum v)]
    [(list? v) (map datum-of v)]
    [else (ci:printable-value v)]))

(define (instr-datum i)
  (cons (cir:core-instr-op i)
        (cons (origin-datum (cir:core-instr-origin i))
              (map operand-datum (cir:core-instr-operands i)))))

(define (term-datum t)
  (cons (cir:core-term-op t)
        (cons (origin-datum (cir:core-term-origin t))
              (map operand-datum (cir:core-term-operands t)))))

(define (param-datum p)
  (list 'param (cir:core-param-slot-id p)))

(define (vreg-datum v)
  (list 'vreg
        (list 'id (cir:core-vreg-id v))
        (list 'type (core-type-datum (cir:core-vreg-type v)))
        (list 'kind (cir:core-vreg-kind v))
        (list 'name (cir:core-vreg-name v))
        (list 'key (datum-of (cir:core-vreg-key v)))))

(define (slot-datum s)
  (list 'slot
        (list 'id (cir:core-slot-id s))
        (list 'type (core-type-datum (cir:core-slot-type s)))
        (list 'kind (cir:core-slot-kind s))
        (list 'name (cir:core-slot-name s))
        (list 'key (datum-of (cir:core-slot-key s)))))

(define (block-datum b)
  (list 'block
        (list 'label (label-datum (cir:core-block-label b)))
        (list 'instrs
              (for/list ([i (in-list (cir:core-block-instrs b))])
                (instr-datum i)))
        (list 'term
              (let ([t (cir:core-block-term b)])
                (and t (term-datum t))))
        (list 'srcloc (datum-of (cir:core-block-srcloc b)))))

(define (function-datum f)
  (list 'function
        (list 'id (ci:function-id->datum (cir:core-function-id f)))
        (list 'label (label-datum (cir:core-function-label f)))
        (list 'name (cir:core-function-name f))
        (list 'params
              (for/list ([p (in-list (cir:core-function-params f))])
                (param-datum p)))
        (list 'ret-type (core-type-datum (cir:core-function-ret-type f)))
        (list 'vregs
              (for/list ([v (in-list (cir:core-function-vregs f))])
                (vreg-datum v)))
        (list 'slots
              (for/list ([s (in-list (cir:core-function-slots f))])
                (slot-datum s)))
        (list 'entry-block (label-datum (cir:core-function-entry-block f)))
        (list 'blocks
              (for/list ([b (in-list (cir:core-function-blocks f))])
                (block-datum b)))
        (list 'srcloc (datum-of (cir:core-function-srcloc f)))
        (list 'meta (datum-of (cir:core-function-meta f)))))

(define (function-final-summary f)
  (list 'function-final
        (list 'function (ci:function-id->datum (cir:core-function-id f)))
        (list 'label (label-datum (cir:core-function-label f)))
        (list 'name (cir:core-function-name f))
        (list 'blocks (length (cir:core-function-blocks f)))
        (list 'instructions (length (cir:core-fun-instrs f)))
        (list 'vregs (length (cir:core-function-vregs f)))
        (list 'slots (length (cir:core-function-slots f)))))

;; ---------------------------------------------------------------------------
;; frame

(define (frame-datum l)
  (list 'frame-layout
        (list 'size (ca:frame-layout-size l))
        (list 'align (ca:frame-layout-align l))
        (list 'header (ca:frame-layout-header l))
        (list 'params
              (for/list ([p (in-list (ca:frame-layout-params l))])
                (datum-of p)))
        (list 'slots
              (for/list ([s (in-list (ca:frame-layout-slots l))])
                (datum-of s)))))

(define (frame-summary l)
  (list 'frame-layout
        (list 'size (ca:frame-layout-size l))
        (list 'align (ca:frame-layout-align l))
        (list 'header (ca:frame-layout-header l))
        (list 'params (length (ca:frame-layout-params l)))
        (list 'slots (length (ca:frame-layout-slots l)))))

;; ---------------------------------------------------------------------------
;; asm

(define (asm-operand-datum op)
  (cond
    [(ca:asm-operand-reg? op) (ca:asm-operand-reg-preg op)]
    [(ca:asm-operand-imm? op) (datum-of (ca:asm-operand-imm-value op))]
    [(ca:asm-operand-sym? op)
     (list 'sym (label-datum (ca:asm-operand-sym-label op)))]
    [else (datum-of op)]))

(define (asm-item-datum it)
  (cond
    [(ca:asm-label-item? it)
     (list 'label (label-datum (ca:asm-label-item-name it)))]
    [(ca:asm-insn-item? it)
     (cons 'insn
           (cons (ca:asm-insn-item-mnemonic it)
                 (for/list ([op (in-list (ca:asm-insn-item-operands it))])
                   (asm-operand-datum op))))]
    [(ca:asm-raw-item? it)
     (list 'raw
           (datum-of (ca:asm-raw-item-datum it))
           (datum-of (ca:asm-raw-item-srcloc it)))]
    [else (datum-of it)]))

(define (asm-program-datum p)
  (list 'asm
        (for/list ([it (in-list (ca:asm-program-items p))])
          (asm-item-datum it))))

(define (asm-kind-count pred items)
  (for/sum ([it (in-list items)] #:when (pred it)) 1))

(define (asm-program-summary p)
  (define items (ca:asm-program-items p))
  (list 'asm-program
        (list 'items (length items))
        (list 'labels (asm-kind-count ca:asm-label-item? items))
        (list 'insns (asm-kind-count ca:asm-insn-item? items))
        (list 'raw (asm-kind-count ca:asm-raw-item? items))))

;; ---------------------------------------------------------------------------
;; data / metadata

(define (data-item-datum it)
  (cond
    [(ca:align-item? it) (list 'align (ca:align-item-value it))]
    [(ca:label-item? it)
     (list 'label (label-datum (ca:label-item-name it)))]
    [(ca:value-item? it)
     (list 'value (ca:value-item-size it) (datum-of (ca:value-item-value it)))]
    [(ca:reserve-item? it) (list 'reserve (ca:reserve-item-size it))]
    [(ca:bytes-item? it)
     (list 'bytes (ci:printable-value (ca:bytes-item-bytes it)))]
    [else (ci:printable-value it)]))

(define (data-items-datum items)
  (list 'data-items
        (for/list ([it (in-list items)])
          (data-item-datum it))))

(define (data-kind-count pred items)
  (for/sum ([it (in-list items)] #:when (pred it)) 1))

(define (data-items-summary items)
  (list 'data-items
        (list 'items (length items))
        (list 'align (data-kind-count ca:align-item? items))
        (list 'labels (data-kind-count ca:label-item? items))
        (list 'values (data-kind-count ca:value-item? items))
        (list 'reserve (data-kind-count ca:reserve-item? items))
        (list 'bytes (data-kind-count ca:bytes-item? items))))

;; ---------------------------------------------------------------------------
;; program final index

(define (final-index-datum ids)
  (list 'function-ids
        (for/list ([id (in-list ids)])
          (ci:function-id->datum id))))

(define (final-index-summary ids)
  (list 'final-index
        (list 'count (length ids))))

;; ---------------------------------------------------------------------------
;; registration

(define (register-pair! session facet entity-kind sexp-run summary-run)
  (session-register-view! session 'sexp facet entity-kind sexp-run
                          #:deterministic? #t)
  (session-register-view! session 'summary facet entity-kind summary-run
                          #:deterministic? #t))

(define (register-backend-views! session)
  (register-pair! session 'function/final 'function
                  (lambda (v _store) (function-datum v))
                  (lambda (v _store) (function-final-summary v)))
  (register-pair! session 'function/frame 'function
                  (lambda (v _store) (frame-datum v))
                  (lambda (v _store) (frame-summary v)))
  (register-pair! session 'module/asm 'module
                  (lambda (v _store) (asm-program-datum v))
                  (lambda (v _store) (asm-program-summary v)))
  (register-pair! session 'module/data 'module
                  (lambda (v _store) (data-items-datum v))
                  (lambda (v _store) (data-items-summary v)))
  (register-pair! session 'module/metadata 'module
                  (lambda (v _store) (data-items-datum v))
                  (lambda (v _store) (data-items-summary v)))
  (register-pair! session 'program/final-index 'program
                  (lambda (v _store) (final-index-datum v))
                  (lambda (v _store) (final-index-summary v)))
  (register-pair! session 'program/asm 'program
                  (lambda (v _store) (asm-program-datum v))
                  (lambda (v _store) (asm-program-summary v)))
  (register-pair! session 'program/data 'program
                  (lambda (v _store) (data-items-datum v))
                  (lambda (v _store) (data-items-summary v)))
  (register-pair! session 'program/metadata 'program
                  (lambda (v _store) (data-items-datum v))
                  (lambda (v _store) (data-items-summary v)))
  (void))
