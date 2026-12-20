#lang racket/base

;; Inline asm lowering: binding analysis, fixed registers, effects, and core asm
;; instruction construction.

(provide lower-asm)

(require racket/list
         "../../compiler/common/diagnostic.rkt"
         "../../compiler/common/sexp.rkt"
         "../../compiler/core/api.rkt"
         "../datum.rkt"
         "state.rkt")

;; ---------------------------------------------------------------------------
;; inline asm

;; Inline asm is an analysis boundary, not an allocation boundary.  in/out/inout
;; reuse the existing scalar vreg; only temp creates a new asm-local vreg.
(define (lower-asm ctx env st e)
  (define src (ast-src e))
  (define bind-spec (ast-asm-bind e))
  (define fixed-spec (ast-asm-fixed e))
  (define effects (ast-asm-effects e))
  (define instrs (ast-asm-instrs e))
  (define-values (st1 bind-id bind-core mode-map first-out diags post-writes-rev)
    (for/fold ([st st] [bid '()] [bcore '()] [mm '()] [first #f] [ds '()] [post '()])
              ([b (in-list bind-spec)])
      (define bad
        (make-diagnostic 'rt-lower "malformed asm bind entry" b
                         #:srcloc (src->srcloc src)))
      (cond
        [(not (and (list? b)
                   (= 4 (length b))
                   (symbol? (car b))
                   (symbol? (cadr b))))
         (values st bid bcore mm first (cons bad ds) post)]
        [else
         (define name (car b))
         (define mode (cadr b))
         (define key (caddr b))
         (define vtype (cadddr b))
         (case mode
           [(in out inout)
            (define loc (env-lookup env key))
            (cond
              [(and loc (loc-vreg? loc))
               (define id (loc-id loc))
               (values st
                       (cons (cons name id) bid)
                       (cons (list name id mode) bcore)
                       (cons (cons name mode) mm)
                       (if (and (memq mode '(out inout)) (not first))
                           id first)
                       ds post)]
              [(and loc (loc-global? loc))
               ;; Module/imported globals are memory locations, not vregs.
               ;; Materialize in/inout with global-get before the asm and write
               ;; out/inout back with global-set after it.
               (define-values (vid st-ready)
                 (let-values ([(id st*) (new-vreg st vtype 'asm
                                                 (symbol->string name))])
                   (if (memq mode '(in inout))
                       (values id
                               (emit-global-get st* src (core-v id)
                                                (core-g (loc-label loc))))
                       (values id st*))))
               (values st-ready
                       (cons (cons name vid) bid)
                       (cons (list name vid mode) bcore)
                       (cons (cons name mode) mm)
                       (if (and (memq mode '(out inout)) (not first))
                           vid first)
                       ds
                       (if (memq mode '(out inout))
                           (cons (cons (loc-label loc) vid) post)
                           post))]
              [else
               (values st bid bcore mm first
                       (cons (make-diagnostic
                              'rt-lower
                              "asm in/out binding must be a scalar vreg"
                              b
                              #:srcloc (src->srcloc src))
                             ds)
                       post)])]
           [(temp)
            (define-values (id st*) (new-vreg st vtype 'asm name))
            (values st*
                    (cons (cons name id) bid)
                    (cons (list name id mode) bcore)
                    (cons (cons name mode) mm)
                    first ds post)]
           [else
            (values st bid bcore mm first
                    (cons (make-diagnostic
                           'rt-lower "unknown asm binding mode" b
                           #:srcloc (src->srcloc src))
                          ds)
                    post)])])))

  (define-values (fixed-core fixed-names diags2)
    (for/fold ([fc '()] [fn '()] [ds diags])
              ([f (in-list fixed-spec)])
      (define bad
        (make-diagnostic 'rt-lower "malformed asm fixed-reg entry" f
                         #:srcloc (src->srcloc src)))
      (cond
        [(not (and (list? f)
                   (= 2 (length f))
                   (symbol? (car f))
                   (symbol? (cadr f))))
         (values fc fn (cons bad ds))]
        [else
         (define name (car f))
         (define preg0 (cadr f))
         ;; Canonicalize ABI aliases (s7..s11, a0, ...) to xN at the core
         ;; boundary; invalid names stay as-is and are diagnosed by asm-check.
         (define preg (or (canonical-gpr-name preg0) preg0))
         (define p (assoc name bind-id))
         (cond
           [(not p)
            (values fc fn
                    (cons (make-diagnostic
                           'rt-lower "asm fixed-reg names an unbound asm-name" f
                           #:srcloc (src->srcloc src))
                          ds))]
           [else
            (values (cons (list (cdr p) preg) fc)
                    (cons (list name preg) fn)
                    ds)])])))

  (define-values (reads writes asm-diags)
    (asm-check bind-id fixed-names mode-map effects instrs
               #:srcloc (src->srcloc src)))
  (define st2 (add-diagnostics st1 (append diags diags2 asm-diags)))
  (define core-asm
    (list 'asm src
          (list 'bind (reverse bind-core))
          (list 'fixed (reverse fixed-core))
          (list 'effects effects)
          (list 'reads reads)
          (list 'writes writes)
          (list 'instrs instrs)))
  (define st3 (emit-instr st2 core-asm))
  (define st4
    (for/fold ([s st3]) ([pw (in-list (reverse post-writes-rev))])
      (emit-instr s (i 'global-set src (core-g (car pw)) (core-v (cdr pw))))))
  (values (if first-out (core-v first-out) (core-i 0)) st4))
