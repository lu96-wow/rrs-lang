#lang racket/base

;; Layer 4 world/link/image builder for the rt world.
;;
;; Consumes backend/store facets and produces the rt world artifact, ABI layout,
;; image plan and final flat image.  Outward/store values are new typed records
;; from rebuild/core/artifact.rkt.  Legacy tagged-list artifacts are only used
;; internally when calling the compat linker/compose-image kernel and are
;; converted back before being written to the store.

(provide register-world-image-facets!
         build-rt-world-image!
         (struct-out abi-layout)
         ;; deterministic datum projections (also useful to tests)
         world-id-datum
         label-datum
         export-datum
         import-datum
         section-datum
         world-artifact-datum
         image-plan-datum
         image-datum
         abi-layout-datum)

(require racket/list
         racket/match
         racket/string
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in ca: "../core/artifact.rkt")
         (prefix-in cm: "../core/module.rkt")
         (prefix-in cir: "../core/ir.rkt")
         (prefix-in ct: "../core/types.rkt")
         (prefix-in cdecl: "../core/declaration.rkt")
         "../driver/session.rkt"
         (prefix-in bridge: "../backend/bridge-core.rkt")
         (prefix-in oasm: "../compat/compiler/core/asm.rkt")
         (prefix-in oworld: "../compat/compiler/core/world.rkt")
         (prefix-in oplan: "../compat/compiler/core/image-plan.rkt")
         (prefix-in oimage: "../compat/compiler/core/image.rkt")
         (prefix-in oboot: "../compat/compiler/core/rt-boot.rkt")
         (prefix-in oinit: "../compat/compiler/core/world-init.rkt")
         (prefix-in oabi: "../compat/compiler/core/rt-abi.rkt")
         (prefix-in olink: "../compat/compiler/core/link-contract.rkt"))

;; ---------------------------------------------------------------------------
;; ABI layout record

