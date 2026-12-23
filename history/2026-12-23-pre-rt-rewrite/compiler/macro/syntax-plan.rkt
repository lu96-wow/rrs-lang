#lang racket/base

;; Shared compile-time plans for syntax-rules / syntax-case patterns and
;; templates.
;;
;; The plan compiler computes pattern-variable depths once, checks ellipsis
;; placement/depth at compile time, and records every template node's own
;; syntax object so introduced identifiers keep their definition-site scopes,
;; srcloc, and properties.  Matching uses a fixed-tail split instead of
;; backtracking over repetition lengths.

(provide
 (struct-out pvar)
 compile-pattern-plan
 compile-template-plan
 match-plan
 expand-template-plan
 expand-template-from-bindings
 plan-pvars
 pattern-var-depths)

(require racket/list
         "../common/api.rkt"
         "../common/error.rkt"
         "syntax-pattern.rkt")

;; ---------------------------------------------------------------------------
;; pattern plan

(struct pvar (id name depth) #:transparent)
(struct p-lit (syntax) #:transparent)
(struct p-wild () #:transparent)
(struct p-var (pvar) #:transparent)
(struct p-datum (datum) #:transparent)
(struct p-nil () #:transparent)
(struct p-list (pre repeat post tail) #:transparent)
(struct p-vector (inner) #:transparent)

;; repeat is #f or (cons sub-plan levels) (levels is currently always 1 in
;; patterns; consecutive pattern ellipses are rejected like Racket).

(define (literal-syms lits)
  (for/list ([l (in-list lits)])
    (unless (identifier? l)
      (raise-syntax-error 'syntax-rules "literal must be an identifier" l))
    (stx-e l)))

(define (split-spine-cells s)
  (let loop ([node s] [acc '()])
    (cond
      [(syntax-end? node) (values (reverse acc) node)]
      [(syntax-pair? node)
       (loop (syntax-cdr node) (cons node acc))]
      [else (values (reverse acc) node)])))

(define (pattern-add-pvar! pvars id depth)
  (define sym (stx-e id))
  (define old
    (for/first ([pv (in-list (unbox pvars))]
                #:when (or (eq? (pvar-name pv) sym)
                           (bound-identifier=? (pvar-id pv) id)))
      pv))
  (when old
    (raise-syntax-error 'syntax-rules "duplicate pattern variable" id))
  (define pv (pvar id sym depth))
  (set-box! pvars (append (unbox pvars) (list pv)))
  (p-var pv))

(define (compile-pattern-plan pat lits ellipsis-sym [initial-depth 0])
  (define lit-syms (literal-syms lits))
  (define pvars (box '()))

  (define (compile p depth)
    (cond
      [(identifier? p)
       (define sym (stx-e p))
       (cond
         [(eq? sym '_) (p-wild)]
         [(eq? sym ellipsis-sym)
          (raise-syntax-error 'syntax-rules "misplaced ellipsis in pattern" p)]
         [(memq sym lit-syms) (p-lit p)]
         [else (pattern-add-pvar! pvars p depth)])]
      [(syntax-end? p) (p-nil)]
      [(pair? (stx-e p))
       (define-values (cells tail) (split-spine-cells p))
       (compile-list-plan cells tail depth)]
      [(vector? (stx-e p))
       (define elems
         (for/list ([x (in-list (vector->list (stx-e p)))])
           (define cell (stx (cons x (make-syntax-nil (stx-scopes x)
                                                       (stx-srcloc x)
                                                       (stx-props x)))
                             (stx-scopes x) (stx-srcloc x) (stx-props x)))
           cell))
       (define tail (make-syntax-nil (stx-scopes p) (stx-srcloc p)
                                     (stx-props p)))
       (p-vector (compile-list-plan elems tail depth))]
      [else (p-datum (stx-e p))]))

  (define (compile-list-plan cells tail depth)
    (define tokens '())
    (define repeat-count 0)
    (let loop ([cs cells])
      (cond
        [(null? cs) (void)]
        [else
         (define cell (car cs))
         (define elem (syntax-car cell))
         (define nexts (cdr cs))
         (cond
           [(and (identifier? elem) (eq? (stx-e elem) ellipsis-sym))
            (raise-syntax-error 'syntax-rules
                                "misplaced ellipsis in pattern" elem)]
           [(and (pair? nexts)
                 (ellipsis? (syntax-car (car nexts)) ellipsis-sym))
            (when (pair? (cdr nexts))
              (define after (syntax-car (cadr nexts)))
              (when (ellipsis? after ellipsis-sym)
                (raise-syntax-error 'syntax-rules
                                    "misplaced ellipsis in pattern" after)))
            (set! repeat-count (add1 repeat-count))
            (define sub (compile elem (add1 depth)))
            (set! tokens (append tokens (list (list 'repeat sub))))
            (loop (cdr nexts))]
           [else
            (set! tokens (append tokens (list (list 'fixed (compile elem depth)))))
            (loop nexts)])]))

    (unless (<= repeat-count 1)
      (raise-syntax-error 'syntax-rules
                          "too many ellipses in pattern"
                          (and (pair? cells) (syntax-car (car cells)) boundary)))
    (define tail-plan (compile tail depth))
    (define pre '())
    (define repeat #f)
    (define post '())
    (for ([tok (in-list tokens)])
      (case (car tok)
        [(repeat)
         (set! repeat (cons (cadr tok) 1))]
        [(fixed)
         (if repeat
             (set! post (append post (list (cadr tok))))
             (set! pre (append pre (list (cadr tok))))) ]))
    (p-list pre repeat post tail-plan))

  (define boundary
    (and (stx? pat) (or (stx-srcloc pat) pat)))

  (define plan (compile pat initial-depth))
  (values plan (unbox pvars)))

(define (pattern-var-depths pat lits ellipsis-sym)
  (define-values (_plan pvars)
    (compile-pattern-plan pat lits ellipsis-sym))
  (for/list ([pv (in-list pvars)])
    (cons (pvar-name pv) (pvar-depth pv))))


;; ---------------------------------------------------------------------------
;; matching

(define (hash-merge! a b)
  (for/fold ([out a]) ([(k v) (in-hash b)])
    (hash-set out k v)))

(define (match-plan plan form cmp)
  (cond
    [(p-wild? plan) (hash)]
    [(p-lit? plan)
     (and (identifier? form)
          (cmp (p-lit-syntax plan) form)
          (hash))]
    [(p-datum? plan)
     (define e (stx-e form))
     (and (not (pair? e))
          (not (vector? e))
          (equal? (p-datum-datum plan) e)
          (hash))]
    [(p-nil? plan)
     (and (syntax-end? form) (hash))]
    [(p-var? plan)
     (hash (pvar-name (p-var-pvar plan)) form)]
    [(p-vector? plan)
     (and (vector? (stx-e form))
          (let* ([elems (vector->list (stx-e form))]
                 [tail (make-syntax-nil (stx-scopes form)
                                        (stx-srcloc form)
                                        (stx-props form))])
            (match-list-plan (p-vector-inner plan) elems tail cmp #f)))]
    [(p-list? plan)
     (and (or (syntax-pair? form) (syntax-end? form))
          (let-values ([(cells tail) (split-spine-cells form)])
            (match-list-plan plan
                             (for/list ([c (in-list cells)]) (syntax-car c))
                             tail cmp form)))]
    [else #f]))

(define (match-repeat-sub sub forms cmp)
  (define pvars (plan-pvars sub))
  (cond
    [(null? forms)
     (for/hash ([pv (in-list pvars)])
       (values (pvar-name pv) '()))]
    [else
     ;; Every repeated match must bind the same set of pvars.  Accumulate
     ;; values per pvar in source order; any failed element fails the match.
     (define rows
       (for/list ([f (in-list forms)])
         (match-plan sub f cmp)))
     (and (andmap values rows)
          (for/hash ([pv (in-list pvars)])
            (define name (pvar-name pv))
            (values name
                    (for/list ([row (in-list rows)])
                      (hash-ref row name)))))]))

(define (drop-spine s n)
  (let loop ([s s] [n n])
    (if (zero? n) s (loop (syntax-cdr s) (sub1 n)))))

(define (match-list-plan plan forms tail cmp [whole-form #f])
  (define pre (p-list-pre plan))
  (define repeat (p-list-repeat plan))
  (define post (p-list-post plan))
  (define tail-plan (p-list-tail plan))
  (define total (length forms))
  (define pre-n (length pre))
  (define post-n (length post))
  (define (match-fixed plans elems)
    (and (= (length plans) (length elems))
         (let loop ([ps plans] [es elems] [acc (hash)])
           (cond
             [(null? ps) acc]
             [else
              (define b (match-plan (car ps) (car es) cmp))
              (if b
                  (loop (cdr ps) (cdr es) (hash-merge! acc b))
                  #f)]))))
  (cond
    [(not repeat)
     (and (>= total pre-n)
          (let ([b (match-fixed pre (take forms pre-n))])
            (and b
                 (if whole-form
                     (let ([bt (match-plan tail-plan
                                           (drop-spine whole-form pre-n)
                                           cmp)])
                       (and bt (hash-merge! b bt)))
                     (and (= total pre-n)
                          (let ([bt (match-plan tail-plan tail cmp)])
                            (and bt (hash-merge! b bt))))))))]
    [else
     (define sub (car repeat))
     (and (>= total (+ pre-n post-n))
          (let* ([prefix (take forms pre-n)]
                 [middle (take (drop forms pre-n)
                               (- total pre-n post-n))]
                 [suffix (drop forms (- total post-n))]
                 [bpre (match-fixed pre prefix)])
            (and bpre
                 (let* ([bmid (match-repeat-sub sub middle cmp)]
                        [bpost (match-fixed post suffix)])
                   (and bmid
                        bpost
                        (let ([bt (match-plan tail-plan tail cmp)])
                          (and bt
                               (hash-merge!
                                (hash-merge! (hash-merge! bpre bmid) bpost)
                                bt))))))))]))

;; ---------------------------------------------------------------------------
;; template plan

(struct t-node (syntax) #:transparent)
(struct t-var (pvar) #:transparent)
(struct t-token (plan cell) #:transparent)
(struct t-list (tokens tail tail-node syntax) #:transparent)
(struct t-repeat (sub levels syntax) #:transparent)
(struct t-vector (tokens syntax) #:transparent)

(define (plan-pvars plan)
  (define acc '())
  (define (walk p)
    (cond
      [(or (p-var? p) (t-var? p))
       (define pv (if (p-var? p) (p-var-pvar p) (t-var-pvar p)))
       (set! acc (cons pv acc))]
      [(p-list? p)
       (for ([x (in-list (p-list-pre p))]) (walk x))
       (when (p-list-repeat p)
         (walk (car (p-list-repeat p))))
       (for ([x (in-list (p-list-post p))]) (walk x))
       (walk (p-list-tail p))]
      [(p-vector? p) (walk (p-vector-inner p))]
      [(t-list? p)
       (for ([tok (in-list (t-list-tokens p))]) (walk (t-token-plan tok)))
       (when (t-list-tail p) (walk (t-list-tail p)))]
      [(t-repeat? p) (walk (t-repeat-sub p))]
      [(t-vector? p)
       (for ([tok (in-list (t-vector-tokens p))]) (walk (t-token-plan tok)))]
      [else (void)]))
  (walk plan)
  (define seen (make-hash))
  (for/list ([pv (in-list (reverse acc))]
             #:unless (hash-has-key? seen (pvar-name pv)))
    (hash-set! seen (pvar-name pv) #t)
    pv))

(define (split-spine-cells/template s)
  (split-spine-cells s))

(define (find-pvar pvar-table id)
  (define sym (stx-e id))
  (hash-ref pvar-table sym #f))

(define (pvar-eq? pv id)
  (define pid (pvar-id pv))
  (if (and pid (stx? pid))
      (bound-identifier=? pid id)
      (eq? (pvar-name pv) (stx-e id))))

(define (lookup-pvar pvar-table id)
  (define direct (find-pvar pvar-table id))
  (if direct
      direct
      ;; Runtime syntax-case pvars may have no definition-site id; fall back to
      ;; a bound-identifier/name scan.
      (for/first ([(k pv) (in-hash pvar-table)]
                  #:when (pvar-eq? pv id))
        pv)))

(define (compile-template-plan tmpl pvar-table ellipsis-sym [ambient 0])
  (define (compile-node t dim [escaped? #f])
    (cond
      [(identifier? t)
       (define sym (stx-e t))
       (define pv (lookup-pvar pvar-table t))
       (cond
         [pv
          (when (< dim (pvar-depth pv))
            (raise-syntax-error 'syntax-rules
                                "pattern variable used with too few ellipses"
                                t))
          (t-var pv)]
         [(and (not escaped?) (eq? sym ellipsis-sym))
          (raise-syntax-error 'syntax-rules "misplaced ellipsis in template" t)]
         [else (t-node t)])]
      [(syntax-end? t) (t-node t)]
      [(pair? (stx-e t))
       (define-values (cells tail-node) (split-spine-cells/template t))
       ;; (... template) escapes ellipses in template.  For (... ...) the
       ;; result is the single literal ellipsis identifier.
       (cond
         [(and (not escaped?)
               (pair? cells)
               (ellipsis? (syntax-car (car cells)) ellipsis-sym))
          (define rest-cells (cdr cells))
          (cond
            [(and (pair? rest-cells)
                  (null? (cdr rest-cells))
                  (syntax-end? tail-node))
             (compile-node (syntax-car (car rest-cells)) dim #t)]
            [(syntax-end? tail-node)
             (compile-node (syntax-cdr t) dim #t)]
            [else
             (raise-syntax-error 'syntax-rules
                                 "bad ellipsis escape in template"
                                 t)])]
         [else
          (define tokens
            (parse-template-tokens
             (for/list ([c (in-list cells)]) (cons (syntax-car c) c))
             dim escaped?))
          (define tail-plan
            (if (syntax-end? tail-node)
                #f
                (compile-node tail-node dim escaped?)))
          (t-list tokens tail-plan tail-node t)])]
      [(vector? (stx-e t))
       (define entries
         (for/list ([x (in-list (vector->list (stx-e t)))])
           (cons x x)))
       (t-vector (parse-template-tokens entries dim escaped?) t)]
      [else (t-node t)]))

  (define (parse-template-tokens entries dim escaped?)
    (let loop ([es entries] [acc '()])
      (cond
        [(null? es) (reverse acc)]
        [else
         (define elem (car (car es)))
         (define cell (cdr (car es)))
         (define rest (cdr es))
         (cond
           [(and (not escaped?) (ellipsis? elem ellipsis-sym))
            (raise-syntax-error 'syntax-rules "misplaced ellipsis in template" elem)]
           [else
            (define-values (ellipsis-count after)
              (if escaped?
                  (values 0 rest)
                  (let count ([rs rest] [n 0])
                    (cond
                      [(and (pair? rs)
                            (ellipsis? (car (car rs)) ellipsis-sym))
                       (count (cdr rs) (add1 n))]
                      [else (values n rs)]))))
            (cond
              [(zero? ellipsis-count)
               (define plan (compile-node elem dim escaped?))
               (loop after (cons (t-token plan cell) acc))]
              [else
               (define plan (compile-node elem (+ dim ellipsis-count) escaped?))
               (define pvs (plan-pvars plan))
               ;; Each level of this repetition needs a pattern variable deep
               ;; enough to supply that dimension.
               (for ([k (in-range 1 (add1 ellipsis-count))])
                 (unless (for/or ([pv (in-list pvs)])
                           (>= (pvar-depth pv) (+ dim k)))
                   (raise-syntax-error 'syntax-rules
                                       "too many ellipses in template"
                                       elem)))
               (loop after
                     (cons (t-token (t-repeat plan ellipsis-count elem) cell) acc))])])])))

  (compile-node tmpl ambient))

(define (expand-template-plan plan env)
  (cond
    [(t-node? plan) (t-node-syntax plan)]
    [(t-var? plan)
     (define pv (t-var-pvar plan))
     (define v (hash-ref env (pvar-name pv) #f))
     (when (list? v)
       (raise-syntax-error 'syntax-rules
                           "pattern variable used with too few ellipses"
                           (pvar-id pv)))
     v]
    [(t-list? plan)
     (define expanded-tokens
       (for/list ([tok (in-list (t-list-tokens plan))])
         (define vals (expand-token tok env))
         (for/list ([v (in-list vals)])
           (cons v (t-token-cell tok)))))
     (define elems (append* (for/list ([xs (in-list expanded-tokens)])
                              (map car xs))))
     (define cells (append* (for/list ([xs (in-list expanded-tokens)])
                              (map cdr xs))))
     (define tail
       (cond
         [(t-list-tail plan) (expand-template-plan (t-list-tail plan) env)]
         [else (t-list-tail-node plan)]))
     (let loop ([es (reverse elems)] [cs (reverse cells)] [out tail])
       (cond
         [(null? es) out]
         [else
          (define cell (car cs))
          (loop (cdr es) (cdr cs)
                (stx (cons (car es) out)
                     (stx-scopes cell)
                     (stx-srcloc cell)
                     (stx-props cell)))]))]
    [(t-vector? plan)
     (define elems
       (append*
        (for/list ([tok (in-list (t-vector-tokens plan))])
          (expand-token tok env))))
     (define s (t-vector-syntax plan))
     (stx (list->vector elems) (stx-scopes s) (stx-srcloc s) (stx-props s))]
    [(t-repeat? plan)
     ;; A t-repeat is normally expanded by its enclosing list/vector token.
     (raise-syntax-error 'syntax-rules "misplaced ellipsis in template"
                         (t-repeat-syntax plan))]
    [else (error 'expand-template-plan "unknown plan")]))

(define (expand-token tok env)
  (define plan (t-token-plan tok))
  (cond
    [(t-repeat? plan)
     (expand-repeat (t-repeat-sub plan) (t-repeat-levels plan) env
                    (t-repeat-syntax plan))]
    [else (list (expand-template-plan plan env))]))

(define (expand-repeat sub levels env syntax)
  (let loop ([levels levels] [env env])
    (cond
      [(zero? levels)
       (list (expand-template-plan sub env))]
      [else
       (define pvars (plan-pvars sub))
       (define list-pvars
         (for/list ([pv (in-list pvars)]
                    #:when (list? (hash-ref env (pvar-name pv) #f)))
           pv))
       (when (null? list-pvars)
         (raise-syntax-error 'syntax-rules
                             "too many ellipses in template"
                             syntax))
       (define n (length (hash-ref env (pvar-name (car list-pvars)))))
       (for ([pv (in-list (cdr list-pvars))])
         (unless (= n (length (hash-ref env (pvar-name pv))))
           (raise-syntax-error 'syntax-rules
                               "pattern variables have incompatible ellipsis lengths"
                               syntax)))
       (append*
        (for/list ([i (in-range n)])
          (define env*
            (for/fold ([e env]) ([pv (in-list pvars)])
              (define name (pvar-name pv))
              (define v (hash-ref e name #f))
              (if (list? v)
                  (hash-set e name (list-ref v i))
                  e)))
          (loop (sub1 levels) env*)))])))

;; Runtime entry used by syntax-case's `syntax` form.  Bindings use the shape
;; (symbol depth . value) so empty nested repetitions still have a known depth.
(define (expand-template-from-bindings template bindings defctx
                                       [ellipsis-sym '...])
  (define pvar-table
    (for/hash ([b (in-list bindings)])
      (define name (car b))
      (define depth (cadr b))
      (values name (pvar #f name depth))))
  (define env
    (for/hash ([b (in-list bindings)])
      (values (car b) (cddr b))))
  (define plan (compile-template-plan template pvar-table ellipsis-sym 0))
  (expand-template-plan plan env))
