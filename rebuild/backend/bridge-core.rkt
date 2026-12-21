#lang racket/base

;; Bridge between the new typed core/artifact records and the legacy printable
;; s-expression core/backend contracts.
;;
;; This module is a translator-internal adapter.  Legacy tagged-list data is
;; only produced/consumed here and inside the compat backend; facet values in
;; the CompileStore remain new typed records.
;;
;; New inline asm convention:
;;   (core-instr 'asm origin (list inline-asm-or-final-inline-asm))
;;
;; The conversion code also accepts an inline-asm/final-inline-asm record
;; placed directly in the operands field, so callers have some tolerance.

(provide
 ;; labels / source locations / diagnostics
 label->legacy-label legacy-label->label
 label-chain legacy-label->chain
 srcloc->legacy-srcloc legacy-srcloc->srcloc legacy-src->srcloc
 origin->legacy-src legacy-src->origin
 legacy-diagnostic->diagnostic legacy-diagnostics->diagnostics
 ;; types
 core-type->legacy-type legacy-type->core-type
 ;; operands / instructions
 operand->legacy-operand legacy-operand->operand
 core-param->legacy-param legacy-param->core-param
 core-vreg->legacy-vreg legacy-vreg->core-vreg
 core-slot->legacy-slot legacy-slot->core-slot
 core-instr->legacy-instr legacy-instr->core-instr
 core-term->legacy-instr legacy-instr->core-term
 core-block->legacy-block legacy-block->core-block
 ;; functions / globals / modules
 core-function->legacy-core-fun legacy-core-fun->core-function
 core-global->legacy-core-global legacy-core-global->core-global
 core-init->legacy-init legacy-init->core-init
 core-module-index->legacy-core-module
 legacy-core-module->core-module-parts
 legacy-core-module->core-module-index
 ;; frame
 frame-layout->legacy-frame-layout legacy-frame-layout->frame-layout
 ;; asm / data
 asm-program->legacy-asm legacy-asm->asm-program
 legacy-asm-items->asm-program
 data-item->legacy-data-item legacy-data-item->data-item
 data-items->legacy-data-items legacy-data-items->data-items)

(require racket/list
         racket/match
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in cir: "../core/ir.rkt")
         (prefix-in ct: "../core/types.rkt")
         (prefix-in ca: "../core/artifact.rkt")
         (prefix-in oir: "../compat/compiler/core/ir.rkt")
         (prefix-in ot: "../compat/compiler/core/types.rkt")
         (prefix-in oframe: "../compat/compiler/core/frame.rkt")
         (prefix-in oasm: "../compat/compiler/core/asm.rkt")
         (prefix-in odiag: "../compat/compiler/common/diagnostic.rkt"))

;; ---------------------------------------------------------------------------
;; labels

;; Return a canonical flat chain of raw label atoms (symbol/string/integer).
;; Plain list parts are flattened as well, matching legacy asm-label-chain.
(define (label-chain x)
  (cond
    [(ci:label? x) (append* (map label-chain (ci:label-parts x)))]
    [(list? x) (append* (map label-chain x))]
    [else (list x)]))

(define (legacy-label->chain x)
  (cond
    [(list? x) (append* (map legacy-label->chain x))]
    [else (list x)]))

