#lang racket/base

;; Shared backend adapter (Layer 3).
;;
;; Strategy for world/link consumption
;; ------------------------------------
;; The compat backend module flow expects one combined core module so that
;; cross-module calls/globals share code-info, frames and unique labels.  We
;; therefore reconstruct a single combined legacy core module in program order
;; and run `run-backend-module-flow/profile` once with `rt-profile`.
;;
;; The output is stored deterministically as:
;;   * per function:     (function, function/final), (function, function/frame)
;;   * per module:       (module, module/asm), (module, module/data),
;;                       (module, module/metadata)
;;   * per program:      (program, program/final-index) -> ordered
;;                       (listof function-id)
;;                       (program, program/asm) -> asm-program including profile
;;                       runtime helpers
;;                       (program, program/data) -> (listof data-item)
;;                       (program, program/metadata) -> (listof data-item)
;;
;; Module/asm contains exactly the asm items emitted for that module's own
;; functions (in module/core function order); profile runtime helpers belong to
;; program/asm only, so assembling all module asm would duplicate them.
;; Module/data contains that module's global data items; module/metadata
;; contains that module's profile metadata data items (rt call descriptors).
;; Program/data and program/metadata are the combined module outputs.
;;
;; All backend outputs record deps on their input core facets (and, where the
;; compat flow consumes them, on final/frame facets).

(provide register-backend-facets!
         run-backend-for-program!)

(require racket/list
         racket/match
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in cmod: "../core/module.rkt")
         (prefix-in cir: "../core/ir.rkt")
         (prefix-in ct: "../core/types.rkt")
         (prefix-in ca: "../core/artifact.rkt")
         "../driver/session.rkt"
         (prefix-in bridge: "bridge-core.rkt")
         "views.rkt"
         (prefix-in oir: "../compat/compiler/core/ir.rkt")
         (prefix-in oflow: "../compat/compiler/flow/api.rkt")
         (prefix-in obf: "../compat/compiler/core/backend-flow.rkt")
         (prefix-in oframe: "../compat/compiler/core/frame.rkt")
         (prefix-in oemit: "../compat/compiler/core/emit.rkt")
         (prefix-in oasm: "../compat/compiler/core/asm.rkt")
         (prefix-in ocoreprof: "../compat/compiler/core/profile.rkt")
         (prefix-in prof: "../compat/compiler/backend/profile.rkt")
         (prefix-in odiag: "../compat/compiler/common/diagnostic.rkt"))

;; ---------------------------------------------------------------------------
;; facet schemas / views

(define (register-backend-facets! session)
  (define store (session-store session))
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
                           #:producer 'backend
                           #:dependencies '()
                           #:views '(sexp summary))))
  (register-backend-views! session)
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
   (format "backend requires missing input facet ~a for ~a"
           facet
           (if (ci:entity-id? owner)
               (ci:entity-id->datum owner)
               owner))
   (list (list 'facet facet)
         (list 'owner (if (ci:entity-id? owner)
                          (ci:entity-id->datum owner)
                          owner)))))

