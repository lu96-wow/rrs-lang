#lang racket/base

;; Language analysis stage (0019): consume the expanded streams and fill the
;; interface value/type signature tables.  First slice: rt only.

(provide (struct-out program-analysis)
         analyze-program)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../frontend/api.rkt"
         "../lang/rt/api.rkt"
         "../lang/asm/api.rkt")

(struct program-analysis
  (expansion interfaces runtime-order declarations bodies checked asm)
  #:transparent)

(define (unwrap-require form)
  (define els (syntax-list-elements form))
  (cond
    [(and els (eq? (stx-e (car els)) 'override))
     (unwrap-require (cadr els))]
    [(and els (eq? (stx-e (car els)) 'require)) els]
    [else (error 'modules "bad require form: ~a" (stx->datum form))]))

(define (analyze-program pe)
  (define interfaces (make-hash))
  (for ([(p i) (in-hash (program-expansion-interfaces pe))])
    (hash-set! interfaces p i))
  (define declarations (make-hash))
  (define bodies (make-hash))
  (define checked (make-hash))
  (define asm-modules (make-hash))
  (define states (make-hash))
  (define order-rev '())
  (define stack '())

  (define (state p) (hash-ref states p 'unstarted))

  ;; The boot asm module refers to the program-wide `rt-entry` alias.
  (define expansion-table (program-expansion-expansions pe))
  (define rt-entry-chain
    (for*/first ([p (in-hash-keys expansion-table)]
                 [item (in-list (module-expansion-protocol (hash-ref expansion-table p)))]
                 #:when (eq? (car item) 'bind-rt-entry))
      (match (stx->datum (cadr item))
        [(list 'bind-rt-entry name)
         (append (if (symbol? p) (list p) p) (list name))]
        [_ #f])))

  (define (merge! table name payload what)
    (define old (hash-ref table name #f))
    (when (and old (not (equal? old payload)))
      (error 'modules "import name ~a comes from two different ~a bindings" name what))
    (hash-set! table name payload))

  (define (analyze-one! path)
    (case (state path)
      [(analyzed) (hash-ref interfaces path)]
      [(analyzing)
       (error 'modules "runtime value/type cycle: ~a"
              (reverse (cons path stack)))]
      [else
       (hash-set! states path 'analyzing)
       (set! stack (cons path stack))
       (define expansion (hash-ref (program-expansion-expansions pe) path))
       (define lang (module-expansion-lang expansion))
       (define old-iface (hash-ref interfaces path))

       (cond
         [(eq? lang 'asm)
          (define imported-labels (make-hash))
          (when rt-entry-chain
            (hash-set! imported-labels 'rt-entry rt-entry-chain))
          (for ([req-form (in-list (module-expansion-requires expansion))])
            (define els (unwrap-require req-form))
            (for ([spec-syn (in-list (cdr els))])
              (define spec (stx->datum spec-syn))
              (for ([dep (in-list (require-spec-paths spec))])
                (define dep-iface (analyze-one! dep))
                (for ([e (in-list (resolve-require-exports spec dep-iface))])
                  (match-define (list name space payload) e)
                  (case space
                    [(label)
                     (define old (hash-ref imported-labels name #f))
                     (when (and old (not (equal? old payload)))
                       (error 'modules "asm label import ~a conflict" name))
                     (hash-set! imported-labels name payload)]
                    [(value)
                     (when (eq? (car payload) 'procedure)
                       (define info (cdr payload))
                       (define chain
                         (append (if (symbol? dep) (list dep) dep)
                                 (list (key-name (fun-info-key info)))))
                       (define old (hash-ref imported-labels name #f))
                       (when (and old (not (equal? old chain)))
                         (error 'modules "asm import ~a conflict" name))
                       (hash-set! imported-labels name chain))]
                    [else (void)])))))
          (define am
            (parse-asm-module path
                              (map stx->datum (module-expansion-syntax-stream expansion))
                              (provide-form-datums (module-interface-provides old-iface))
                              imported-labels))
          (define new-iface
            (make-module-interface path lang
                                   (module-interface-macro-exports old-iface)
                                   (module-interface-requires old-iface)
                                   (module-interface-provides old-iface)
                                   (module-interface-protocol old-iface)
                                   #:label-exports (asm-module-exports am)))
          (hash-set! asm-modules path am)
          (hash-set! interfaces path new-iface)
          (hash-set! states path 'analyzed)
          (set! stack (cdr stack))
          (set! order-rev (cons path order-rev))
          new-iface]
         [(not (eq? lang 'rt))
          (hash-set! states path 'analyzed)
          (set! stack (cdr stack))
          (set! order-rev (cons path order-rev))
          old-iface]
         [else
          (define imported-values (make-hash))
          (define imported-types (make-hash))
          (for ([req-form (in-list (module-expansion-requires expansion))])
            (define els (unwrap-require req-form))
            (for ([spec-syn (in-list (cdr els))])
              (define spec (stx->datum spec-syn))
              (when (require-spec-may-import-value/type? spec)
                (for ([dep (in-list (require-spec-paths spec))])
                  (define dep-iface (analyze-one! dep))
                  (for ([e (in-list (resolve-require-exports spec dep-iface))])
                    (match-define (list name space payload) e)
                    (case space
                      [(value) (merge! imported-values name payload 'value)]
                      [(type) (merge! imported-types name payload 'type)]
                      [(label) (void)]
                      [(macro) (void)]))))))

          (define stream
            (normalize-rt-forms (module-expansion-syntax-stream expansion)))
          (define decls
            (declare-rt-module path
                               stream
                               #:imports imported-values
                               #:type-imports imported-types))
          (define annotated
            (annotate-rt-body stream
                              (rt-declarations-types decls)
                              #:funs (rt-declarations-funs decls)
                              #:type-by-hname (rt-declarations-type-by-hname decls)
                              #:fun-by-hname (rt-declarations-fun-by-hname decls)))
          (define-values (value-exports type-exports)
            (resolve-rt-provides decls
                                 (module-interface-provides old-iface)
                                 #:imported-values imported-values
                                 #:imported-types imported-types))
          (define new-iface
            (make-module-interface path lang
                                   (module-interface-macro-exports old-iface)
                                   (module-interface-requires old-iface)
                                   (module-interface-provides old-iface)
                                   (module-interface-protocol old-iface)
                                   #:value-exports value-exports
                                   #:type-exports type-exports))
          ;; Program-wide hygienic environment.  Macro-introduced free
          ;; identifiers may resolve to a provider's private binding; that
          ;; binding's hname must be usable from this module's parse/typecheck.
          (define program-fun-by-hname (make-hash))
          (define program-global-by-hname (make-hash))
          (define program-type-by-hname (make-hash))
          (define (collect-decls! d)
            (for ([(hn info) (in-hash (rt-declarations-fun-by-hname d))])
              (hash-set! program-fun-by-hname hn info))
            (for ([(hn b) (in-hash (rt-declarations-global-by-hname d))])
              (hash-set! program-global-by-hname hn b))
            (for ([(hn t) (in-hash (rt-declarations-type-by-hname d))])
              (hash-set! program-type-by-hname hn t)))
          (for ([(p d) (in-hash declarations)]) (collect-decls! d))
          (collect-decls! decls)
          (define parsed
            (parse-rt-module path decls annotated
                             #:exports (module-interface-value-exports new-iface)
                             #:fun-by-hname program-fun-by-hname
                             #:global-by-hname program-global-by-hname
                             #:type-by-hname program-type-by-hname))
          (define all-funs
            (for/hash ([(hn info) (in-hash program-fun-by-hname)])
              (values (hname-id hn) info)))
          (define program-globals
            (for/hash ([(hn b) (in-hash program-global-by-hname)])
              (values (hname-id hn) (var-binding-type b))))
          (define typechecked-module
            (typecheck-module parsed
                              #:funs all-funs
                              #:globals program-globals))
          ;; Constant-fold pure expressions (including cond tests) before the
          ;; CFG checks, so a compile-time-selected cond branch also removes
          ;; that branch's dead-block obligations.
          (define checked-module (optimize-module typechecked-module))
          ;; Definite assignment, full-path return, reachability and tail shape.
          (for ([d (in-list (rt-module-defs checked-module))]
                #:when (define-fun-expr? d))
            (core-check! (flow-function d)))
          (hash-set! declarations path decls)
          (hash-set! bodies path annotated)
          (hash-set! checked path checked-module)
          (hash-set! interfaces path new-iface)
          (hash-set! states path 'analyzed)
          (set! stack (cdr stack))
          (set! order-rev (cons path order-rev))
          new-iface])]))

  ;; Analyze every module.  Dependency recursion chooses the runtime order.
  (for ([p (in-list (program-expansion-order pe))])
    (analyze-one! p))

  ;; Protocol target checks need declarations, so they run after analysis.
  (define rt-entry-count (box 0))

  (define (protocol-id x form)
    (cond
      [(identifier? x) x]
      [else
       (define els (syntax-list-elements x))
       (cond
         [(and els (memq (stx-e (car els)) '(value type macro))
               (identifier? (cadr els)))
          (cadr els)]
         [else (error 'modules "bad protocol identifier: ~a" (stx->datum form))])]))

  (define (protocol-value-hname id form)
    (define b (resolve id 0 'value (lambda (_p _s _n) #f)))
    (cond
      [(eq? b 'ambiguous)
       (error 'modules "ambiguous protocol target: ~a" (stx->datum form))]
      [(binding? b) (binding-hname b)]
      [else
       (error 'modules "protocol target is unbound: ~a" (stx->datum form))]))
  (define (check-protocol! path)
    (define expansion (hash-ref (program-expansion-expansions pe) path))
    (define decls (hash-ref declarations path #f))
    (when decls
      (define fun-by-hname (rt-declarations-fun-by-hname decls))
      (define global-by-hname (rt-declarations-global-by-hname decls))
      (for ([item (in-list (module-expansion-protocol expansion))])
        (match-define (list kind form) item)
        (define e (syntax-list-elements form))
        (case kind
          [(layout-bind override-layout-bind)
           (match e
             [(list _ id sym)
              (define id* (protocol-id id form))
              (define hn (protocol-value-hname id* form))
              (unless (or (hash-has-key? fun-by-hname hn)
                          (hash-has-key? global-by-hname hn))
                (error 'modules "layout-bind target ~a is not a value defined in this module"
                       (stx-e id*)))
              (unless (symbol? (stx-e sym))
                (error 'modules "layout-bind symbol must be a symbol: ~a" (stx->datum form)))]
             [_ (error 'modules "bad layout-bind: ~a" (stx->datum form))])]
          [(bind-rt-entry override-bind-rt-entry)
           (match e
             [(list _ id)
              (define id* (protocol-id id form))
              (define hn (protocol-value-hname id* form))
              (define info (hash-ref fun-by-hname hn #f))
              (unless info
                (error 'modules "bind-rt-entry ~a: must name a define-fun in this module"
                       (stx-e id*)))
              (unless (null? (fun-info-formals info))
                (error 'modules "bind-rt-entry ~a: entry function must take no parameters"
                       (stx-e id*)))
              (set-box! rt-entry-count (add1 (unbox rt-entry-count)))]
             [_ (error 'modules "bad bind-rt-entry: ~a" (stx->datum form))])]
          [else (void)]))))
  (for ([p (in-list (reverse order-rev))]) (check-protocol! p))
  (when (> (unbox rt-entry-count) 1)
    (error 'modules "exactly one bind-rt-entry is allowed per program; got ~a"
           (unbox rt-entry-count)))

  (program-analysis pe interfaces (reverse order-rev) declarations bodies checked asm-modules))