(define (label->legacy-label l)
  (define chain (label-chain l))
  (cond
    [(null? chain) '()]
    [(null? (cdr chain)) (car chain)]
    [else chain]))

(define (legacy-label->label x)
  (ci:make-label (legacy-label->chain x)))

;; ---------------------------------------------------------------------------
;; srcloc / origin

(define (legacy-source->source-id src)
  (cond
    [(ci:source-id? src) src]
    [(or (path? src) (string? src)) (ci:path-source-id src)]
    [(symbol? src) (ci:source-id 'virtual (symbol->string src))]
    [else (ci:source-id 'virtual (format "~a" src))]))

(define (legacy-srcloc->srcloc l)
  (cond
    [(not l) #f]
    [(ci:srcloc? l) l]
    [(ci:origin? l) (ci:origin-srcloc l)]
    [(and (pair? l) (memq (car l) '(srcloc src))
          (= 4 (length l)))
     (ci:srcloc (legacy-source->source-id (cadr l))
                (caddr l)
                (cadddr l))]
    [else #f]))

(define (legacy-src->srcloc src)
  (cond
    [(not src) #f]
    [(ci:origin? src) (ci:origin-srcloc src)]
    [else (legacy-srcloc->srcloc src)]))

(define (srcloc->legacy-srcloc loc)
  (cond
    [(not loc) #f]
    [(ci:srcloc? loc)
     (list 'srcloc
           (ci:source-id->display (ci:srcloc-source-id loc))
           (ci:srcloc-start loc)
           (ci:srcloc-end loc))]
    [(and (pair? loc) (memq (car loc) '(srcloc src)) (= 4 (length loc)))
     loc]
    [else #f]))

(define (origin->legacy-src o)
  (cond
    [(not o) #f]
    [(ci:origin? o) (srcloc->legacy-srcloc (ci:origin-srcloc o))]
    [(ci:srcloc? o) (srcloc->legacy-srcloc o)]
    [else o]))

(define (legacy-src->origin src)
  (cond
    [(not src) #f]
    [(ci:origin? src) src]
    [else
     (define loc (legacy-src->srcloc src))
     (and loc (ci:source-origin loc))]))

;; ---------------------------------------------------------------------------
;; diagnostics

(define (legacy-diagnostic->diagnostic d [owner #f])
  (unless (odiag:diagnostic? d)
    (error 'legacy-diagnostic->diagnostic "not a legacy diagnostic: ~s" d))
  (define who (odiag:diagnostic-who d))
  (define loc (legacy-srcloc->srcloc (odiag:diagnostic-srcloc d)))
  (define kind (or (odiag:diagnostic-kind d)
                   (odiag:infer-error-kind who)))
  (define code (odiag:infer-error-kind who))
  (define data
    (list (list 'legacy-who who)
          (list 'legacy-form (odiag:diagnostic-form d))))
  (ci:make-diagnostic kind 'error owner loc (and loc (ci:source-origin loc))
                      code (odiag:diagnostic-msg d) data #f))

(define (legacy-diagnostics->diagnostics ds [owner #f])
  (for/list ([d (in-list ds)])
    (legacy-diagnostic->diagnostic d owner)))

;; ---------------------------------------------------------------------------
;; types

(define (field-ref xs i default)
  (if (< i (length xs)) (list-ref xs i) default))

(define (core-type->legacy-type t)
  (cond
    [(ot:type? t) t]
    [(ct:core-type? t)
     (define kind (ct:core-type-kind t))
     (define fields (ct:core-type-fields t))
     (case kind
       [(bnum)
        (list 'bnum (field-ref fields 0 64)
              (and (field-ref fields 1 #f) #t))]
       [(bool void never addr val) kind]
       [(char) '(bnum 32 #f)]
       [(string bytes) (list 'ptr '(bnum 8 #f))]
       [(ptr)
        (list 'ptr (core-type->legacy-type (field-ref fields 0 '(bnum 8 #f))))]
       [(lambda-ptr)
        (define params
          (for/list ([p (in-list (field-ref fields 0 '()))])
            (core-type->legacy-type p)))
        (define ret (core-type->legacy-type (field-ref fields 1 'void)))
        (list 'lambda-ptr params ret)]
       [(struct)
        (define tid (field-ref fields 0 'struct))
        (define size (field-ref fields 1 #f))
        (define align (field-ref fields 2 #f))
        (if size
            (list 'struct tid size align)
            (list 'struct tid))]
       [(array vector)
        (list 'array
              (core-type->legacy-type (field-ref fields 0 '(bnum 8 #f)))
              (field-ref fields 1 0))]
       [else
        (error 'core-type->legacy-type "unknown core-type kind ~a: ~s"
               kind t)])]
    [else
     (error 'core-type->legacy-type "not a core-type: ~s" t)]))

(define (legacy-type->core-type t)
  (cond
    [(ct:core-type? t) t]
    [(symbol? t)
     (case t
       [(bool void never addr val char string bytes)
        (ct:core-type t '())]
       [(bytevector) (ct:core-type 'bytes '())]
       [else
        (error 'legacy-type->core-type "unknown legacy type ~s" t)])]
    [(pair? t)
     (case (car t)
       [(bnum)
        (ct:core-type 'bnum
                      (list (field-ref t 1 64)
                            (and (field-ref t 2 #f) #t)))]
       [(ptr)
        (ct:core-type 'ptr
                      (list (legacy-type->core-type
                             (field-ref t 1 '(bnum 8 #f)))))]
       [(lambda-ptr)
        (if (>= (length t) 3)
            (ct:core-type
             'lambda-ptr
             (list (for/list ([p (in-list (cadr t))])
                     (legacy-type->core-type p))
                   (legacy-type->core-type (caddr t))))
            ;; Legacy backend only uses lambda-ptr as an opaque 8-byte scalar;
            ;; its old 2-element shape carries no callable signature.
            (ct:core-type 'lambda-ptr
                          (list '() (ct:core-type 'void '()))))]
       [(struct)
        (ct:core-type 'struct
                      (list (cadr t)
                            (and (>= (length t) 3) (caddr t))
                            (and (>= (length t) 4) (cadddr t))))]
       [(array)
        (ct:core-type 'array
                      (list (legacy-type->core-type (cadr t)) (caddr t)))]
       [(vector)
        (ct:core-type 'vector
                      (list (legacy-type->core-type (cadr t)) (caddr t)))]
       [else
        (error 'legacy-type->core-type "unknown legacy type ~s" t)])]
    [else
     (error 'legacy-type->core-type "unknown legacy type ~s" t)]))

;; ---------------------------------------------------------------------------
;; operands

(define (operand->legacy-operand op)
  (cond
    [(cir:vreg-operand? op) (list 'v (cir:vreg-operand-id op))]
    [(cir:slot-operand? op) (list 's (cir:slot-operand-id op))]
    [(cir:global-operand? op)
     (list 'g (label->legacy-label (cir:global-operand-label op)))]
    [(cir:code-operand? op)
     (list 'c (label->legacy-label (cir:code-operand-label op)))]
    [(cir:imm-operand? op) (list 'i (cir:imm-operand-value op))]
    [(cir:preg-operand? op) (list 'p (cir:preg-operand-preg op))]
    [else
     (error 'operand->legacy-operand "not a core operand: ~s" op)]))

(define (legacy-operand? x)
  (and (pair? x)
       (pair? (cdr x))
       (memq (car x) '(v s g c i p))))

(define (legacy-operand->operand x)
  (cond
    [(not (legacy-operand? x)) #f]
    [else
     (case (car x)
       [(v) (cir:make-vreg-operand (cadr x))]
       [(s) (cir:make-slot-operand (cadr x))]
       [(g) (cir:make-global-operand (legacy-label->label (cadr x)))]
       [(c) (cir:make-code-operand (legacy-label->label (cadr x)))]
       [(i) (cir:make-imm-operand (cadr x))]
       [(p) (cir:make-preg-operand (cadr x))])]))

;; ---------------------------------------------------------------------------
;; params / vregs / slots

(define (core-param->legacy-param p)
  (oir:make-core-param (cir:core-param-slot-id p)))

(define (legacy-param->core-param p)
  (cir:make-core-param (oir:core-param-slot p)))

(define (core-vreg->legacy-vreg v)
  (oir:make-core-vreg (cir:core-vreg-id v)
                      (core-type->legacy-type (cir:core-vreg-type v))
                      (cir:core-vreg-kind v)
                      (cir:core-vreg-name v)
                      (cir:core-vreg-key v)))

(define (legacy-vreg->core-vreg v)
  (cir:make-core-vreg (oir:core-vreg-id v)
                      (legacy-type->core-type (oir:core-vreg-type v))
                      (oir:core-vreg-kind v)
                      (oir:core-vreg-name v)
                      (oir:core-vreg-key v)))

(define (core-slot->legacy-slot s)
  (oir:make-core-slot (cir:core-slot-id s)
                      (core-type->legacy-type (cir:core-slot-type s))
                      (cir:core-slot-kind s)
                      (cir:core-slot-name s)))

(define (legacy-slot->core-slot s [template #f])
  (define key (and (cir:core-slot? template) (cir:core-slot-key template)))
  (cir:make-core-slot (oir:core-slot-id s)
                      (legacy-type->core-type (oir:core-slot-type s))
                      (oir:core-slot-kind s)
                      (oir:core-slot-name s)
                      key))

;; ---------------------------------------------------------------------------
;; inline asm

(define (asm-raw-instr-parts x)
  (cond
    [(and (list? x) (= 2 (length x))) (values (car x) (cadr x))]
    [(and (pair? x) (not (list? x))) (values (car x) (cdr x))]
    [(ca:asm-raw-item? x)
     (values (ca:asm-raw-item-datum x) (ca:asm-raw-item-srcloc x))]
    [else (values x #f)]))

(define (src-value->legacy-src x)
  (cond
    [(not x) #f]
    [(ci:origin? x) (origin->legacy-src x)]
    [(ci:srcloc? x) (srcloc->legacy-srcloc x)]
    [else x]))

(define (legacy-asm-instrs->new instrs)
  (for/list ([pair (in-list instrs)])
    (define-values (datum src) (asm-raw-instr-parts pair))
    (list datum (legacy-src->srcloc src))))

(define (new-asm-instrs->legacy instrs)
  (for/list ([raw (in-list instrs)])
    (define-values (datum loc) (asm-raw-instr-parts raw))
    (list datum (src-value->legacy-src loc))))

(define (legacy-bind->asm-bind b)
  (if (cir:asm-bind? b)
      b
      (cir:make-asm-bind (car b) (cadr b) (caddr b))))

(define (asm-bind->legacy b)
  (if (cir:asm-bind? b)
      (list (cir:asm-bind-name b) (cir:asm-bind-id b) (cir:asm-bind-mode b))
      b))

(define (fixed->pair x)
  (cond
    [(and (pair? x) (not (list? x))) x]
    [(and (list? x) (= 2 (length x))) (cons (car x) (cadr x))]
    [else x]))

(define (pair->fixed-list x)
  (cond
    [(and (pair? x) (not (list? x))) (list (car x) (cdr x))]
    [(list? x) x]
    [else x]))

(define (legacy-asm-field fields key)
  (cond
    [(assq key fields) => cadr]
    [else #f]))

(define (legacy-asm->new-instr i)
  (define op (oir:core-instr-op i))
  (define origin (legacy-src->origin (oir:core-instr-src i)))
  (if (eq? op 'asm)
      (let* ([fields (cddr i)]
             [has (lambda (k) (and (assq k fields) #t))]
             [bind (or (legacy-asm-field fields 'bind) '())]
             [fixed (or (legacy-asm-field fields 'fixed) '())]
             [effects (or (legacy-asm-field fields 'effects) '())]
             [reads (or (legacy-asm-field fields 'reads) '())]
             [writes (or (legacy-asm-field fields 'writes) '())]
             [instrs (or (legacy-asm-field fields 'instrs) '())])
        (cir:make-core-instr
         'asm origin
         (list
          (if (or (has 'bind) (has 'fixed) (has 'reads) (has 'writes))
              (cir:make-inline-asm
               (map legacy-bind->asm-bind bind)
               (map fixed->pair fixed)
               effects reads writes
               (legacy-asm-instrs->new instrs))
              (cir:make-final-inline-asm
               effects
               (legacy-asm-instrs->new instrs))))))
      (let* ([args (oir:core-instr-args i)]
             [n (length args)]
             [new-args
              (for/list ([a (in-list args)] [pos (in-naturals)])
                (legacy-arg->new-operand op pos n a))])
        (cir:make-core-instr op origin new-args))))

(define (new-inline-asm->legacy-fields a)
  (list (list 'bind
              (for/list ([b (in-list (cir:inline-asm-bindings a))])
                (asm-bind->legacy b)))
        (list 'fixed
              (for/list ([x (in-list (cir:inline-asm-fixed a))])
                (pair->fixed-list x)))
        (list 'effects (cir:inline-asm-effects a))
        (list 'reads (cir:inline-asm-reads a))
        (list 'writes (cir:inline-asm-writes a))
        (list 'instrs (new-asm-instrs->legacy (cir:inline-asm-instrs a)))))

(define (new-final-inline-asm->legacy-fields a)
  (list (list 'effects (cir:final-inline-asm-effects a))
        (list 'instrs (new-asm-instrs->legacy (cir:final-inline-asm-instrs a)))))

(define (operands-asm-record operands)
  (cond
    [(cir:inline-asm? operands) operands]
    [(cir:final-inline-asm? operands) operands]
    [(list? operands)
     (findf (lambda (x)
              (or (cir:inline-asm? x) (cir:final-inline-asm? x)))
            operands)]
    [else #f]))

(define (new-arg->legacy-arg arg)
  (cond
    [(cir:operand? arg) (operand->legacy-operand arg)]
    [(ct:core-type? arg) (core-type->legacy-type arg)]
    [(ci:label? arg) (label->legacy-label arg)]
    [else arg]))

(define (core-form-parts i)
  (cond
    [(cir:core-instr? i)
     (values (cir:core-instr-op i)
             (cir:core-instr-origin i)
             (cir:core-instr-operands i))]
    [(cir:core-term? i)
     (values (cir:core-term-op i)
             (cir:core-term-origin i)
             (cir:core-term-operands i))]
    [else
     (error 'core-instr->legacy-instr "not a core instruction/term: ~s" i)]))

(define (core-instr->legacy-instr i)
  (define-values (op origin operands) (core-form-parts i))
  (define src (origin->legacy-src origin))
  (if (eq? op 'asm)
      (let ([a (operands-asm-record operands)])
        (unless a
          (error 'core-instr->legacy-instr
                 "asm instruction has no inline-asm record in operands: ~s"
                 operands))
        (cons 'asm
              (cons src
                    (if (cir:inline-asm? a)
                        (new-inline-asm->legacy-fields a)
                        (new-final-inline-asm->legacy-fields a)))))
      (cons op
            (cons src
                  (for/list ([arg (in-list operands)])
                    (new-arg->legacy-arg arg))))))

(define (legacy-instr->core-instr i)
  (legacy-asm->new-instr i))

(define (core-term->legacy-instr t)
  (core-instr->legacy-instr t))

(define (legacy-instr->core-term i)
  (define ci (legacy-instr->core-instr i))
  (cir:make-core-term (cir:core-instr-op ci)
                      (cir:core-instr-origin ci)
                      (cir:core-instr-operands ci)))

(define (label-position? op pos nargs)
  (case op
    [(jump) (= pos 0)]
    [(brz brnz) (or (= pos 1) (= pos 2))]
    [(call call-ptr) (and (>= nargs 1) (= pos (sub1 nargs)))]
    [else #f]))

(define (legacy-arg->new-operand op pos nargs arg)
  (cond
    [(legacy-operand? arg) (legacy-operand->operand arg)]
    [(and (label-position? op pos nargs)
          (or (symbol? arg) (string? arg) (exact-integer? arg) (list? arg)))
     (legacy-label->label arg)]
    [(ot:type? arg) (legacy-type->core-type arg)]
    [else arg]))

;; ---------------------------------------------------------------------------
;; blocks / functions / globals / modules

(define (core-block->legacy-block b)
  (oir:make-core-block
   (label->legacy-label (cir:core-block-label b))
   (for/list ([i (in-list (cir:core-block-instrs b))])
     (core-instr->legacy-instr i))
   (let ([t (cir:core-block-term b)])
     (and t (core-term->legacy-instr t)))
   (srcloc->legacy-srcloc (cir:core-block-srcloc b))))

(define (legacy-block->core-block b)
  (cir:make-core-block
   (legacy-label->label (oir:core-block-label b))
   (for/list ([i (in-list (oir:core-block-instrs b))])
     (legacy-instr->core-instr i))
   (let ([t (oir:core-block-term b)])
     (and t (legacy-instr->core-term t)))
   (legacy-src->srcloc (oir:core-block-src b))))

(define (core-function->legacy-core-fun f)
  (oir:make-core-fun
   (label->legacy-label (cir:core-function-label f))
   (cir:core-function-name f)
   (for/list ([p (in-list (cir:core-function-params f))])
     (core-param->legacy-param p))
   (core-type->legacy-type (cir:core-function-ret-type f))
   (for/list ([v (in-list (cir:core-function-vregs f))])
     (core-vreg->legacy-vreg v))
   (for/list ([s (in-list (cir:core-function-slots f))])
     (core-slot->legacy-slot s))
   (label->legacy-label (cir:core-function-entry-block f))
   (for/list ([b (in-list (cir:core-function-blocks f))])
     (core-block->legacy-block b))
   (srcloc->legacy-srcloc (cir:core-function-srcloc f))
   (cir:core-function-meta f)))

(define (template-slot-by-id template id)
  (and template
       (findf (lambda (s) (= id (cir:core-slot-id s)))
              (cir:core-function-slots template))))

(define (legacy-core-fun->core-function lf id [template #f])
  (define converted-label (legacy-label->label (oir:core-fun-label lf)))
  (define label (if template (cir:core-function-label template) converted-label))
  (define loc
    (let ([l (legacy-src->srcloc (oir:core-fun-src lf))])
      (or l (and template (cir:core-function-srcloc template)) #f)))
  (cir:make-core-function
   id
   label
   (oir:core-fun-name lf)
   (for/list ([p (in-list (oir:core-fun-params lf))])
     (legacy-param->core-param p))
   (legacy-type->core-type (oir:core-fun-ret lf))
   (for/list ([v (in-list (oir:core-fun-vregs lf))])
     (legacy-vreg->core-vreg v))
   (for/list ([s (in-list (oir:core-fun-slots lf))])
     (legacy-slot->core-slot s (template-slot-by-id template (oir:core-slot-id s))))
   (legacy-label->label (oir:core-fun-entry lf))
   (for/list ([b (in-list (oir:core-fun-blocks lf))])
     (legacy-block->core-block b))
   loc
   (oir:core-fun-meta lf)))

;; ---------------------------------------------------------------------------
;; global initializers / globals

(define (core-init->legacy-init init)
  (cond
    [(not init) #f]
    [(cir:init-imm? init)
     (list 'i (cir:init-imm-value init))]
    [(cir:init-global-ref? init)
     (list 'g (label->legacy-label (cir:init-global-ref-label init)))]
    [(cir:init-code-ref? init)
     (list 'c (label->legacy-label (cir:init-code-ref-label init)))]
    [(cir:init-bytes? init)
     (list 'bytes (bytes->list (cir:init-bytes-bytes init)))]
    [else
     (error 'core-init->legacy-init "unknown global init ~s" init)]))

(define (bytes-value->bytes x)
  (cond
    [(bytes? x) x]
    [(list? x) (list->bytes x)]
    [else (error 'legacy-init->core-init "bad bytes init ~s" x)]))

(define (legacy-init->core-init init)
  (cond
    [(not init) #f]
    [(and (pair? init) (eq? (car init) 'i) (= 2 (length init)))
     (cir:make-init-imm (cadr init))]
    [(and (pair? init) (eq? (car init) 'g) (= 2 (length init)))
     (cir:make-init-global-ref (legacy-label->label (cadr init)))]
    [(and (pair? init) (eq? (car init) 'c) (= 2 (length init)))
     (cir:make-init-code-ref (legacy-label->label (cadr init)))]
    [(and (pair? init) (eq? (car init) 'bytes) (= 2 (length init)))
     (cir:make-init-bytes (bytes-value->bytes (cadr init)))]
    [else
     (error 'legacy-init->core-init "unknown legacy global init ~s" init)]))

(define (core-global->legacy-core-global g)
  (oir:make-core-global
   (label->legacy-label (cir:core-global-label g))
   (core-type->legacy-type (cir:core-global-type g))
   (core-init->legacy-init (cir:core-global-init g))))

(define (legacy-core-global->core-global g id [srcloc #f])
  (define loc
    (cond
      [(not srcloc) #f]
      [(ci:srcloc? srcloc) srcloc]
      [else (legacy-src->srcloc srcloc)]))
  (cir:make-core-global
   id
   (legacy-label->label (oir:core-global-label g))
   (legacy-type->core-type (oir:core-global-type g))
   (legacy-init->core-init (oir:core-global-init g))
   loc))

(define (core-module-index->legacy-core-module index globals funs)
  (define path
    (let ([mid (cir:core-module-index-module-id index)])
      (if (ci:module-id? mid) (ci:entity-id->datum mid) mid)))
  (oir:make-core-module
   path
   (for/list ([g (in-list globals)])
     (core-global->legacy-core-global g))
   (for/list ([f (in-list funs)])
     (core-function->legacy-core-fun f))))

(define (synthetic-label-sym chain)
  (string->symbol (format "~s" chain)))

(define (synthetic-function-id module-id chain)
  (ci:make-function-id
   module-id
   (ci:make-symbol-id module-id 'value 'runtime (synthetic-label-sym chain))))

(define (synthetic-global-id module-id chain)
  (ci:make-global-id
   module-id
   (ci:make-symbol-id module-id 'value 'runtime (synthetic-label-sym chain))))

;; Legacy core modules do not carry entry labels or entity IDs.  IDs can be
;; supplied explicitly; otherwise deterministic synthetic IDs are derived from
;; the labels.  `entry-label` defaults to the first function label.
(define (legacy-core-module->core-module-parts
         legacy-module module-id
         #:function-ids [function-ids #f]
         #:global-ids [global-ids #f]
         #:entry-label [entry-label #f]
         #:image-init-label [image-init-label #f])
  (unless (oir:core-module? legacy-module)
    (error 'legacy-core-module->core-module-parts
           "not a legacy core module: ~s" legacy-module))
  (define lglobals (oir:core-module-globals legacy-module))
  (define lfuns (oir:core-module-funs legacy-module))
  (define gids
    (or global-ids
        (for/list ([g (in-list lglobals)])
          (synthetic-global-id
           module-id
           (legacy-label->chain (oir:core-global-label g))))))
  (define fids
    (or function-ids
        (for/list ([f (in-list lfuns)])
          (synthetic-function-id
           module-id
           (legacy-label->chain (oir:core-fun-label f))))))
  (unless (= (length gids) (length lglobals))
    (error 'legacy-core-module->core-module-parts
           "global id count mismatch: ~a ids for ~a globals"
           (length gids) (length lglobals)))
  (unless (= (length fids) (length lfuns))
    (error 'legacy-core-module->core-module-parts
           "function id count mismatch: ~a ids for ~a functions"
           (length fids) (length lfuns)))
  (define globals
    (for/list ([g (in-list lglobals)] [id (in-list gids)])
      (legacy-core-global->core-global g id #f)))
  (define funs
    (for/list ([f (in-list lfuns)] [id (in-list fids)])
      (legacy-core-fun->core-function f id #f)))
  (define entry
    (or entry-label
        (and (pair? funs) (cir:core-function-label (car funs)))
        #f))
  (define index
    (cir:make-core-module-index module-id gids fids entry image-init-label))
  (values index globals funs))

(define (legacy-core-module->core-module-index
         legacy-module module-id
         #:function-ids [function-ids #f]
         #:global-ids [global-ids #f]
         #:entry-label [entry-label #f]
         #:image-init-label [image-init-label #f])
  (call-with-values
      (lambda ()
        (legacy-core-module->core-module-parts
         legacy-module module-id
         #:function-ids function-ids
         #:global-ids global-ids
         #:entry-label entry-label
         #:image-init-label image-init-label))
    (lambda (index _globals _funs) index)))

;; ---------------------------------------------------------------------------
;; frame layout

(define (legacy-frame-layout->frame-layout l)
  (unless (oframe:frame-layout? l)
    (error 'legacy-frame-layout->frame-layout
           "not a legacy frame-layout: ~s" l))
  (ca:make-frame-layout
   (oframe:frame-layout-size l)
   (oframe:frame-layout-align l)
   (oframe:frame-layout-header l)
   (oframe:frame-layout-params l)
   (oframe:frame-layout-slots l)))

(define (frame-layout->legacy-frame-layout l)
  (unless (ca:frame-layout? l)
    (error 'frame-layout->legacy-frame-layout
           "not a frame-layout: ~s" l))
  (oframe:make-frame-layout
   (ca:frame-layout-size l)
   (ca:frame-layout-align l)
   (ca:frame-layout-header l)
   (ca:frame-layout-params l)
   (ca:frame-layout-slots l)))

;; ---------------------------------------------------------------------------
;; asm program

(define (legacy-asm-operand->new op)
  (cond
    [(oasm:asm-sym? op)
     (ca:make-asm-operand-sym (legacy-label->label (oasm:asm-sym-label op)))]
    [(symbol? op) (ca:make-asm-operand-reg op)]
    [(integer? op) (ca:make-asm-operand-imm op)]
    [else
     (error 'legacy-asm-operand->new "unsupported asm operand ~s" op)]))

(define (new-asm-operand->legacy op)
  (cond
    [(ca:asm-operand-reg? op) (ca:asm-operand-reg-preg op)]
    [(ca:asm-operand-imm? op) (ca:asm-operand-imm-value op)]
    [(ca:asm-operand-sym? op)
     (oasm:asm-sym (label->legacy-label (ca:asm-operand-sym-label op)))]
    [else
     (error 'new-asm-operand->legacy "unknown asm operand ~s" op)]))

(define (legacy-asm-item->new it)
  (cond
    [(oasm:asm-label? it)
     (ca:make-asm-label-item (legacy-label->label (oasm:asm-label-name it)))]
    [(oasm:asm-insn? it)
     (ca:make-asm-insn-item
      (oasm:asm-insn-mnemonic it)
      (for/list ([op (in-list (oasm:asm-insn-operands it))])
        (legacy-asm-operand->new op)))]
    [(oasm:asm-raw? it)
     (ca:make-asm-raw-item
      (oasm:asm-raw-datum it)
      (legacy-src->srcloc (oasm:asm-raw-src it)))]
    [else
     (error 'legacy-asm-item->new "bad legacy asm item ~s" it)]))

(define (new-asm-item->legacy it)
  (cond
    [(ca:asm-label-item? it)
     (oasm:asm-label (label->legacy-label (ca:asm-label-item-name it)))]
    [(ca:asm-insn-item? it)
     (apply oasm:asm-insn
            (ca:asm-insn-item-mnemonic it)
            (for/list ([op (in-list (ca:asm-insn-item-operands it))])
              (new-asm-operand->legacy op)))]
    [(ca:asm-raw-item? it)
     (oasm:asm-raw
      (ca:asm-raw-item-datum it)
      (src-value->legacy-src (ca:asm-raw-item-srcloc it)))]
    [else
     (error 'new-asm-item->legacy "bad asm item ~s" it)]))

(define (legacy-asm-items->asm-program items)
  (ca:make-asm-program
   (for/list ([it (in-list items)])
     (legacy-asm-item->new it))))

(define (legacy-asm->asm-program a)
  (unless (oasm:asm? a)
    (error 'legacy-asm->asm-program "not a legacy asm program: ~s" a))
  (legacy-asm-items->asm-program (oasm:asm-items a)))

(define (asm-program->legacy-asm p)
  (unless (ca:asm-program? p)
    (error 'asm-program->legacy-asm "not an asm-program: ~s" p))
  (oasm:make-asm
   (for/list ([it (in-list (ca:asm-program-items p))])
     (new-asm-item->legacy it))))

;; ---------------------------------------------------------------------------
;; data items

(define (data-value->legacy v)
  (cond
    [(ci:label? v) (label->legacy-label v)]
    [else v]))

(define (data-item->legacy-data-item it)
  (cond
    [(ca:align-item? it)
     (list 'align (ca:align-item-value it))]
    [(ca:label-item? it)
     (list 'label (label->legacy-label (ca:label-item-name it)))]
    [(ca:value-item? it)
     (list 'value (ca:value-item-size it)
           (data-value->legacy (ca:value-item-value it)))]
    [(ca:reserve-item? it)
     (list 'reserve (ca:reserve-item-size it))]
    [(ca:bytes-item? it)
     (list 'bytes (ca:bytes-item-bytes it))]
    [else
     (error 'data-item->legacy-data-item "bad data item ~s" it)]))

(define (legacy-data-item->data-item it)
  (cond
    [(and (pair? it) (eq? (car it) 'align) (= 2 (length it)))
     (ca:make-align-item (cadr it))]
    [(and (pair? it) (eq? (car it) 'label) (= 2 (length it)))
     (ca:make-label-item (legacy-label->label (cadr it)))]
    [(and (pair? it) (eq? (car it) 'value) (= 3 (length it)))
     (ca:make-value-item (cadr it) (caddr it))]
    [(and (pair? it) (eq? (car it) 'reserve) (= 2 (length it)))
     (ca:make-reserve-item (cadr it))]
    [(and (pair? it) (eq? (car it) 'bytes) (= 2 (length it)))
     (ca:make-bytes-item (bytes-value->bytes (cadr it)))]
    [else
     (error 'legacy-data-item->data-item "bad legacy data item ~s" it)]))

(define (data-items->legacy-data-items items)
  (for/list ([it (in-list items)])
    (data-item->legacy-data-item it)))

(define (legacy-data-items->data-items items)
  (for/list ([it (in-list items)])
    (legacy-data-item->data-item it)))
