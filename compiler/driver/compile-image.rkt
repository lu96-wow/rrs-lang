#lang racket/base

;; Image driver for the 0019 front end.  First slice: rt modules + one layout
;; module + bind-rt-entry.  asm modules and layout-bind requests are next.

(provide (struct-out image-result)
         compile-image)

(require racket/list
         racket/match
         "../common/api.rkt"
         "../types/api.rkt"
         "../core/api.rkt"
         "../regalloc/api.rkt"
         "../frontend/api.rkt"
         "../lang/rt/api.rkt"
         "../lang/asm/api.rkt"
         "../asm-region/api.rkt"
         "../layout/api.rkt"
         "../backend/api.rkt"
         "analyze-program.rkt")

(struct image-result
  (analysis bir sections sizes layout image entry build code-map positions asm-listing)
  #:transparent)

(define (layout-module? exp)
  (eq? (module-expansion-lang exp) 'layout))

(define (find-layout-expansion pa)
  (define expansions (program-expansion-expansions (program-analysis-expansion pa)))
  (for/first ([(p e) (in-hash expansions)] #:when (layout-module? e)) e))

(define (expanded-layout-form exp)
  (append (list 'module (module-expansion-path exp) 'layout)
          (map stx->datum (module-expansion-syntax-stream exp))))

(define (layout-entry-of form)
  (for/first ([d (in-list (module-form-body form))]
              #:when (and (pair? d) (eq? (car d) 'entry)))
    (cadr d)))

(define (protocol-target-id x form)
  (cond
    [(identifier? x) x]
    [else
     (define els (syntax-list-elements x))
     (cond
       [(and els (memq (stx-e (car els)) '(value type macro))
             (identifier? (cadr els)))
        (cadr els)]
       [else (error 'image "bad protocol target: ~a" (stx->datum form))])]))

(define (resolve-protocol-key id form)
  (define b (resolve id 0 'value (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous) (error 'image "ambiguous protocol target: ~a" (stx->datum form))]
    [(binding? b) (hname-id (binding-hname b))]
    [else (error 'image "unbound protocol target: ~a" (stx->datum form))]))

(define (pick-rt-entry pa)
  (define entries (link-protocol-entries (program-expansion-protocol
                                          (program-analysis-expansion pa))))
  (define e (findf (lambda (x) (eq? (protocol-entry-kind x) 'bind-rt-entry)) entries))
  (unless e
    (error 'image "full image requires exactly one bind-rt-entry"))
  (define form (protocol-entry-form e))
  (define els (syntax-list-elements form))
  (match els
    [(list _ id)
     (resolve-protocol-key (protocol-target-id id form) form)]
    [_ (error 'image "bad bind-rt-entry")]))

(define (find-fun-key pa key)
  (define checked (program-analysis-checked pa))
  (for*/first ([p (in-list (program-analysis-runtime-order pa))]
               #:when (hash-has-key? checked p)
               [d (in-list (rt-module-defs (hash-ref checked p)))]
               #:when (define-fun-expr? d)
               #:when (equal? (define-fun-expr-key d) key))
    (define-fun-expr-key d)))

(define (local-def checked key)
  (findf (lambda (d)
           (cond
             [(define-var-expr? d) (equal? (define-var-expr-key d) key)]
             [(define-fun-expr? d) (equal? (define-fun-expr-key d) key)]
             [else #f]))
         (rt-module-defs checked)))

(define (layout-bind-requests pa)
  (define expansions (program-expansion-expansions (program-analysis-expansion pa)))
  (define out '())
  (for ([path (in-list (program-analysis-runtime-order pa))]
        #:when (hash-has-key? (program-analysis-checked pa) path))
    (define checked (hash-ref (program-analysis-checked pa) path))
    (define exp (hash-ref expansions path))
    (for ([item (in-list (module-expansion-protocol exp))])
      (define kind (car item))
      (define form (cadr item))
      (when (memq kind '(layout-bind override-layout-bind))
        (define els (syntax-list-elements form))
        (match els
          [(list _ id-syn sym-syn)
           (define id (protocol-target-id id-syn form))
           (define key* (resolve-protocol-key id form))
           (define def (local-def checked key*))
           (unless def (error 'image "layout-bind target not found: ~a" (stx->datum form)))
           (define target (key-name key*))
           (define kind*
             (cond [(define-var-expr? def) 'variable]
                   [(define-fun-expr? def) 'procedure]
                   [else (error 'image "bad layout-bind target")]))
           (define type*
             (cond [(define-var-expr? def) (define-var-expr-type def)]
                   [(define-fun-expr? def)
                    (lambda-ptr-type
                     (append (if (symbol? path) (list path) path)
                             (list (key-name (define-fun-expr-key def)))))]
                   [else #f]))
           (set! out (cons (layout-bind-request path target key* kind* type*
                                                (stx-e sym-syn))
                           out))]
          [_ (error 'image "bad layout-bind: ~a" (stx->datum form))]))))
  (reverse out))

(define (pinned-names requests)
  (for/hash ([r (in-list requests)])
    (values (layout-bind-request-key r)
            (layout-bind-request-symbol r))))


(define (asm-module->b-section am)
  (define path (asm-module-path am))
  (define head (append path '(text)))
  (define blocks
    (append
     (list (cons 'block (cons (list head) '())))
     (for/list ([b (in-list (asm-module-blocks am))])
       (cons 'block (cons (list (asm-block-label b)) (asm-block-instrs b))))))
  (b-section (list path 'text) blocks '()
             (append (list head)
                     (for/list ([b (in-list (asm-module-blocks am))])
                       (asm-block-label b)))
             '()))

(define (compile-image pa [params (default-image-params)])
  (define layout-exp (find-layout-expansion pa))
  (unless layout-exp
    (error 'image "full image requires exactly one layout module"))
  (define layout-form (expanded-layout-form layout-exp))
  (define entry-chain (layout-entry-of layout-form))
  (unless entry-chain
    (error 'image "full image requires a layout (entry …) declaration"))

  (define checked
    (for/list ([p (in-list (program-analysis-runtime-order pa))]
               #:when (hash-has-key? (program-analysis-checked pa) p))
      (hash-ref (program-analysis-checked pa) p)))

  (define rt-entry-key (find-fun-key pa (pick-rt-entry pa)))
  (unless rt-entry-key
    (error 'image "bind-rt-entry target not found in checked rt modules"))

  (define requests (layout-bind-requests pa))
  (define pinned (pinned-names requests))
  (define asm-table (program-analysis-asm pa))
  (define asm-paths
    (for/list ([p (in-list (program-analysis-runtime-order pa))]
               #:when (hash-has-key? asm-table p))
      p))
  (define asm-modules (for/list ([p (in-list asm-paths)]) (hash-ref asm-table p)))
  (define asm-sections (map asm-module->b-section asm-modules))

  (define bir0 (lower-program checked #:pinned pinned))
  (verify-module bir0)
  ;; asm 先校验并准备 checked/liveness；随后统一分配把 slot interval 和
  ;; asm vreg 放进同一个 machine 分配图；最后只做 native 化。
  (define asm-prep
    (prepare-asm-regions bir0
                         #:effects vasm-instr-effects
                         #:physical-register? vasm-physical-register?
                         #:normalize-preg normalize-physical-register))
  (define bir1 (assign-slot-registers bir0 #:asm asm-prep))
  (define bir (finish-asm-regions bir1 asm-prep
                                  #:native vasm-instr->native
                                  #:spill-load asm-spill-load
                                  #:spill-store asm-spill-store
                                  #:normalize-preg normalize-physical-register))

  (define-values (sections collect-order)
    (collect-sections bir params #t
                      #:extra-sections asm-sections
                      #:extra-modules asm-paths
                      #:rt-entry rt-entry-key))
  (define sizes (measure-sections sections params (image-params-target params)))
  (define layout0
    (elaborate-layout layout-form
                      #:sizes sizes
                      #:module-order collect-order
                      #:pre-place '()))
  (define-values (layout _layout-pinned)
    (resolve-layout-bindings layout0 requests))
  (define-values (image entry-addr build)
    (emit-image bir params
                #:image layout
                #:extra-sections asm-sections
                #:entry-chain entry-chain
                #:rt-entry rt-entry-key))
  (image-result pa bir sections sizes layout image entry-addr build
                 (code-offset-map build sections)
                 (code-positions build sections)
                 (asm-listing build sections)))
