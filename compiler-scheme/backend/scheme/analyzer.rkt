#lang racket/base

;; Single instruction analyzer for scheme LIR (S2).
;;
;; liveness, regalloc, assign, optimize, and emit all consume sl-info instead
;; of re-deriving uses/defs/effects/safepoint/site information.  All scheme LIR
;; vregs are tagged values (slot class `value`).

(provide (struct-out sl-info)
         analyze-sl-instr
         analyze-sl-term
         analyze-sl-item
         sl-info-pure?
         sl-info-barrier?
         sl-info-reads-memory?
         sl-info-writes-memory?
         sl-info-trap?
         sl-info-clobbers-all?
         sl-info-call?
         sl-info-alloc?
         sl-info-safepoint?
         sl-info-capture?
         sl-info-prompt-call?
         sl-info-site
         sl-info-tailcall?
         sl-info-uses-set
         sl-info-defs-set)

(require racket/list
         racket/set
         "lir.rkt")

;; uses/defs/all-vregs: sorted lists of dense vreg ids.
;; effects: canonical sorted list of effect symbols; pure is '(pure).
;; clobbers: 'all or '().
;; Safepoint sites are classified by alloc?/call?/capture?; capture allocates a
;; continuation/snapshot region through its runtime helper.
(struct sl-info
  (uses defs all-vregs effects clobbers safepoint site alloc call tailcall capture
    prompt-call)
  #:transparent)

(define (sorted-unique xs) (sort (remove-duplicates xs) <))
(define (sorted-effects xs) (sort (remove-duplicates xs) symbol<?))

(define (operand-vreg-id o)
  (cond
    [(sl-vreg? o) (sl-vreg-id o)]
    [(or (sl-imm? o) (sl-preg? o) (sl-slot? o)
         (sl-global-ref? o) (sl-label? o))
     #f]
    [else (error 'scheme-analyzer "invalid operand: ~s" o)]))

(define (optional-vreg-id o)
  (and o (operand-vreg-id o)))

(define (operand-list-vreg-ids os)
  (for/list ([o (in-list (vector->list os))]
             #:when (sl-vreg? o))
    (sl-vreg-id o)))

(define (make-info uses defs
                   #:effects [effects '(pure)]
                   #:clobbers [clobbers '()]
                   #:safepoint? [safepoint #f]
                   #:site [site #f]
                   #:alloc? [alloc #f]
                   #:call? [call #f]
                   #:tailcall? [tailcall #f]
                   #:capture? [capture #f]
                   #:prompt-call? [prompt-call #f])
  (define u (sorted-unique uses))
  (define d (sorted-unique defs))
  (sl-info u d (sorted-unique (append u d))
           (sorted-effects effects) clobbers safepoint site
           alloc call tailcall capture prompt-call))

(define (prim-effects op)
  (case op
    [(eq? not null? pair? %values? %mark-set?) '(pure)]
    [(%values-count %values-ref %mark-set-count %mark-set-ref)
     '(reads-memory trap)]
    [(%single-value) '(reads-memory trap)]
    [(%arity-error) '(trap)]
    [(%type-error) '(trap)]
    [(%unspecified) '(pure)]
    [(boolean? fixnum? char? string? vector? bytevector? symbol?
      hash? procedure?)
     '(pure)]
    [(char->integer integer->char) '(trap)]
    [(char=? char<? char<=? char>? char>=?) '(trap)]
    [(string-length vector-length bytevector-length)
     '(reads-memory trap)]
    [(string-ref vector-ref bytevector-u8-ref)
     '(reads-memory trap)]
    [(string-set! vector-set! bytevector-u8-set!)
     '(writes-memory trap)]
    [(%symbol-id %symbol-from-id) '(trap)]
    [(%hash-buckets %hash-count %hash-mode) '(reads-memory trap)]
    [(%hash-count-set!) '(writes-memory trap)]
    [(car cdr) '(reads-memory trap)]
    [(%get-current-prompt %get-current-winders %get-current-frame-marks
      %get-current-frame-id)
     '(reads-memory)]
    [(%set-current-prompt! %set-current-winders! %set-current-frame-marks!)
     '(writes-memory)]
    [(%current-mark-set-first) '(reads-memory trap)]
    [(%continuation-winders %continuation-prompt-chain
      %continuation-boundary-tag) '(reads-memory trap)]
    [(%no-matching-prompt) '(trap)]
    [(%abort-to-prompt) '(reads-memory writes-memory trap)]
    [(%resume-delimited-continuation %resume-composable-continuation
      %apply-delimited-continuation %apply-composable-continuation)
     '(call reads-memory writes-memory trap)]
    [(%prompt-tag %prompt-handler %prompt-parent %prompt-outer-k
      %prompt-entry-winders %mark-key %mark-val %mark-next
      %winder-before %winder-after %winder-parent %winder-origin %winder-depth)
     '(reads-memory trap)]
    [(%winder-compute-depth!) '(writes-memory trap)]
    [(+ - * = < <= > >=) '(trap)]
    [else (error 'scheme-analyzer "unknown scheme primitive ~a" op)]))

(define (analyze-sl-instr inst)
  (cond
    [(sl-param? inst)
     (make-info '() (filter values (list (optional-vreg-id (sl-param-dst inst)))))]
    [(sl-const? inst)
     (make-info '() (filter values (list (optional-vreg-id (sl-const-dst inst)))))]
    [(sl-mov? inst)
     (make-info (filter values (list (operand-vreg-id (sl-mov-src inst))))
                (filter values (list (optional-vreg-id (sl-mov-dst inst)))))]
    [(sl-local-load? inst)
     (make-info '() (filter values (list (optional-vreg-id (sl-local-load-dst inst))))
                #:effects '(reads-memory))]
    [(sl-local-store? inst)
     (make-info (filter values (list (operand-vreg-id (sl-local-store-src inst))))
                '()
                #:effects '(writes-memory))]
    [(sl-free-load? inst)
     (make-info (filter values (list (operand-vreg-id (sl-free-load-self inst))))
                (filter values (list (optional-vreg-id (sl-free-load-dst inst))))
                #:effects '(reads-memory))]
    [(sl-free-store? inst)
     (make-info (filter values
                        (list (operand-vreg-id (sl-free-store-self inst))
                              (operand-vreg-id (sl-free-store-src inst))))
                '()
                #:effects '(writes-memory))]
    [(sl-box-alloc? inst)
     (make-info (filter values (list (operand-vreg-id (sl-box-alloc-init inst))))
                (filter values (list (optional-vreg-id (sl-box-alloc-dst inst))))
                #:effects '(alloc)
                #:safepoint? #t
                #:site (sl-box-alloc-site inst)
                #:alloc? #t)]
    [(sl-box-ref? inst)
     (make-info (filter values (list (operand-vreg-id (sl-box-ref-box inst))))
                (filter values (list (optional-vreg-id (sl-box-ref-dst inst))))
                #:effects '(reads-memory trap))]
    [(sl-box-set!? inst)
     (make-info (filter values
                        (list (operand-vreg-id (sl-box-set!-box inst))
                              (operand-vreg-id (sl-box-set!-src inst))))
                '()
                #:effects '(writes-memory trap))]
    [(sl-obj-alloc? inst)
     (make-info '()
                (filter values (list (optional-vreg-id (sl-obj-alloc-dst inst))))
                #:effects '(alloc)
                #:safepoint? #t
                #:site (sl-obj-alloc-site inst)
                #:alloc? #t)]
    [(sl-alloc-dyn? inst)
     (make-info (filter values
                        (list (operand-vreg-id (sl-alloc-dyn-len inst))
                              (operand-vreg-id (sl-alloc-dyn-fill inst))))
                (filter values (list (optional-vreg-id (sl-alloc-dyn-dst inst))))
                #:effects '(alloc trap)
                #:safepoint? #t
                #:site (sl-alloc-dyn-site inst)
                #:alloc? #t)]
    [(sl-load? inst)
     (make-info (filter values (list (operand-vreg-id (sl-load-addr inst))))
                (filter values (list (optional-vreg-id (sl-load-dst inst))))
                #:effects '(reads-memory))]
    [(sl-store? inst)
     (make-info (filter values
                        (list (operand-vreg-id (sl-store-value inst))
                              (operand-vreg-id (sl-store-addr inst))))
                '()
                #:effects '(writes-memory))]
    [(sl-global-load? inst)
     (make-info '() (filter values (list (optional-vreg-id (sl-global-load-dst inst))))
                #:effects '(reads-memory))]
    [(sl-global-store? inst)
     (make-info (filter values (list (operand-vreg-id (sl-global-store-src inst))))
                '()
                #:effects '(writes-memory))]
    [(sl-prim? inst)
     (define args (sl-prim-args inst))
     (unless (vector? args)
       (error 'scheme-analyzer "sl-prim args must be a vector"))
     (make-info (operand-list-vreg-ids args)
                (filter values (list (optional-vreg-id (sl-prim-dst inst))))
                #:effects (prim-effects (sl-prim-op inst)))]
    [(sl-closure-alloc? inst)
     (define fvs (sl-closure-alloc-free-vals inst))
     (unless (vector? fvs)
       (error 'scheme-analyzer "sl-closure-alloc free-vals must be a vector"))
     (make-info (operand-list-vreg-ids fvs)
                (filter values (list (optional-vreg-id (sl-closure-alloc-dst inst))))
                #:effects '(alloc)
                #:safepoint? #t
                #:site (sl-closure-alloc-site inst)
                #:alloc? #t)]
    [(sl-call? inst)
     (define args (sl-call-args inst))
     (unless (vector? args)
       (error 'scheme-analyzer "sl-call args must be a vector"))
     (make-info (append (filter values (list (operand-vreg-id (sl-call-callee inst))))
                        (operand-list-vreg-ids args))
                (filter values (list (optional-vreg-id (sl-call-dst inst))))
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory trap)
                #:safepoint? #t
                #:site (sl-call-site inst)
                #:call? #t)]
    [(sl-call-direct? inst)
     (define args (sl-call-direct-args inst))
     (unless (vector? args)
       (error 'scheme-analyzer "sl-call-direct args must be a vector"))
     (make-info (operand-list-vreg-ids args)
                (filter values (list (optional-vreg-id (sl-call-direct-dst inst))))
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory trap)
                #:safepoint? #t
                #:site (sl-call-direct-site inst)
                #:call? #t)]
    [(sl-call-with-prompt? inst)
     (make-info (filter values
                        (list (operand-vreg-id (sl-call-with-prompt-proc inst))
                              (operand-vreg-id (sl-call-with-prompt-prompt inst))))
                (filter values
                        (list (optional-vreg-id (sl-call-with-prompt-dst inst))))
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory trap)
                #:safepoint? #t
                #:site (sl-call-with-prompt-site inst)
                #:call? #t
                #:prompt-call? #t)]
    [(sl-capture? inst)
     (make-info '()
                (filter values (list (optional-vreg-id (sl-capture-dst inst))))
                #:clobbers 'all
                #:effects '(alloc reads-memory writes-memory trap)
                #:safepoint? #t
                #:site (sl-capture-site inst)
                #:capture? #t)]
    [(sl-capture-delimited? inst)
     (make-info (filter values (list (operand-vreg-id (sl-capture-delimited-tag inst))))
                (filter values (list (optional-vreg-id (sl-capture-delimited-dst inst))))
                #:clobbers 'all
                #:effects '(alloc reads-memory writes-memory trap)
                #:safepoint? #t
                #:site (sl-capture-delimited-site inst)
                #:capture? #t)]
    [(sl-resume? inst)
     (make-info (filter values
                        (list (operand-vreg-id (sl-resume-cont inst))
                              (operand-vreg-id (sl-resume-value inst))))
                '()
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory trap))]
    [(sl-marks-bundle? inst)
     (make-info (filter values
                        (list (operand-vreg-id (sl-marks-bundle-tag inst))))
                (filter values
                        (list (optional-vreg-id (sl-marks-bundle-dst inst))))
                #:effects '(alloc reads-memory writes-memory trap)
                #:safepoint? #t
                #:site (sl-marks-bundle-site inst)
                #:alloc? #t)]
    [else
     (error 'scheme-analyzer "not a scheme LIR instruction: ~s" inst)]))

(define (analyze-sl-term term)
  (cond
    [(sl-jump? term)
     (make-info '() '())]
    [(sl-branch? term)
     (make-info (filter values
                        (list (operand-vreg-id (sl-branch-a term))
                              (operand-vreg-id (sl-branch-b term))))
                '())]
    [(sl-ret? term)
     (make-info (filter values (list (operand-vreg-id (sl-ret-value term)))) '())]
    [(sl-tailcall? term)
     (define args (sl-tailcall-args term))
     (unless (vector? args)
       (error 'scheme-analyzer "sl-tailcall args must be a vector"))
     (make-info (append (filter values (list (operand-vreg-id (sl-tailcall-callee term))))
                        (operand-list-vreg-ids args))
                '()
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory tailcall trap)
                #:safepoint? #f
                #:site (sl-tailcall-site term)
                #:tailcall? #t)]
    [(sl-tailcall-direct? term)
     (define args (sl-tailcall-direct-args term))
     (unless (vector? args)
       (error 'scheme-analyzer "sl-tailcall-direct args must be a vector"))
     (make-info (operand-list-vreg-ids args)
                '()
                #:clobbers 'all
                #:effects '(call reads-memory writes-memory tailcall trap)
                #:safepoint? #f
                #:site (sl-tailcall-direct-site term)
                #:tailcall? #t)]
    [else
     (error 'scheme-analyzer "not a scheme LIR terminator: ~s" term)]))

(define (analyze-sl-item item)
  (cond
    [(sl-instruction? item) (analyze-sl-instr item)]
    [(sl-terminator? item) (analyze-sl-term item)]
    [else (error 'scheme-analyzer "not a scheme LIR item: ~s" item)]))

;; ---------------------------------------------------------------------------
;; queries

(define (sl-info-pure? info) (equal? (sl-info-effects info) '(pure)))
(define (sl-info-barrier? info)
  (or (not (sl-info-pure? info))
      (not (null? (sl-info-clobbers info)))))
(define (sl-info-reads-memory? info)
  (and (memq 'reads-memory (sl-info-effects info)) #t))
(define (sl-info-writes-memory? info)
  (and (memq 'writes-memory (sl-info-effects info)) #t))
(define (sl-info-trap? info)
  (and (memq 'trap (sl-info-effects info)) #t))
(define (sl-info-clobbers-all? info) (eq? (sl-info-clobbers info) 'all))
(define (sl-info-call? info) (and (sl-info-call info) #t))
(define (sl-info-alloc? info) (and (sl-info-alloc info) #t))
(define (sl-info-safepoint? info) (and (sl-info-safepoint info) #t))
(define (sl-info-tailcall? info) (and (sl-info-tailcall info) #t))
(define (sl-info-capture? info) (and (sl-info-capture info) #t))
(define (sl-info-prompt-call? info) (and (sl-info-prompt-call info) #t))
(define (sl-info-uses-set info)
  (for/set ([v (in-list (sl-info-uses info))]) v))
(define (sl-info-defs-set info)
  (for/set ([v (in-list (sl-info-defs info))]) v))
