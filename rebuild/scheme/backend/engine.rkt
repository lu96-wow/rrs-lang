#lang racket/base

;; Layer S4 scheme backend engine.
;;
;; Consumes scheme program core facets from the CompileStore, reconstructs the
;; compat scheme core module (preserving scheme ops/meta via the S2 bridge),
;; runs the frozen scheme backend profile/flow, and commits typed backend
;; facets plus scheme GC metadata facets.

(provide register-scheme-backend-facets!
         run-scheme-backend!)

(require racket/list
         racket/match
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cmod: "../../core/module.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in ct: "../../core/types.rkt")
         (prefix-in ca: "../../core/artifact.rkt")
         "../../driver/session.rkt"
         (prefix-in bridge: "bridge-core.rkt")
         "views.rkt"
         (prefix-in sapi: "../state/api.rkt")
         (prefix-in oir: "../../compat/rt/compiler/core/ir.rkt")
         (prefix-in oflow: "../../compat/rt/compiler/flow/api.rkt")
         (prefix-in obf: "../../compat/rt/compiler/core/backend-flow.rkt")
         (prefix-in oframe: "../../compat/rt/compiler/core/frame.rkt")
         (prefix-in oemit: "../../compat/rt/compiler/core/emit.rkt")
         (prefix-in oasm: "../../compat/rt/compiler/core/asm.rkt")
         (prefix-in ocoreprof: "../../compat/rt/compiler/core/profile.rkt")
         (prefix-in prof: "../../compat/scheme/compiler/backend/profile.rkt"))

;; ---------------------------------------------------------------------------
;; facets / views