(define (read-required store owner facet)
  (or (ci:store-get store owner facet)
      (begin (add-missing-facet! store owner facet) #f)))

(define (module-path-value mid)
  (if (ci:module-id? mid) (ci:entity-id->datum mid) mid))

(define (module-core-index-fids mci)
  (cond
    [(cir:core-module-index? mci) (cir:core-module-index-function-ids mci)]
    [(cmod:module-core-index? mci) (module-core-index-fids mci)]
    [else
     (error 'run-backend-for-program!
            "not a module/core index value: ~s" mci)]))

(define (module-core-index-gids mci)
  (cond
    [(cir:core-module-index? mci) (cir:core-module-index-global-ids mci)]
    [(cmod:module-core-index? mci) (module-core-index-gids mci)]
    [else
     (error 'run-backend-for-program!
            "not a module/core index value: ~s" mci)]))

(define (append-unique xs ys)
  (append xs
          (for/list ([y (in-list ys)]
                     #:unless (member y xs))
            y)))

;; ---------------------------------------------------------------------------
;; entry

(define (run-backend-for-program! session program-id)
  (register-backend-facets! session)
  (define store (session-store session))
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (add-backend-diagnostic!
           store program-id 'backend-error
           (exn-message e)
           (list (list 'exception (exn-message e))))
          (void))])
    (run-backend-for-program!* session store program-id))
  (void))

(define (run-backend-for-program!* session store program-id)
  (define pci (read-required store program-id 'program/core-index))
  (when pci
    (define module-ids (cmod:program-core-index-module-ids pci))
    (define states
      (let loop ([mids module-ids] [acc '()])
        (cond
          [(null? mids) (reverse acc)]
          [else
           (define mid (car mids))
           (define mci (read-required store mid 'module/core))
           (if (not mci)
               #f
               (loop (cdr mids)
                     (cons (module-state
                            mid
                            mci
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
         store program-id pci states
         combined-fids combined-gids fn-by-id global-by-id)))))

(define (run-backend-with-inputs! store program-id pci states
                                  combined-fids combined-gids
                                  fn-by-id global-by-id)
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
  (define program-key
    (cond
      [(ci:program-id? program-id) (ci:program-id-key program-id)]
      [(pair? pci) (cmod:program-core-index-program-id pci)]
      [else program-id]))
  (define legacy-module
    (oir:make-core-module program-key legacy-globals legacy-funs))

  (define-values (result diags)
    (obf:run-backend-module-flow/profile prof:rt-profile legacy-module))
  (cond
    [(pair? diags)
     (ci:store-commit!
      store
      (ci:make-translation-result
       '()
       (bridge:legacy-diagnostics->diagnostics diags program-id)))
     (void)]
    [(not (eq? (oflow:flow-result-status result) 'ok))
     (add-backend-diagnostic!
      store program-id 'backend-error
      "backend module flow did not complete"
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
         "backend module flow returned incomplete output")
        (void)]
       [else
        (commit-backend-results!
         store program-id states
         combined-fids fn-by-id legacy-global-by-gid
         final-legacy frame-map-legacy asm-legacy)])]))

(define (commit-backend-results! store program-id states
                                  combined-fids fn-by-id legacy-global-by-gid
                                  final-legacy frame-map-legacy asm-legacy)
  ;; function label chain -> function-id, and id -> original new core-function
  (define chain->fid (make-hash))
  (define fid->orig-fn (make-hash))
  (for ([fid (in-list combined-fids)])
    (define f (hash-ref fn-by-id fid))
    (define chain (bridge:label-chain (cir:core-function-label f)))
    (define prev (hash-ref chain->fid chain #f))
    (when (and prev (not (equal? prev fid)))
      (error 'run-backend-for-program!
             "duplicate function label chain ~s for ~s and ~s"
             chain prev fid))
    (hash-set! chain->fid chain fid)
    (hash-set! fid->orig-fn fid f))

  ;; legacy final functions -> new final functions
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
        (format "backend emitted function with unknown label ~s" chain)
        (list (list 'label chain)))]
      [else
       (define orig (hash-ref fid->orig-fn fid))
       (hash-set! final-new-by-fid fid
                  (bridge:legacy-core-fun->core-function lf fid orig))
       (hash-set! legacy-final-by-fid fid lf)
       (set! final-fid-order-rev (cons fid final-fid-order-rev))]))
  (unless final-map-ok?
    (void))
  (when final-map-ok?
    (define final-fid-order (reverse final-fid-order-rev))
    ;; frame map -> per-function new frame layouts
    (define frame-new-by-fid (make-hash))
    (define legacy-layout-by-fid (make-hash))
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
          (format "backend emitted frame layout for unknown label ~s" chain)
          (list (list 'label chain)))]
        [else
         (hash-set! legacy-layout-by-fid fid layout)
         (hash-set! frame-new-by-fid fid
                    (bridge:legacy-frame-layout->frame-layout layout))]))
    (for ([fid (in-list final-fid-order)]
          #:unless (hash-has-key? frame-new-by-fid fid))
      (set! frame-ok? #f)
      (add-backend-diagnostic!
       store fid 'backend-error
       "backend emitted no frame layout for final function"))
    (when frame-ok?
      (define asm-items-list (oasm:asm-items asm-legacy))
      (define helper-items
        ((ocoreprof:abi-profile-helpers
          (ocoreprof:backend-profile-abi prof:rt-profile))
         prof:rt-profile))
      (define helper-count (length helper-items))
      (define func-region-end (- (length asm-items-list) helper-count))
      (when (< func-region-end 0)
        (error 'run-backend-for-program!
               "backend asm has fewer items than profile runtime helpers"))
      (define starts
        (if (null? final-fid-order)
            '()
            (reverse
             (let loop ([fids final-fid-order]
                        [cursor 0]
                        [acc '()])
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
                    (error 'run-backend-for-program!
                           "cannot locate emitted asm for function ~s"
                           want))
                  (loop (cdr fids) (add1 found) (cons found acc))])))))
      ;; slice combined asm into per-function chunks
      (define chunk-items-by-fid (make-hash))
      (for ([start (in-list starts)] [i (in-naturals)])
        (define fid (list-ref final-fid-order i))
        (define end
          (if (< (add1 i) (length starts))
              (list-ref starts (add1 i))
              func-region-end))
        (hash-set! chunk-items-by-fid fid
                   (take (drop asm-items-list start) (- end start))))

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
               (list (oir:core-fun-label (hash-ref legacy-final-by-fid fid))
                     (hash-ref legacy-layout-by-fid fid)))))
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
              prof:rt-profile sub-final-module sub-frame-map)))
          (list mid fids gids module-asm module-data module-metadata)))

      ;; per-function productions
      (define function-productions
        (append*
         (for/list ([fid (in-list final-fid-order)])
           (define final (hash-ref final-new-by-fid fid))
           (define frame (hash-ref frame-new-by-fid fid))
           (define loc (cir:core-function-srcloc final))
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
                          (ci:info-key fid 'function/final)))))))

      ;; per-module productions
      (define module-productions
        (append*
         (for/list ([out (in-list module-outputs)])
           (match-define (list mid fids gids module-asm module-data module-metadata)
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
                            fid-core-keys fid-final-keys fid-frame-keys))))))

      ;; program outputs
      (define module-ids (map module-state-module-id states))
      (define program-data
        (bridge:legacy-data-items->data-items
         (oemit:emit-module-globals final-legacy)))
      (define program-metadata
        (bridge:legacy-data-items->data-items
         (oemit:emit-module-metadata/profile
          prof:rt-profile final-legacy frame-map-legacy)))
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