(struct abi-layout
  (link-abi
   context-label context-size context-align context-offsets
   init-desc-size init-desc-align init-desc-offsets
   rt-stack-label rt-stack-end-label rt-stack-size
   rt-arena-label rt-arena-end-label rt-arena-size)
  #:transparent)

(define (make-rt-abi-layout)
  (abi-layout olink:LINK-ABI-VERSION
              oabi:rt-context-label oabi:rt-context-size 16
              oabi:rt-context-offsets
              oabi:rt-init-desc-size 8 oabi:rt-init-desc-offsets
              oabi:rt-stack-label oabi:rt-stack-end-label
              oabi:rt-stack-size
              oabi:rt-arena-label oabi:rt-arena-end-label
              oabi:rt-arena-size))

;; ---------------------------------------------------------------------------
;; deterministic datum projections

(define (label-chain l)
  (cond
    [(ci:label? l) (ci:label->chain l)]
    [(list? l) (append* (map label-chain l))]
    [else (list l)]))

(define (label-datum l)
  (cons 'label (label-chain l)))

(define (world-id-datum w)
  (if (ci:world-id? w)
      (list 'world-id (ci:world-id-name w))
      (ci:entity-id->datum w)))

(define (code-abi-param-datum p)
  (list 'param
        (list 'index (ca:code-abi-param-index p))
        (list 'offset (ca:code-abi-param-offset p))
        (list 'kind (ca:code-abi-param-kind p))
        (list 'width (ca:code-abi-param-width p))
        (list 'align (ca:code-abi-param-align p))))

(define (code-ret-datum r)
  (list 'ret
        (list 'kind (ca:code-ret-kind r))
        (list 'width (ca:code-ret-width r))))

(define (code-abi-datum a)
  (list 'code-abi
        (list 'frame-size (ca:code-abi-frame-size a))
        (list 'header (ca:code-abi-header a))
        (list 'params
              (for/list ([p (in-list (ca:code-abi-params a))])
                (code-abi-param-datum p)))
        (list 'ret (code-ret-datum (ca:code-abi-ret a)))))

(define (export-datum e)
  (cond
    [(ca:code-export? e)
     (list 'code-export
           (label-datum (ca:code-export-symbol e))
           (code-abi-datum (ca:code-export-abi e)))]
    [(ca:data-export? e)
     (list 'data-export
           (label-datum (ca:data-export-symbol e))
           (list 'size (ca:data-export-size e))
           (list 'align (ca:data-export-align e)))]
    [(ca:anchor-export? e)
     (list 'anchor-export
           (label-datum (ca:anchor-export-symbol e))
           (list 'section (ca:anchor-export-section-name e))
           (list 'position (ca:anchor-export-position e)))]
    [else (ci:printable-value e)]))

(define (import-datum i)
  (cond
    [(ca:code-import? i)
     (list 'code-import
           (label-datum (ca:code-import-symbol i))
           (code-abi-datum (ca:code-import-abi i)))]
    [(ca:data-import? i)
     (list 'data-import
           (label-datum (ca:data-import-symbol i))
           (list 'size (ca:data-import-size i))
           (list 'align (ca:data-import-align i)))]
    [(ca:anchor-import? i)
     (list 'anchor-import
           (label-datum (ca:anchor-import-symbol i))
           (list 'section (ca:anchor-import-section-name i))
           (list 'position (ca:anchor-import-position i)))]
    [else (ci:printable-value i)]))

(define (asm-item-summary it)
  (cond
    [(ca:asm-label-item? it)
     (list 'label (label-chain (ca:asm-label-item-name it)))]
    [(ca:asm-insn-item? it)
     (list 'insn (ca:asm-insn-item-mnemonic it)
           (length (ca:asm-insn-item-operands it)))]
    [(ca:asm-raw-item? it)
     (list 'raw (ca:asm-raw-item-datum it))]
    [else 'item]))

(define (data-item-summary it)
  (cond
    [(ca:align-item? it) (list 'align (ca:align-item-value it))]
    [(ca:label-item? it)
     (list 'label (label-chain (ca:label-item-name it)))]
    [(ca:value-item? it)
     (list 'value (ca:value-item-size it))]
    [(ca:reserve-item? it) (list 'reserve (ca:reserve-item-size it))]
    [(ca:bytes-item? it)
     (list 'bytes (bytes-length (ca:bytes-item-bytes it)))]
    [else 'item]))

(define (section-item-summaries s)
  (define items (ca:section-items s))
  (if (eq? (ca:section-kind s) 'code)
      (map asm-item-summary items)
      (map data-item-summary items)))

(define (section-datum s)
  (list 'section
        (list 'name (ca:section-name s))
        (list 'kind (ca:section-kind s))
        (list 'align (ca:section-align s))
        (list 'item-count (length (ca:section-items s)))
        (list 'items (map (lambda (it)
                            (if (eq? (ca:section-kind s) 'code)
                                (asm-item-summary it)
                                (data-item-summary it)))
                          (ca:section-items s)))))

(define (world-artifact-datum a)
  (list 'world-artifact
        (list 'link-abi (ca:world-artifact-link-abi a))
        (list 'world (world-id-datum (ca:world-artifact-world a)))
        (list 'sections
              (for/list ([s (in-list (ca:world-artifact-sections a))])
                (list 'section
                      (list 'name (ca:section-name s))
                      (list 'kind (ca:section-kind s))
                      (list 'align (ca:section-align s))
                      (list 'item-count (length (ca:section-items s)))
                      (list 'labels
                            (for/list ([it (in-list (ca:section-items s))]
                                       #:when (if (eq? (ca:section-kind s) 'code)
                                                  (ca:asm-label-item? it)
                                                  (ca:label-item? it)))
                              (label-chain
                               (if (eq? (ca:section-kind s) 'code)
                                   (ca:asm-label-item-name it)
                                   (ca:label-item-name it))))))))
        (list 'exports
              (map export-datum (ca:world-artifact-exports a)))
        (list 'imports
              (map import-datum (ca:world-artifact-imports a)))))

(define (image-ref-datum r)
  (list 'ref
        (list 'world (world-id-datum (ca:image-ref-world-id r)))
        (list 'symbol (label-datum (ca:image-ref-symbol r)))))

(define (image-plan-datum p)
  (list 'image-plan
        (list 'link-abi (ca:image-plan-link-abi p))
        (list 'worlds
              (for/list ([w (in-list (ca:image-plan-worlds p))])
                (world-id-datum w)))
        (list 'boot (image-ref-datum (ca:image-plan-boot p)))
        (list 'entry (image-ref-datum (ca:image-plan-entry p)))
        (list 'init-desc (image-ref-datum (ca:image-plan-init-desc p)))
        (list 'context (image-ref-datum (ca:image-plan-context p)))
        (list 'section-order
              (for/list ([entry (in-list (ca:image-plan-section-order p))])
                (list (world-id-datum (car entry)) (cadr entry))))))

(define (bytes-preview b)
  (define n (bytes-length b))
  (define k (min n 16))
  (list 'byte-count n
        'prefix (for/list ([x (in-list (bytes->list (subbytes b 0 k)))]) x)
        (if (> n k) 'truncated 'complete)))

(define (symbol-row->datum row)
  (cond
    [(and (pair? row) (pair? (cdr row)))
     (list (if (ci:label? (car row))
               (label-chain (car row))
               (if (list? (car row)) (append* (map label-chain (car row)))
                   (list (car row))))
           (cadr row))]
    [(pair? row)
     (list (if (ci:label? (car row)) (label-chain (car row)) (list (car row)))
           (cdr row))]
    [else (ci:printable-value row)]))

(define (image-datum i)
  (list 'image
        (list 'base (ca:image-base i))
        (list 'entry (ca:image-entry i))
        (list 'segments
              (for/list ([s (in-list (ca:image-segments i))])
                (list 'segment
                      (list 'name (ca:image-segment-name s))
                      (list 'kind (ca:image-segment-kind s))
                      (list 'start (ca:image-segment-start s))
                      (list 'size (ca:image-segment-size s))
                      (list 'bytes
                            (let ([b (ca:image-segment-bytes s)])
                              (if (bytes? b) (bytes-length b) 0))))))
        (list 'symbols
              (for/list ([row (in-list (ca:image-symbols i))])
                (symbol-row->datum row)))
        (list 'bytes (bytes-preview (ca:image-bytes i)))))

(define (abi-layout-datum l)
  (list 'abi-layout
        (list 'link-abi (abi-layout-link-abi l))
        (list 'world-context
              (list 'label (abi-layout-context-label l))
              (list 'size (abi-layout-context-size l))
              (list 'align (abi-layout-context-align l))
              (list 'offsets (abi-layout-context-offsets l)))
        (list 'init-desc
              (list 'size (abi-layout-init-desc-size l))
              (list 'align (abi-layout-init-desc-align l))
              (list 'offsets (abi-layout-init-desc-offsets l)))
        (list 'rt-stack
              (list 'label (abi-layout-rt-stack-label l))
              (list 'end-label (abi-layout-rt-stack-end-label l))
              (list 'size (abi-layout-rt-stack-size l)))
        (list 'rt-arena
              (list 'label (abi-layout-rt-arena-label l))
              (list 'end-label (abi-layout-rt-arena-end-label l))
              (list 'size (abi-layout-rt-arena-size l)))))

;; ---------------------------------------------------------------------------
;; views

(define (register-pair! session facet entity-kind sexp-run summary-run)
  (session-register-view! session 'sexp facet entity-kind sexp-run
                          #:deterministic? #t)
  (session-register-view! session 'summary facet entity-kind summary-run
                          #:deterministic? #t))

(define (register-world-image-views! session)
  (register-pair!
   session 'world/sections 'world
   (lambda (v _store)
     (list 'world-sections
           (for/list ([s (in-list v)]) (section-datum s))))
   (lambda (v _store)
     (list 'world-sections
           (list 'count (length v))
           (list 'names (map ca:section-name v)))))
  (register-pair!
   session 'world/exports 'world
   (lambda (v _store)
     (list 'world-exports (map export-datum v)))
   (lambda (v _store)
     (list 'world-exports
           (list 'count (length v))
           (list 'symbols
                 (for/list ([e (in-list v)])
                   (cond
                     [(ca:code-export? e) (label-chain (ca:code-export-symbol e))]
                     [(ca:data-export? e) (label-chain (ca:data-export-symbol e))]
                     [(ca:anchor-export? e) (label-chain (ca:anchor-export-symbol e))]
                     [else 'unknown]))))))
  (register-pair!
   session 'world/imports 'world
   (lambda (v _store)
     (list 'world-imports (map import-datum v)))
   (lambda (v _store)
     (list 'world-imports (list 'count (length v)))))
  (register-pair!
   session 'world/abi-layout 'world
   (lambda (v _store) (abi-layout-datum v))
   (lambda (v _store)
     (list 'abi-layout
           (list 'link-abi (abi-layout-link-abi v))
           (list 'world-context-size (abi-layout-context-size v))
           (list 'init-desc-size (abi-layout-init-desc-size v))
           (list 'rt-stack-size (abi-layout-rt-stack-size v))
           (list 'rt-arena-size (abi-layout-rt-arena-size v)))))
  (register-pair!
   session 'world/artifact 'world
   (lambda (v _store) (world-artifact-datum v))
   (lambda (v _store)
     (list 'world-artifact
           (list 'link-abi (ca:world-artifact-link-abi v))
           (list 'world (world-id-datum (ca:world-artifact-world v)))
           (list 'sections (length (ca:world-artifact-sections v)))
           (list 'exports (length (ca:world-artifact-exports v)))
           (list 'imports (length (ca:world-artifact-imports v))))))
  (register-pair!
   session 'image/plan 'image
   (lambda (v _store) (image-plan-datum v))
   (lambda (v _store)
     (list 'image-plan
           (list 'link-abi (ca:image-plan-link-abi v))
           (list 'worlds
                 (map world-id-datum (ca:image-plan-worlds v)))
           (list 'boot (label-chain (ca:image-ref-symbol (ca:image-plan-boot v))))
           (list 'entry (label-chain (ca:image-ref-symbol (ca:image-plan-entry v))))
           (list 'sections
                 (length (ca:image-plan-section-order v))))))
  (register-pair!
   session 'image 'image
   (lambda (v _store) (image-datum v))
   (lambda (v _store)
     (list 'image
           (list 'base (ca:image-base v))
           (list 'entry (ca:image-entry v))
           (list 'segments
                 (for/list ([s (in-list (ca:image-segments v))])
                   (list (ca:image-segment-name s)
                         (ca:image-segment-kind s)
                         (ca:image-segment-size s))))
           (list 'symbols (length (ca:image-symbols v)))
           (list 'bytes (bytes-length (ca:image-bytes v))))))
  (void))

;; ---------------------------------------------------------------------------
;; facet registration

(define (register-world-image-facets! session)
  (define store (session-store session))
  (for ([spec
         (list
          (list 'world/sections 'world 'single '(listof section))
          (list 'world/exports 'world 'single '(listof export))
          (list 'world/imports 'world 'single '(listof import))
          (list 'world/abi-layout 'world 'single 'abi-layout)
          (list 'world/artifact 'world 'single 'world-artifact)
          (list 'image/plan 'image 'single 'image-plan)
          (list 'image 'image 'single 'image))])
    (match-define (list facet owner cardinality value-kind) spec)
    (ci:register-schema!
     store
     (ci:make-facet-schema facet owner cardinality value-kind
                           #:producer 'world-image
                           #:dependencies '()
                           #:views '(sexp summary))))
  (register-world-image-views! session)
  (void))

;; ---------------------------------------------------------------------------
;; core artifact -> legacy adapter (internal only)

(define (new-label->legacy l) (bridge:label->legacy-label l))

(define (new-code-abi->legacy abi)
  (olink:make-code-abi
   (ca:code-abi-frame-size abi)
   (ca:code-abi-header abi)
   (for/list ([p (in-list (ca:code-abi-params abi))])
     (olink:make-code-abi-param
      (ca:code-abi-param-index p)
      (ca:code-abi-param-offset p)
      (ca:code-abi-param-kind p)
      (ca:code-abi-param-width p)
      (ca:code-abi-param-align p)))
   (let ([r (ca:code-abi-ret abi)])
     (olink:make-code-ret (ca:code-ret-kind r) (ca:code-ret-width r)))))

(define (new-export->legacy e)
  (cond
    [(ca:code-export? e)
     (olink:make-code-export
      (new-label->legacy (ca:code-export-symbol e))
      (new-code-abi->legacy (ca:code-export-abi e)))]
    [(ca:data-export? e)
     (olink:make-data-export
      (new-label->legacy (ca:data-export-symbol e))
      (ca:data-export-size e)
      (ca:data-export-align e))]
    [(ca:anchor-export? e)
     (olink:make-anchor-export
      (new-label->legacy (ca:anchor-export-symbol e))
      (ca:anchor-export-section-name e)
      (ca:anchor-export-position e))]
    [else (error 'build-rt-world-image! "unknown export record ~s" e)]))

(define (new-import->legacy i)
  (cond
    [(ca:code-import? i)
     (olink:make-code-import
      (new-label->legacy (ca:code-import-symbol i))
      (new-code-abi->legacy (ca:code-import-abi i)))]
    [(ca:data-import? i)
     (olink:make-data-import
      (new-label->legacy (ca:data-import-symbol i))
      (ca:data-import-size i)
      (ca:data-import-align i))]
    [(ca:anchor-import? i)
     (olink:make-anchor-import
      (new-label->legacy (ca:anchor-import-symbol i))
      (ca:anchor-import-section-name i)
      (ca:anchor-import-position i))]
    [else (error 'build-rt-world-image! "unknown import record ~s" i)]))

(define (new-section->legacy s)
  (define kind (ca:section-kind s))
  (define items
    (if (eq? kind 'code)
        (oasm:asm-items
         (bridge:asm-program->legacy-asm
          (ca:make-asm-program (ca:section-items s))))
        (for/list ([it (in-list (ca:section-items s))])
          (bridge:data-item->legacy-data-item it))))
  (oworld:make-section (ca:section-name s) kind (ca:section-align s) items))

(define (new-world-artifact->legacy a)
  (oworld:make-world-artifact
   (ci:world-id-name (ca:world-artifact-world a))
   (for/list ([s (in-list (ca:world-artifact-sections a))])
     (new-section->legacy s))
   (for/list ([e (in-list (ca:world-artifact-exports a))])
     (new-export->legacy e))
   (for/list ([i (in-list (ca:world-artifact-imports a))])
     (new-import->legacy i))))

(define (new-image-ref->legacy r)
  (oplan:make-image-ref
   (ci:world-id-name (ca:image-ref-world-id r))
   (new-label->legacy (ca:image-ref-symbol r))))

(define (new-image-plan->legacy p)
  (oplan:make-image-plan
   (for/list ([w (in-list (ca:image-plan-worlds p))])
     (ci:world-id-name w))
   (new-image-ref->legacy (ca:image-plan-boot p))
   (new-image-ref->legacy (ca:image-plan-entry p))
   (new-image-ref->legacy (ca:image-plan-init-desc p))
   (new-image-ref->legacy (ca:image-plan-context p))
   (for/list ([entry (in-list (ca:image-plan-section-order p))])
     (list (ci:world-id-name (car entry)) (cadr entry)))))

(define (legacy-image->new li)
  (ca:make-image
   (oimage:image-base li)
   (oimage:image-entry li)
   (for/list ([seg (in-list (oimage:image-segments li))])
     (match-define (list name kind start size bytes) seg)
     (ca:make-image-segment name kind start size bytes))
   (for/list ([row (in-list (oimage:image-symbols li))])
     ;; Keep the legacy row shape (label-chain address) so assoc/cadr both work.
     (list (car row) (cadr row)))
   (oimage:image-bytes li)))

(define (legacy-section->new s)
  (ca:make-section
   (oworld:section-name s)
   (oworld:section-kind s)
   (oworld:section-align s)
   (for/list ([it (in-list (oworld:section-items s))])
     (bridge:legacy-data-item->data-item it))))

;; ---------------------------------------------------------------------------
;; core type size/alignment helpers (for data exports)

(define (core-type-scalar-width t)
  (case (ct:core-type-kind t)
    [(bnum) (quotient (list-ref (ct:core-type-fields t) 0) 8)]
    [(bool) 1]
    [(char) 4]
    [(ptr addr val string bytes lambda-ptr) 8]
    [(void never) 0]
    [else 8]))

(define (core-type-aggregate? t)
  (memq (ct:core-type-kind t) '(struct array vector)))

(define (core-type-align t)
  (case (ct:core-type-kind t)
    [(bnum) (max 1 (min 8 (quotient (list-ref (ct:core-type-fields t) 0) 8)))]
    [(bool) 1]
    [(char) 4]
    [(struct)
     (define fields (ct:core-type-fields t))
     (let ([a (and (>= (length fields) 3) (list-ref fields 2))])
       (if (exact-positive-integer? a) (max 1 a) 8))]
    [(array vector)
     (core-type-align (list-ref (ct:core-type-fields t) 0))]
    [else 8]))

(define (align-up n a)
  (if (or (not a) (zero? a)) n (* a (quotient (+ n (sub1 a)) a))))

(define (core-type-size t)
  (case (ct:core-type-kind t)
    [(struct)
     (define fields (ct:core-type-fields t))
     (let ([s (and (>= (length fields) 2) (list-ref fields 1))])
       (if (exact-positive-integer? s) s 8))]
    [(array vector)
     (define fields (ct:core-type-fields t))
     (define elem (list-ref fields 0))
     (define n (list-ref fields 1))
     (* (align-up (core-type-size elem) (core-type-align elem)) n)]
    [else (core-type-scalar-width t)]))

;; ---------------------------------------------------------------------------
;; world assembly helpers

(define (non-empty-section? s)
  (pair? (ca:section-items s)))

(define (chain-key l)
  (format "~s" (label-chain l)))

(define (find-by-key alist key)
  (define p (findf (lambda (x) (equal? (car x) key)) alist))
  (and p (cdr p)))

(define (rt-code-ret core-fun)
  (define t (cir:core-function-ret-type core-fun))
  (cond
    [(or (core-type-aggregate? t)
         (memq (ct:core-type-kind t) '(void never)))
     (ca:make-code-ret 'void)]
    [else
     (ca:make-code-ret 'raw (max 1 (core-type-scalar-width t)))]))

(define (rt-code-export label core-fun layout)
  (define params
    (for/list ([p (in-list (ca:frame-layout-params layout))])
      (match-define (list index offset kind width align) p)
      (ca:make-code-abi-param index offset kind width align)))
  (ca:make-code-export
   label
   (ca:make-code-abi
    (ca:frame-layout-size layout)
    (ca:frame-layout-header layout)
    params
    (rt-code-ret core-fun))))

(define (add-export-unique seen out-rev label export)
  (define key (chain-key label))
  (if (hash-has-key? seen key)
      out-rev
      (begin
        (hash-set! seen key #t)
        (cons export out-rev))))

(define (add-composition-export exports export symbol-label)
  (define key (chain-key symbol-label))
  (if (for/or ([e (in-list exports)])
        (equal? key
                (chain-key
                 (cond
                   [(ca:code-export? e) (ca:code-export-symbol e)]
                   [(ca:data-export? e) (ca:data-export-symbol e)]
                   [(ca:anchor-export? e) (ca:anchor-export-symbol e)]
                   [else (ci:make-label '())]))))
      exports
      (append exports (list export))))

(define (rt-module-exports store pci)
  (define seen (make-hash))
  (define out-rev '())
  (define modules (cm:program-core-index-module-ids pci))
  (define function-ids (cm:program-core-index-function-ids pci))
  (define global-ids (cm:program-core-index-global-ids pci))
  ;; index available final functions and globals by module + symbol-id
  (define fn-table
    (for/hash ([fid (in-list function-ids)])
      (define f (ci:store-get store fid 'function/final))
      (define fr (ci:store-get store fid 'function/frame))
      (values fid (cons f fr))))
  (define global-table
    (for/hash ([gid (in-list global-ids)])
      (values gid (ci:store-get store gid 'global/core))))
  (for ([mid (in-list modules)])
    (define decls (ci:store-get store mid 'module/declarations))
    (define exports (ci:store-get store mid 'module/exports))
    (when (and decls exports)
      (define fun-sids (cm:declaration-index-funs decls))
      (define global-sids (cm:declaration-index-globals decls))
      (for ([e (in-list exports)]
            #:when (eq? (cm:export-decl-space e) 'value))
        (define sid (cm:export-decl-symbol-id e))
        (cond
          [(member sid fun-sids)
           (define fid (ci:make-function-id mid sid))
           (define entry (hash-ref fn-table fid #f))
           (define f (and entry (car entry)))
           (define layout (and entry (cdr entry)))
           (when (and f layout)
             (define label (cir:core-function-label f))
             (set! out-rev
                   (add-export-unique
                    seen out-rev label
                    (rt-code-export label f layout))))]
          [(member sid global-sids)
           (define gid (ci:make-global-id mid sid))
           (define g (hash-ref global-table gid #f))
           (when g
             (define label (cir:core-global-label g))
             (define t (cir:core-global-type g))
             (set! out-rev
                   (add-export-unique
                    seen out-rev label
                    (ca:make-data-export
                     label
                     (core-type-size t)
                     (core-type-align t)))))]
          [else (void)]))))
  (reverse out-rev))

(define (rt-composition-exports exports final-funs final-frames
                                entry-label world-id)
  (define entry-fun
    (findf (lambda (f)
             (equal? (chain-key (cir:core-function-label f))
                     (chain-key entry-label)))
           final-funs))
  (define entry-frame
    (and entry-fun
         (find-by-key final-frames (chain-key (cir:core-function-label entry-fun)))))
  (unless (and entry-fun entry-frame)
    (error 'build-rt-world-image!
           "entry function has no frame layout for export: ~s"
           (label-chain entry-label)))
  (define boot-label (ci:make-label '(boot)))
  (define init-label (ci:make-label '(init-desc)))
  (define context-label (ci:make-label '(world-context)))
  (define boot-export
    (ca:make-code-export boot-label
                         (ca:make-code-abi 24 24 '()
                                           (ca:make-code-ret 'void))))
  (define entry-export
    (rt-code-export (cir:core-function-label entry-fun) entry-fun entry-frame))
  (define init-export
    (ca:make-data-export init-label oabi:rt-init-desc-size 8))
  (define context-export
    (ca:make-data-export context-label oabi:rt-context-size 16))
  (foldl (lambda (pair acc)
           (add-composition-export acc (cadr pair) (car pair)))
         exports
         (list (list boot-label boot-export)
               (list (cir:core-function-label entry-fun) entry-export)
               (list init-label init-export)
               (list context-label context-export))))

;; ---------------------------------------------------------------------------
;; build entry

(define (store-add-world-diagnostic! store owner code message [data '()])
  (ci:store-add-diagnostic!
   store
   (ci:make-diagnostic 'world 'error owner #f #f code message data #f)))

(define (build-rt-world-image! session program-id
                               #:base [base oimage:default-image-base]
                               #:image-init? [image-init? #t])
  (register-world-image-facets! session)
  (define store (session-store session))
  (define world-id (ci:make-world-id 'rt))
  (define image-id (ci:make-image-id 'rt))
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (store-add-world-diagnostic!
           store world-id 'world-image-error
           (exn-message e)
           (list (list 'exception (exn-message e))
                 (list 'program program-id)))
          (values world-id image-id))])
    (build-rt-world-image!* session store program-id world-id image-id
                            base image-init?)
    (values world-id image-id)))

(define (build-rt-world-image!* session store program-id world-id image-id
                                base image-init?)
  (define pci (ci:store-get store program-id 'program/core-index))
  (unless pci
    (error 'build-rt-world-image!
           "missing program/core-index facet for ~s"
           (if (ci:entity-id? program-id)
               (ci:entity-id->datum program-id)
               program-id)))
  (define program-asm (ci:store-get store program-id 'program/asm))
  (define program-data (ci:store-get store program-id 'program/data))
  (define program-metadata (ci:store-get store program-id 'program/metadata))
  (unless (and (ca:asm-program? program-asm)
               (list? program-data)
               (list? program-metadata))
    (error 'build-rt-world-image!
           "backend program facets are incomplete for program"))
  (define entry-label0 (cm:program-core-index-entry-label pci))
  (unless entry-label0
    (error 'build-rt-world-image! "program has no entry label"))
  (define entry-label (if (ci:label? entry-label0)
                          entry-label0
                          (ci:make-label (label-chain entry-label0))))

  (define function-ids (cm:program-core-index-function-ids pci))
  (define final-funs
    (for/list ([fid (in-list function-ids)]
               #:when (ci:store-has? store fid 'function/final))
      (ci:store-get store fid 'function/final)))
  (define final-frames
    (for/list ([fid (in-list function-ids)]
               #:when (and (ci:store-has? store fid 'function/final)
                           (ci:store-has? store fid 'function/frame)))
      (define f (ci:store-get store fid 'function/final))
      (cons (chain-key (cir:core-function-label f))
            (ci:store-get store fid 'function/frame))))

  ;; image-init function detection / effective entry label
  (define image-init-fun
    (findf (lambda (f)
             (equal? (label-chain (cir:core-function-label f))
                     '(#%image-init)))
           final-funs))
  (define image-entry-label
    (cond
      [(and image-init? image-init-fun)
       (cir:core-function-label image-init-fun)]
      [else entry-label]))

  ;; boot / init-desc / boot data sections
  (define legacy-entry-label (new-label->legacy image-entry-label))
  (define boot-code-legacy
    (append (oboot:rt-boot-items legacy-entry-label 'halt #:boot-label 'boot)
            (oinit:rt-world-init-code-items #:halt-label 'halt)))
  (define boot-code-items
    (ca:asm-program-items
     (bridge:legacy-asm-items->asm-program boot-code-legacy)))
  (define init-desc-items
    (for/list ([it (in-list (oinit:world-init-desc-items
                              #:entry-world 'rt
                              #:entry-label legacy-entry-label
                              #:halt-label 'halt))])
      (bridge:legacy-data-item->data-item it)))

  (define boot-section
    (ca:make-section 'boot 'code 4 boot-code-items))
  (define text-section
    (ca:make-section 'rt-text 'code 4 (ca:asm-program-items program-asm)))
  (define data-section
    (ca:make-section 'rt-data 'data 8 program-data))
  (define rodata-section
    (ca:make-section 'rt-rodata 'data 8 program-metadata))
  (define boundary-section
    (ca:make-section 'boundary-rodata 'data 8 init-desc-items))
  (define boot-data-sections
    (for/list ([s (in-list (oboot:rt-boot-data-sections))])
      (legacy-section->new s)))
  (define sections
    (filter non-empty-section?
            (append (list boot-section text-section data-section rodata-section
                          boundary-section)
                    boot-data-sections)))

  ;; exports
  (define module-exports (rt-module-exports store pci))
  (define exports
    (rt-composition-exports module-exports final-funs final-frames
                            image-entry-label world-id))
  (define imports '())

  (define world-artifact
    (ca:make-world-artifact olink:LINK-ABI-VERSION world-id sections
                            exports imports))
  (define abi-layout (make-rt-abi-layout))

  ;; image plan
  (define boot-label (ci:make-label '(boot)))
  (define init-label (ci:make-label '(init-desc)))
  (define context-label (ci:make-label '(world-context)))
  (define plan
    (ca:make-image-plan
     oplan:IMAGE-PLAN-VERSION
     (list world-id)
     (ca:make-image-ref world-id boot-label)
     (ca:make-image-ref world-id image-entry-label)
     (ca:make-image-ref world-id init-label)
     (ca:make-image-ref world-id context-label)
     (for/list ([s (in-list sections)])
       (list world-id (ca:section-name s)))))

  ;; Compose through the compat linker/compose-image kernel, then convert back.
  (define legacy-artifact (new-world-artifact->legacy world-artifact))
  (define legacy-plan (new-image-plan->legacy plan))
  (define legacy-image
    (oplan:compose-image (list legacy-artifact) legacy-plan #:base base))
  (define image (legacy-image->new legacy-image))

  ;; commit all world/image facets
  (define world-deps
    (list (ci:info-key program-id 'program/core-index)
          (ci:info-key program-id 'program/asm)
          (ci:info-key program-id 'program/data)
          (ci:info-key program-id 'program/metadata)))
  (define final-deps
    (append
     (for/list ([fid (in-list function-ids)])
       (ci:info-key fid 'function/final))
     (for/list ([fid (in-list function-ids)])
       (ci:info-key fid 'function/frame))))
  (define module-deps
    (append*
     (for/list ([mid (in-list (cm:program-core-index-module-ids pci))])
       (list (ci:info-key mid 'module/exports)
             (ci:info-key mid 'module/declarations)))))
  (ci:store-commit!
   store
   (ci:make-translation-result
    (list
     (ci:make-production (ci:info-key world-id 'world/sections)
                         sections
                         #:deps world-deps)
     (ci:make-production (ci:info-key world-id 'world/exports)
                         exports
                         #:deps (append module-deps final-deps
                                        (list (ci:info-key world-id 'world/sections))))
     (ci:make-production (ci:info-key world-id 'world/imports)
                         imports
                         #:deps (list (ci:info-key world-id 'world/sections)))
     (ci:make-production (ci:info-key world-id 'world/abi-layout)
                         abi-layout
                         #:deps world-deps)
     (ci:make-production (ci:info-key world-id 'world/artifact)
                         world-artifact
                         #:deps (list (ci:info-key world-id 'world/sections)
                                      (ci:info-key world-id 'world/exports)
                                      (ci:info-key world-id 'world/imports)
                                      (ci:info-key world-id 'world/abi-layout)))
     (ci:make-production (ci:info-key image-id 'image/plan)
                         plan
                         #:deps (list (ci:info-key world-id 'world/artifact)))
     (ci:make-production (ci:info-key image-id 'image)
                         image
                         #:deps (list (ci:info-key image-id 'image/plan)
                                      (ci:info-key world-id 'world/artifact))))
    '()))
  (void))