(define (register-scheme-backend-facets! session)
  (define store (session-store session))
  ;; Ensure S3 state metadata facet schemas/views exist (idempotent).
  (sapi:register-scheme-state-facets! session)
  (for ([spec (in-list
               (list
                (list 'function/final 'function 'single 'core-function)
                (list 'function/frame 'function 'single 'frame-layout)
                (list 'module/asm 'module 'single 'asm-program)
                (list 'module/data 'module 'single '(listof data-item))
                (list 'module/metadata 'module 'single '(listof data-item))
                (list 'program/final-index 'program 'single
                      '(listof function-id))
                (list 'program/asm 'program 'single 'asm-program)
                (list 'program/data 'program 'single '(listof data-item))
                (list 'program/metadata 'program 'single
                      '(listof data-item))))])
    (match-define (list facet owner cardinality value-kind) spec)
    (ci:register-schema!
     store
     (ci:make-facet-schema facet owner cardinality value-kind
                           #:producer 'scheme-backend
                           #:dependencies '()
                           #:views '(sexp summary))))
  (register-scheme-backend-views! session)
  (void))

;; ---------------------------------------------------------------------------
;; helpers

(struct module-state (module-id core-index function-ids global-ids)
  #:transparent)

(define (add-backend-diagnostic! store owner code message [data '()])
  (ci:store-add-diagnostic!
   store
   (ci:make-diagnostic 'backend 'error owner #f #f code message data #f)))

(define (add-missing-facet! store owner facet)
  (add-backend-diagnostic!
   store owner 'missing-facet
   (format "scheme backend requires missing input facet ~a for ~a"
           facet
           (if (ci:entity-id? owner)
               (ci:entity-id->datum owner)
               owner))
   (list (list 'facet facet)
         (list 'owner (if (ci:entity-id? owner)
                          (ci:entity-id->datum owner)
                          owner)))))

(define (module-path-value mid)
  (if (ci:module-id? mid) (ci:entity-id->datum mid) mid))

(define (module-core-index-fids mci)
  (cond
    [(cir:core-module-index? mci) (cir:core-module-index-function-ids mci)]
    [(cmod:module-core-index? mci) (cmod:module-core-index-function-ids mci)]
    [else '()]))

(define (module-core-index-gids mci)
  (cond
    [(cir:core-module-index? mci) (cir:core-module-index-global-ids mci)]
    [(cmod:module-core-index? mci) (cmod:module-core-index-global-ids mci)]
    [else '()]))

(define (append-unique xs ys)
  (append xs
          (for/list ([y (in-list ys)] #:unless (member y xs)) y)))

(define (program-key-of pci program-id)
  (define pid (cmod:program-core-index-program-id pci))
  (cond
    [(ci:program-id? pid) (ci:program-id-key pid)]
    [(ci:program-id? program-id) (ci:program-id-key program-id)]
    [else (if pid pid program-id)]))

;; ---------------------------------------------------------------------------
;; entry

(define (run-scheme-backend! session program-id
                             #:boundary-exports [boundary-exports '()])
  (register-scheme-backend-facets! session)
  (define store (session-store session))
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (add-backend-diagnostic!
           store program-id 'backend-error
           (exn-message e)
           (list (list 'exception (exn-message e))))
          (void))])
    (run-scheme-backend!* session store program-id boundary-exports))
  (void))

(define (run-scheme-backend!* session store program-id boundary-exports)
  (define pci (ci:store-get store program-id 'program/core-index))
  (cond
    [(not pci)
     (add-missing-facet! store program-id 'program/core-index)]
    [else
     (define module-ids (cmod:program-core-index-module-ids pci))
     (define states
       (let loop ([mids module-ids] [acc '()])
         (cond
           [(null? mids) (reverse acc)]
           [else
            (define mid (car mids))
            (define mci (ci:store-get store mid 'module/core))
            (if (not mci)
                (begin (add-missing-facet! store mid 'module/core) #f)
                (loop (cdr mids)
                      (cons (module-state mid mci
                                          (module-core-index-fids mci)
                                          (module-core-index-gids mci))
                            acc)))])))
     (when states
       (define module-fids
         (append* (for/list ([st (in-list states)])
                    (module-state-function-ids st))))
       (define module-gids
         (append* (for/list ([st (in-list states)])
                    (module-state-global-ids st))))
       (define pci-fids (cmod:program-core-index-function-ids pci))
       (define pci-gids (cmod:program-core-index-global-ids pci))
       (define combined-fids
         (remove-duplicates
          (if (null? pci-fids)
              module-fids
              (append-unique pci-fids module-fids))
          equal?))
       (define combined-gids
         (remove-duplicates
          (if (null? pci-gids)
              module-gids
              (append-unique pci-gids module-gids))
          equal?))
       (define fn-by-id (make-hash))
       (define global-by-id (make-hash))
       (define inputs-ok? #t)
       (for ([fid (in-list combined-fids)])
         (define f (ci:store-get store fid 'function/core))
         (cond
           [f (hash-set! fn-by-id fid f)]
           [else
            (add-missing-facet! store fid 'function/core)
            (set! inputs-ok? #f)]))
       (for ([gid (in-list combined-gids)])
         (define g (ci:store-get store gid 'global/core))
         (cond
           [g (hash-set! global-by-id gid g)]
           [else
            (add-missing-facet! store gid 'global/core)
            (set! inputs-ok? #f)]))
       (when inputs-ok?
         (run-backend-with-inputs!
          store program-id pci states combined-fids combined-gids
          fn-by-id global-by-id boundary-exports)))]))

(define (run-backend-with-inputs! store program-id pci states
                                  combined-fids combined-gids
                                  fn-by-id global-by-id boundary-exports)
  (define legacy-global-by-gid (make-hash))
  (define legacy-globals
    (for/list ([gid (in-list combined-gids)])
      (define lg
        (bridge:core-global->legacy-core-global (hash-ref global-by-id gid)))
      (hash-set! legacy-global-by-gid gid lg)
      lg))
  (define legacy-funs
    (for/list ([fid (in-list combined-fids)])
      (bridge:core-function->legacy-core-fun (hash-ref fn-by-id fid))))
  (define legacy-module
    (oir:make-core-module (program-key-of pci program-id)
                          legacy-globals legacy-funs))
  (define-values (result diags)
    (obf:run-backend-module-flow/profile
     prof:scheme-profile legacy-module
     #:options (list (cons 'boundary-exports boundary-exports))))
  (cond
    [(pair? diags)
     (ci:store-commit!
      store
      (ci:make-translation-result
       '()
       (bridge:legacy-diagnostics->core-diagnostics diags program-id)))
     (void)]
    [(not (eq? (oflow:flow-result-status result) 'ok))
     (add-backend-diagnostic!
      store program-id 'backend-error
      "scheme backend module flow did not complete"
      (list (list 'status (oflow:flow-result-status result))))
     (void)]
    [else
     (define final-legacy (oflow:flow-result-ref result 'final-module))
     (define frame-map-legacy (oflow:flow-result-ref result 'frame-map))
     (define asm-legacy (oflow:flow-result-ref result 'asm))
     (cond
       [(not (and (oir:core-module? final-legacy)
                  (oframe:frame-map? frame-map-legacy)
                  (oasm:asm? asm-legacy)))
        (add-backend-diagnostic!
         store program-id 'backend-error
         "scheme backend module flow returned incomplete output")
        (void)]
       [else
        (commit-backend-results!
         store program-id states
         combined-fids fn-by-id legacy-global-by-gid
         final-legacy frame-map-legacy asm-legacy)])]))

(define (commit-backend-results! store program-id states
                                  combined-fids fn-by-id legacy-global-by-gid
                                  final-legacy frame-map-legacy asm-legacy)
  (define chain->fid (make-hash))
  (define fid->orig-fn (make-hash))
  (for ([fid (in-list combined-fids)])
    (define f (hash-ref fn-by-id fid))
    (define chain (bridge:label-chain (cir:core-function-label f)))
    (define prev (hash-ref chain->fid chain #f))
    (when (and prev (not (equal? prev fid)))
      (error 'run-scheme-backend!
             "duplicate function label chain ~s for ~s and ~s"
             chain prev fid))
    (hash-set! chain->fid chain fid)
    (hash-set! fid->orig-fn fid f))

  (define legacy-final-funs (oir:core-module-funs final-legacy))
  (define final-new-by-fid (make-hash))
  (define legacy-final-by-fid (make-hash))
  (define final-fid-order-rev '())
  (define final-map-ok? #t)
  (for ([lf (in-list legacy-final-funs)])
    (define chain (bridge:legacy-label->chain (oir:core-fun-label lf)))
    (define fid (hash-ref chain->fid chain #f))
    (cond
      [(not fid)
       (set! final-map-ok? #f)
       (add-backend-diagnostic!
        store program-id 'backend-error
        (format "scheme backend emitted function with unknown label ~s" chain)
        (list (list 'label chain)))]
      [else
       (define orig (hash-ref fid->orig-fn fid))
       (hash-set! final-new-by-fid fid
                  (bridge:legacy-core-fun->core-function* lf fid orig))
       (hash-set! legacy-final-by-fid fid lf)
       (set! final-fid-order-rev (cons fid final-fid-order-rev))]))
  (when final-map-ok?
    (define final-fid-order (reverse final-fid-order-rev))
    ;; frame map -> per-function frame layouts and scheme metadata
    (define frame-new-by-fid (make-hash))
    (define legacy-layout-by-fid (make-hash))
    (define legacy-entry-by-fid (make-hash))
    (define frame-ok? #t)
    (for ([entry (in-list (oframe:frame-map-entries frame-map-legacy))])
      (define llabel (car entry))
      (define layout (cadr entry))
      (define chain (bridge:legacy-label->chain llabel))
      (define fid (hash-ref chain->fid chain #f))
      (cond
        [(not fid)
         (set! frame-ok? #f)
         (add-backend-diagnostic!
          store program-id 'backend-error
          (format "scheme backend emitted frame layout for unknown label ~s" chain)
          (list (list 'label chain)))]
        [else
         (hash-set! legacy-layout-by-fid fid layout)
         (hash-set! legacy-entry-by-fid fid entry)
         (hash-set! frame-new-by-fid fid
                    (bridge:legacy-frame-layout->frame-layout layout))]))
    (for ([fid (in-list final-fid-order)]
          #:unless (hash-has-key? frame-new-by-fid fid))
      (set! frame-ok? #f)
      (add-backend-diagnostic!
       store fid 'backend-error
       "scheme backend emitted no frame layout for final function"))
    (when frame-ok?
      (define asm-items-list (oasm:asm-items asm-legacy))
      (define helper-items
        ((ocoreprof:abi-profile-helpers
          (ocoreprof:backend-profile-abi prof:scheme-profile))
         prof:scheme-profile))
      (define helper-count (length helper-items))
      (define func-region-end (- (length asm-items-list) helper-count))
      (when (< func-region-end 0)
        (error 'run-scheme-backend!
               "scheme backend asm has fewer items than profile runtime helpers"))
      (define starts
        (if (null? final-fid-order)
            '()
            (reverse
             (let loop ([fids final-fid-order] [cursor 0] [acc '()])
               (cond
                 [(null? fids) acc]
                 [else
                  (define fid (car fids))
                  (define want
                    (bridge:legacy-label->chain
                     (oir:core-fun-label (hash-ref legacy-final-by-fid fid))))
                  (define found
                    (for/first ([it (in-list (drop asm-items-list cursor))]
                                [i (in-naturals cursor)]
                                #:when (and (oasm:asm-label? it)
                                            (equal? (bridge:legacy-label->chain
                                                     (oasm:asm-label-name it))
                                                    want)))
                      i))
                  (unless (and found (< found func-region-end))
                    (error 'run-scheme-backend!
                           "cannot locate emitted asm for function ~s" want))
                  (loop (cdr fids) (add1 found) (cons found acc))])))))
      (define chunk-items-by-fid (make-hash))
      (for ([start (in-list starts)] [i (in-naturals)])
        (define fid (list-ref final-fid-order i))
        (define end
          (if (< (add1 i) (length starts))
              (list-ref starts (add1 i))
              func-region-end))
        (hash-set! chunk-items-by-fid fid
                   (take (drop asm-items-list start) (- end start))))

      ;; per-function scheme metadata (live maps / code desc)
      (define metadata-by-fid (make-hash))
      (for ([fid (in-list final-fid-order)])
        (define entry (hash-ref legacy-entry-by-fid fid))
        (define lf (hash-ref legacy-final-by-fid fid))
        (define layout (cadr entry))
        (define legacy-live-maps
          (if (and (>= (length entry) 3) (caddr entry))
              (caddr entry)
              (sapi:scheme-live-maps-for-function/profile
               prof:scheme-profile lf layout)))
        (define legacy-code-desc
          (if (and (>= (length entry) 4) (cadddr entry))
              (cadddr entry)
              (sapi:scheme-code-desc-for-function/profile
               prof:scheme-profile lf layout legacy-live-maps)))
        (define typed-live-maps
          (sapi:scheme-live-maps->typed legacy-live-maps))
        (define typed-code-desc
          (sapi:scheme-code-desc->typed legacy-code-desc))
        (hash-set! metadata-by-fid fid
                   (cons typed-live-maps typed-code-desc)))

      ;; per-module outputs
      (define module-outputs
        (for/list ([st (in-list states)])
          (define mid (module-state-module-id st))
          (define fids (module-state-function-ids st))
          (define gids (module-state-global-ids st))
          (define sub-legacy-funs
            (for/list ([fid (in-list fids)])
              (hash-ref legacy-final-by-fid fid)))
          (define sub-legacy-globals
            (for/list ([gid (in-list gids)])
              (hash-ref legacy-global-by-gid gid)))
          (define sub-final-module
            (oir:make-core-module (module-path-value mid)
                                  sub-legacy-globals
                                  sub-legacy-funs))
          (define sub-frame-map
            (oframe:make-frame-map
             (for/list ([fid (in-list fids)])
               (hash-ref legacy-entry-by-fid fid))))
          (define module-asm-items
            (append* (for/list ([fid (in-list fids)])
                       (hash-ref chunk-items-by-fid fid))))
          (define module-asm
            (bridge:legacy-asm-items->asm-program module-asm-items))
          (define module-data
            (bridge:legacy-data-items->data-items
             (oemit:emit-module-globals sub-final-module)))
          (define module-metadata
            (bridge:legacy-data-items->data-items
             (oemit:emit-module-metadata/profile
              prof:scheme-profile sub-final-module sub-frame-map)))
          (define root-labels
            (remove-duplicates
             (for/list ([gid (in-list gids)]
                        #:when
                        (let ([g (ci:store-get store gid 'global/core)])
                          (and g (eq? (ct:core-type-kind
                                       (cir:core-global-type g))
                                      'val))))
               (cir:core-global-label
                (ci:store-get store gid 'global/core)))))
          (list mid fids gids sub-frame-map
                module-asm module-data module-metadata
                (sapi:scheme-global-roots root-labels))))

      ;; per-function productions
      (define function-productions
        (append*
         (for/list ([fid (in-list final-fid-order)])
           (define final (hash-ref final-new-by-fid fid))
           (define frame (hash-ref frame-new-by-fid fid))
           (define meta-pair (hash-ref metadata-by-fid fid))
           (define live-maps (car meta-pair))
           (define code-desc (cdr meta-pair))
           (define loc (cir:core-function-srcloc final))
           (define meta-deps
             (list (ci:info-key fid 'function/core)
                   (ci:info-key fid 'function/final)
                   (ci:info-key fid 'function/frame)))
           (list
            (ci:make-production
             (ci:info-key fid 'function/final)
             final
             #:origin loc
             #:deps (list (ci:info-key fid 'function/core)))
            (ci:make-production
             (ci:info-key fid 'function/frame)
             frame
             #:origin loc
             #:deps (list (ci:info-key fid 'function/core)
                          (ci:info-key fid 'function/final)))
            (ci:make-production
             (ci:info-key fid 'scheme/live-map)
             live-maps
             #:origin loc
             #:deps meta-deps)
            (ci:make-production
             (ci:info-key fid 'scheme/code-desc)
             code-desc
             #:origin loc
             #:deps meta-deps)))))

      ;; per-module productions
      (define module-productions
        (append*
         (for/list ([out (in-list module-outputs)])
           (match-define (list mid fids gids _sub-frame-map
                               module-asm module-data module-metadata
                               global-roots)
             out)
           (define core-key (ci:info-key mid 'module/core))
           (define fid-core-keys
             (for/list ([fid (in-list fids)])
               (ci:info-key fid 'function/core)))
           (define fid-final-keys
             (for/list ([fid (in-list fids)])
               (ci:info-key fid 'function/final)))
           (define fid-frame-keys
             (for/list ([fid (in-list fids)])
               (ci:info-key fid 'function/frame)))
           (define gid-core-keys
             (for/list ([gid (in-list gids)])
               (ci:info-key gid 'global/core)))
           (list
            (ci:make-production
             (ci:info-key mid 'module/asm)
             module-asm
             #:deps (append (list core-key)
                            fid-core-keys gid-core-keys
                            fid-final-keys fid-frame-keys))
            (ci:make-production
             (ci:info-key mid 'module/data)
             module-data
             #:deps (append (list core-key)
                            fid-core-keys gid-core-keys))
            (ci:make-production
             (ci:info-key mid 'module/metadata)
             module-metadata
             #:deps (append (list core-key)
                            fid-core-keys fid-final-keys fid-frame-keys))
            (ci:make-production
             (ci:info-key mid 'scheme/global-roots)
             global-roots
             #:deps (append (list core-key) gid-core-keys))))))

      ;; program outputs
      (define module-ids (map module-state-module-id states))
      (define program-data
        (bridge:legacy-data-items->data-items
         (oemit:emit-module-globals final-legacy)))
      (define program-metadata
        (bridge:legacy-data-items->data-items
         (oemit:emit-module-metadata/profile
          prof:scheme-profile final-legacy frame-map-legacy)))
      (define program-productions
        (list
         (ci:make-production
          (ci:info-key program-id 'program/final-index)
          final-fid-order
          #:deps (append
                  (list (ci:info-key program-id 'program/core-index))
                  (for/list ([mid (in-list module-ids)])
                    (ci:info-key mid 'module/core))))
         (ci:make-production
          (ci:info-key program-id 'program/asm)
          (bridge:legacy-asm->asm-program asm-legacy)
          #:deps (append
                  (list (ci:info-key program-id 'program/core-index))
                  (for/list ([mid (in-list module-ids)])
                    (ci:info-key mid 'module/asm))))
         (ci:make-production
          (ci:info-key program-id 'program/data)
          program-data
          #:deps (append
                  (list (ci:info-key program-id 'program/core-index))
                  (for/list ([mid (in-list module-ids)])
                    (ci:info-key mid 'module/data))))
         (ci:make-production
          (ci:info-key program-id 'program/metadata)
          program-metadata
          #:deps (append
                  (list (ci:info-key program-id 'program/core-index))
                  (for/list ([mid (in-list module-ids)])
                    (ci:info-key mid 'module/metadata))))))

      (ci:store-commit!
       store
       (ci:make-translation-result
        (append function-productions module-productions program-productions)
        '()))
      (void))))
