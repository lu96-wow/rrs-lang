#lang racket/base

;; Layer S4 scheme world / image builder.
;;
;; Builds two world artifacts through the frozen compat kernels, stores all
;; outward facets as new core/artifact records, and composes the L3 image:
;;   * rt world  : runtime .rt modules (plus user rt modules when present)
;;   * scheme world : scheme backend output + S3 boot/init-desc sections
;;   * image plan : worlds (scheme rt), scheme boot/entry/init-desc/context

(provide register-scheme-world-image-facets!
         (struct-out rt-world-info)
         session-rt-world-info
         build-scheme-rt-world!
         build-rt-world!
         commit-scheme-boundary-manifests!
         build-scheme-world-image!)

(require racket/file
         racket/list
         racket/match
         racket/path
         racket/runtime-path
         racket/string
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in ca: "../core/artifact.rkt")
         (prefix-in cm: "../core/module.rkt")
         (prefix-in cir: "../core/ir.rkt")
         "../driver/session.rkt"
         "../link/world-image.rkt"
         (prefix-in sapi: "../scheme/state/api.rkt")
         (prefix-in bridge: "../scheme/backend/bridge-core.rkt")
         (prefix-in rt-reader: "../compat/rt/frontend/reader.rkt")
         (prefix-in rtfe: "../compat/rt/frontend/api.rkt")
         (prefix-in rcore: "../compat/rt/compiler/core/api.rkt")
         (prefix-in rflow: "../compat/rt/compiler/flow/api.rkt")
         (prefix-in rmacro: "../compat/rt/compiler/macro/api.rkt")
         (prefix-in rcommon: "../compat/rt/compiler/common/api.rkt")
         (prefix-in rerr: "../compat/rt/compiler/common/error.rkt")
         (prefix-in rtprof: "../compat/rt/compiler/backend/profile.rkt"))

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up) #f))

;; ---------------------------------------------------------------------------
;; facet registration

(define (register-scheme-world-image-facets! session)
  (register-world-image-facets! session)
  (void))

;; ---------------------------------------------------------------------------
;; session rt world info / process cache

(struct rt-world-info
  (world-id
   legacy-exports
   new-exports
   legacy-frame-map
   legacy-final
   legacy-asm
   legacy-world
   new-sections
   new-artifact)
  #:transparent)

(define (session-rt-world-info session)
  (session-legacy-ref session 'scheme-rt-world-info #f))

;; Runtime-only compilation (no user rt modules) is deterministic and
;; independent of the user scheme program; memoize per driver process.
(define runtime-world-cache (make-hash))

;; ---------------------------------------------------------------------------
;; small helpers

(define (session-has-errors? session)
  (for/or ([d (in-list (session-diagnostics session))])
    (ci:diagnostic-error? d)))

(define (store-diagnostic! store owner code message [data '()])
  (ci:store-add-diagnostic!
   store
   (ci:make-diagnostic 'world 'error owner #f #f code message data #f)))

(define (exn->core-diagnostics e owner)
  (cond
    [(rerr:diagnostic-exn? e)
     (bridge:legacy-diagnostics->core-diagnostics
      (rerr:diagnostic-exn-diagnostics e) owner)]
    [else
     (bridge:legacy-diagnostics->core-diagnostics
      (rerr:exn->diagnostics e) owner)]))

(define (commit-diagnostics! store ds)
  (ci:store-commit! store (ci:make-translation-result '() ds))
  (void))

(define (non-empty-section? s)
  (pair? (ca:section-items s)))

(define (label-key x)
  (cond
    [(ci:label? x) (format "~s" (ci:label->chain x))]
    [(list? x) (format "~s" (append* (map (lambda (y)
                                             (if (ci:label? y)
                                                 (ci:label->chain y)
                                                 (list y)))
                                           x)))]
    [else (format "~s" x)]))

;; ---------------------------------------------------------------------------
;; rt runtime world

(define (default-runtime-source-paths)
  (sapi:scheme-runtime-source-paths rebuild-root))

(define (runtime-source-texts paths)
  (for/list ([p (in-list paths)])
    (define path (if (path? p) p (string->path p)))
    (unless (file-exists? path)
      (error 'build-scheme-rt-world! "runtime source missing: ~a" path))
    (file->string path)))

(define (merge-module-stxs module-lists)
  (define seen (make-hash))
  (define out-rev '())
  (for ([mods (in-list module-lists)])
    (for ([m (in-list mods)])
      (define d (rcommon:stx->datum m))
      (define key
        (if (and (pair? d) (eq? (car d) 'module)) (cadr d) d))
      (unless (hash-has-key? seen key)
        (hash-set! seen key #t)
        (set! out-rev (cons m out-rev)))))
  (reverse out-rev))

(define (user-legacy-modules session module-ids)
  (define ids
    (if module-ids
        module-ids
        (map car (ci:store-list (session-store session) 'module/header))))
  (define primary
    (for/list ([mid (in-list ids)]
               #:when (ci:module-id? mid))
      (session-legacy-ref session (list 'legacy-reader-module mid) #f)))
  (define seen (make-hash))
  (define out '())
  (for ([m (in-list primary)] #:when m)
    (define d (rcommon:stx->datum m))
    (define key (if (and (pair? d) (eq? (car d) 'module)) (cadr d) d))
    (unless (hash-has-key? seen key)
      (hash-set! seen key #t)
      (set! out (cons m out))))
  ;; Include any dependency modules loaded into the session by S1 expansion.
  (for ([pair (in-list (ci:store-list (session-store session) 'module/header))])
    (define mid (car pair))
    (define m (session-legacy-ref session (list 'legacy-reader-module mid) #f))
    (when m
      (define d (rcommon:stx->datum m))
      (define key (if (and (pair? d) (eq? (car d) 'module)) (cadr d) d))
      (unless (hash-has-key? seen key)
        (hash-set! seen key #t)
        (set! out (cons m out)))))
  (reverse out))

(define (module-stx-lang m)
  (define d (rcommon:stx->datum m))
  (and (pair? d) (eq? (car d) 'module) (caddr d)))

(define (modules-have-rt? modules)
  (for/or ([m (in-list modules)])
    (eq? (module-stx-lang m) 'rt)))

(define (rt-code-ret fun)
  (define t (rcore:core-fun-ret fun))
  (cond
    [(or (rcore:type-void? t) (rcore:type-never? t)
         (rcore:type-aggregate? t))
     (rcore:make-code-ret 'void)]
    [else (rcore:make-code-ret 'raw (rcore:type-width t))]))

(define (rt-code-export label fun layout)
  (define params
    (for/list ([p (in-list (rcore:frame-layout-params layout))])
      (match-define (list index offset kind width align) p)
      (rcore:make-code-abi-param index offset kind width align)))
  (rcore:make-code-export
   label
   (rcore:make-code-abi (rcore:frame-layout-size layout)
                        (rcore:frame-layout-header layout)
                        params
                        (rt-code-ret fun))))

(define (find-by-key alist key)
  (define p (findf (lambda (x) (equal? (car x) key)) alist))
  (and p (cdr p)))

(define (rt-world-exports rt-analysis rt-final rt-fm)
  (define funs
    (for/list ([f (in-list (rcore:core-module-funs rt-final))])
      (cons (rcore:core-fun-label f) f)))
  (define globals
    (for/list ([g (in-list (rcore:core-module-globals rt-final))])
      (cons (rcore:core-global-label g) g)))
  (define seen (make-hash))
  (define out-rev '())
  (define (add! label export)
    (define key (format "~s" (rcore:link-label->chain label)))
    (unless (hash-has-key? seen key)
      (hash-set! seen key #t)
      (set! out-rev (cons export out-rev))))
  (for ([mod (in-list (rtfe:rt-program-analysis-modules rt-analysis))])
    (define analysis (cadr mod))
    (define decls (rcommon:tagged-field analysis 'declarations))
    (for ([e (in-list (rtfe:rt-declarations-exports decls))]
          #:when (eq? (rtfe:export-decl-space e) 'value))
      (define key (rtfe:export-decl-key e))
      (define fd (rtfe:decl-fun decls key))
      (define gd (rtfe:decl-global decls key))
      (cond
        [fd
         (define label (rtfe:fun-decl-label fd))
         (define fun (find-by-key funs label))
         (define layout (rcore:frame-map-layout rt-fm label))
         (when (and fun layout)
           (add! label (rt-code-export label fun layout)))]
        [gd
         (define label (rtfe:global-decl-label gd))
         (define global (find-by-key globals label))
         (when global
           (define t (rcore:core-global-type global))
           (define size (if (rcore:type-aggregate? t)
                            (rcore:type-size t)
                            (rcore:type-width t)))
           (add! label (rcore:make-data-export label size (rcore:type-align t))))])))
  ;; rt-runtime-helpers label referenced by scheme init-desc / GC underflow.
  (add! 'underflow_entry
        (rcore:make-code-export
         'underflow_entry
         (rcore:make-code-abi 64 24 '() (rcore:make-code-ret 'void))))
  (reverse out-rev))

(define (finish-rt-world rt-analysis)
  (define rt-core (rtfe:rt-program-analysis-core-module rt-analysis))
  (define-values (backend backend-diags)
    (rcore:run-backend-module-flow/profile rtprof:rt-profile rt-core))
  (cond
    [(pair? backend-diags)
     (values #f backend-diags)]
    [(not (eq? (rflow:flow-result-status backend) 'ok))
     (values #f (list (ci:make-diagnostic
                       'driver 'error 'rt-world #f #f 'backend
                       "rt runtime backend flow did not complete" '() #f)))]
    [else
     (define rt-final (rflow:flow-result-ref backend 'final-module))
     (define rt-fm (rflow:flow-result-ref backend 'frame-map))
     (define rt-asm (rflow:flow-result-ref backend 'asm))
     (define rt-exports (rt-world-exports rt-analysis rt-final rt-fm))
     (define legacy-sections
       (filter
        non-empty-legacy-section?
        (list (rcore:make-section 'rt-text 'code 4 (rcore:asm-items rt-asm))
              (rcore:make-section 'rt-data 'data 8
                                  (rcore:emit-module-globals rt-final))
              (rcore:make-section 'rt-rodata 'data 8
                                  (rcore:emit-module-metadata/profile
                                   rtprof:rt-profile rt-final rt-fm)))))
     (define legacy-world
       (rcore:make-world-artifact 'rt legacy-sections rt-exports '()))
     (define world-id (ci:make-world-id 'rt))
     (define new-sections
       (for/list ([s (in-list legacy-sections)])
         (bridge:legacy-section->section s)))
     (define new-exports
       (for/list ([e (in-list rt-exports)])
         (bridge:legacy-export->new-export e)))
     (define new-artifact
       (ca:make-world-artifact
        (ca:world-artifact-link-abi
         (bridge:legacy-world-artifact->new-world-artifact legacy-world))
        world-id new-sections new-exports '()))
     (values
      (rt-world-info world-id rt-exports new-exports rt-fm
                     rt-final rt-asm legacy-world
                     new-sections new-artifact)
      '())]))

(define (non-empty-legacy-section? s)
  (pair? (rcore:section-items s)))

(define (compile-rt-world-from-text source-text)
  (define modules (rt-reader:read-program-string source-text 'scheme-rt-runtime))
  (define scope-world (rcommon:make-scope-world))
  (define program (rmacro:expand-program modules #:scope-world scope-world))
  (define-values (rt-analysis rt-diags)
    (rtfe:analyze-rt-runtime-program-analysis
     program #:image-init? #f #:scope-world scope-world))
  (if (pair? rt-diags)
      (values #f rt-diags)
      (finish-rt-world rt-analysis)))

(define (compile-rt-world-with-user user-modules runtime-source-text)
  (define scope-world (rcommon:make-scope-world))
  (define runtime-modules
    (rt-reader:read-program-string runtime-source-text 'scheme-rt-runtime))
  (define combined (merge-module-stxs (list user-modules runtime-modules)))
  (define program (rmacro:expand-program combined #:scope-world scope-world))
  (define-values (rt-analysis rt-diags)
    (rtfe:analyze-rt-runtime-program-analysis
     program #:image-init? #f #:scope-world scope-world))
  (if (pair? rt-diags)
      (values #f rt-diags)
      (finish-rt-world rt-analysis)))

(define (commit-rt-world! session info)
  (define store (session-store session))
  (define wid (rt-world-info-world-id info))
  (define sections (rt-world-info-new-sections info))
  (define exports (rt-world-info-new-exports info))
  (define imports '())
  (define artifact (rt-world-info-new-artifact info))
  (ci:store-commit!
   store
   (ci:make-translation-result
    (list
     (ci:make-production (ci:info-key wid 'world/sections)
                         sections #:deps '())
     (ci:make-production (ci:info-key wid 'world/exports)
                         exports
                         #:deps (list (ci:info-key wid 'world/sections)))
     (ci:make-production (ci:info-key wid 'world/imports)
                         imports
                         #:deps (list (ci:info-key wid 'world/sections)))
     (ci:make-production (ci:info-key wid 'world/artifact)
                         artifact
                         #:deps (list (ci:info-key wid 'world/sections)
                                      (ci:info-key wid 'world/exports)
                                      (ci:info-key wid 'world/imports))))
    '()))
  (void))

(define (build-scheme-rt-world! session
                                 #:module-ids [module-ids #f]
                                 #:runtime-source-paths [runtime-source-paths #f])
  (register-scheme-world-image-facets! session)
  (define store (session-store session))
  (define wid (ci:make-world-id 'rt))
  (define existing (session-legacy-ref session 'scheme-rt-world-info #f))
  (cond
    [existing
     (commit-rt-world! session existing)
     (values wid existing)]
    [else
     (define paths (or runtime-source-paths (default-runtime-source-paths)))
     (define-values (info diags)
       (with-handlers
           ([exn:fail?
             (lambda (e)
               (values #f
                       (exn->core-diagnostics e
                                              (list 'rt-world 'compile))))])
         (define texts (runtime-source-texts paths))
         (define source-text (string-join texts "\n"))
         (define user-modules (user-legacy-modules session module-ids))
         (cond
           [(modules-have-rt? user-modules)
            (compile-rt-world-with-user user-modules source-text)]
           [else
            (define cached (hash-ref runtime-world-cache source-text #f))
            (if cached
                (values cached '())
                (let-values ([(info* diags*) (compile-rt-world-from-text source-text)])
                  (if (and info* (null? diags*))
                      (begin
                        (hash-set! runtime-world-cache source-text info*)
                        (values info* '()))
                      (values info* diags*))))])))
     (when (pair? diags)
       (commit-diagnostics! store diags))
     (cond
       [info
        (session-legacy-set! session 'scheme-rt-world-info info)
        (commit-rt-world! session info)
        (values wid info)]
       [else
        (values wid #f)])]))

(define build-rt-world! build-scheme-rt-world!)

;; ---------------------------------------------------------------------------
;; L2 boundary manifest facet commit + validation

(define (typed-entry->boundary-entry e)
  (cond
    [(sapi:scheme-boundary-entry? e) e]
    [(sapi:scheme-runtime-helper-entry? e)
     (sapi:scheme-runtime-helper-entry->boundary-entry e)]
    [else e]))

(define (scheme-entry-key e)
  (define sym
    (cond
      [(sapi:scheme-boundary-entry? e) (sapi:scheme-boundary-entry-symbol e)]
      [(sapi:scheme-runtime-helper-entry? e)
       (sapi:scheme-runtime-helper-entry-symbol e)]
      [else #f]))
  (label-key sym))

(define (commit-scheme-boundary-manifests! session program-id rt-exports
                                            #:rt-manifests [rt-manifests (hash)])
  (register-scheme-world-image-facets! session)
  (sapi:register-scheme-state-facets! session)
  (define store (session-store session))
  (define parse-diags '())
  (define user-entries-rev '())
  (cond
    [(hash? rt-manifests)
     (define keys
       (sort (hash-keys rt-manifests) string<?
             #:key (lambda (k) (format "~s" k))))
     (for ([k (in-list keys)])
       (define provider (hash-ref rt-manifests k))
       (with-handlers
           ([exn:fail?
             (lambda (e)
               (set! parse-diags
                     (cons
                      (ci:make-diagnostic
                       'scheme-boundary 'error program-id #f #f
                       'malformed-manifest
                       (format "invalid rt boundary manifest for ~s: ~a"
                               k (exn-message e))
                       (list (list 'provider k)) #f)
                      parse-diags)))])
         (define m (sapi:scheme-boundary-manifest->typed provider))
         (for ([e (in-list (sapi:scheme-boundary-manifest-entries m))])
           (set! user-entries-rev
                 (cons (typed-entry->boundary-entry e) user-entries-rev)))))
     (set! user-entries-rev (reverse user-entries-rev))]
    [(not (hash? rt-manifests))
     (set! parse-diags
           (list (ci:make-diagnostic
                  'scheme-boundary 'error program-id #f #f
                  'malformed-manifest
                  "rt-manifests must be a hash table"
                  (list (list 'rt-manifests rt-manifests)) #f)))])
  (define helper-entries (sapi:scheme-combined-helper-manifest))
  (define helper-boundary-entries
    (map typed-entry->boundary-entry helper-entries))
  (define seen (make-hash))
  (define combined-rev '())
  (define (add-unique! e)
    (define k (scheme-entry-key e))
    (if (or (not k) (hash-has-key? seen k))
        (void)
        (begin
          (hash-set! seen k #t)
          (set! combined-rev (cons e combined-rev)))))
  (for ([e (in-list (append user-entries-rev helper-boundary-entries))])
    (add-unique! e))
  (define entries (reverse combined-rev))
  (define version
    (sapi:scheme-boundary-manifest-link-abi
     (sapi:scheme-boundary-manifest->typed '())))
  (define manifest
    (sapi:scheme-boundary-manifest version entries))
  (define validation-diags
    (sapi:validate-scheme-boundary-manifest-typed manifest rt-exports))
  (define all-diags (append parse-diags validation-diags))
  (define core-dep
    (if program-id (list (ci:info-key program-id 'program/core-index)) '()))
  (ci:store-commit!
   store
   (ci:make-translation-result
    (list
     (ci:make-production
      (ci:info-key program-id 'scheme/boundary-manifest)
      manifest
      #:deps core-dep)
     (ci:make-production
      (ci:info-key program-id 'scheme/runtime-helpers)
      helper-entries
      #:deps core-dep))
    all-diags))
  (void))

;; ---------------------------------------------------------------------------
;; scheme world + L3 image

(define (find-final-and-frame store pci label)
  (define want (label-key label))
  (define fids (cm:program-core-index-function-ids pci))
  (for/first ([fid (in-list fids)]
              #:when
              (let* ([f (ci:store-get store fid 'function/final)]
                     [fr (ci:store-get store fid 'function/frame)])
                (and f fr
                     (equal? (label-key (cir:core-function-label f)) want))))
    (let ([f (ci:store-get store fid 'function/final)]
          [fr (ci:store-get store fid 'function/frame)])
      (cons f fr))))

(define (scheme-start-export f layout start-label)
  (define params
    (for/list ([p (in-list (ca:frame-layout-params layout))])
      (match-define (list index offset kind width align) p)
      (unless (memq kind '(raw value ptr))
        (raise-arguments-error 'build-scheme-world-image!
                               "bad scheme entry param kind"
                               "param" p))
      (ca:make-code-abi-param index offset 'raw width align)))
  (ca:make-code-export
   start-label
   (ca:make-code-abi (ca:frame-layout-size layout)
                     (ca:frame-layout-header layout)
                     params
                     (ca:make-code-ret 'raw 8))))

(define (scheme-boot-export)
  (ca:make-code-export
   (ci:make-label '(scheme-boot))
   (ca:make-code-abi 24 24 '() (ca:make-code-ret 'void))))

(define (new-export->new-import e)
  (cond
    [(ca:code-export? e)
     (ca:make-code-import (ca:code-export-symbol e)
                          (ca:code-export-abi e))]
    [(ca:data-export? e)
     (ca:make-data-import (ca:data-export-symbol e)
                          (ca:data-export-size e)
                          (ca:data-export-align e))]
    [(ca:anchor-export? e)
     (ca:make-anchor-import (ca:anchor-export-symbol e)
                            (ca:anchor-export-section-name e)
                            (ca:anchor-export-position e))]
    [else
     (raise-arguments-error 'build-scheme-world-image!
                            "bad rt export record"
                            "export" e)]))

(define (ordered-section-order scheme-wid rt-wid scheme-sections rt-sections)
  (define preferred
    (list (list scheme-wid 'boot)
          (list scheme-wid 'scheme-text)
          (list rt-wid 'rt-text)
          (list rt-wid 'rt-data)
          (list rt-wid 'rt-rodata)
          (list scheme-wid 'scheme-data)
          (list scheme-wid 'scheme-rodata)
          (list scheme-wid 'boundary-rodata)
          (list scheme-wid 'world-context)
          (list scheme-wid 'rt-stack)
          (list scheme-wid 'rt-arena)
          (list scheme-wid 'scheme-stack-arena)
          (list scheme-wid 'scheme-snapshot-arena)
          (list scheme-wid 'scheme-heap-a)
          (list scheme-wid 'scheme-heap-b)
          (list scheme-wid 'scheme-runtime-state)))
  (define available
    (append
     (for/list ([s (in-list scheme-sections)])
       (list scheme-wid (ca:section-name s)))
     (for/list ([s (in-list rt-sections)])
       (list rt-wid (ca:section-name s)))))
  (define ordered (filter (lambda (k) (member k available)) preferred))
  (define leftover
    (filter (lambda (k) (not (member k ordered))) available))
  (cond
    [(null? leftover) ordered]
    [else
     ;; Keep code sections before data sections deterministically.
     (define kind-by-key
       (append
        (for/list ([s (in-list scheme-sections)])
          (cons (list scheme-wid (ca:section-name s)) (ca:section-kind s)))
        (for/list ([s (in-list rt-sections)])
          (cons (list rt-wid (ca:section-name s)) (ca:section-kind s)))))
     (define leftover-code
       (filter (lambda (k) (eq? (cdr (assoc k kind-by-key)) 'code)) leftover))
     (define leftover-data
       (filter (lambda (k) (not (eq? (cdr (assoc k kind-by-key)) 'code))) leftover))
     (define first-data-pos
       (for/first ([k (in-list ordered)] [i (in-naturals)]
                   #:when (not (eq? (cdr (assoc k kind-by-key)) 'code)))
         i))
     (if first-data-pos
         (append (take ordered first-data-pos)
                 leftover-code
                 (drop ordered first-data-pos)
                 leftover-data)
         (append ordered leftover-code leftover-data))]))

(define (build-scheme-world-image! session program-id
                                    #:base [base rcore:default-image-base]
                                    #:runtime-source-paths [runtime-source-paths #f]
                                    #:rt-manifests [rt-manifests (hash)]
                                    #:expected [expected #f])
  (register-scheme-world-image-facets! session)
  (sapi:register-scheme-state-facets! session)
  (define store (session-store session))
  (define scheme-wid (ci:make-world-id 'scheme))
  (define image-id (ci:make-image-id 'scheme))
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (store-diagnostic!
           store scheme-wid 'world-image-error
           (exn-message e)
           (list (list 'exception (exn-message e))
                 (list 'program program-id)))
          (values scheme-wid image-id))])
    (build-scheme-world-image!* session store program-id scheme-wid image-id
                                base runtime-source-paths rt-manifests expected)
    (values scheme-wid image-id)))

(define (build-scheme-world-image!* session store program-id scheme-wid image-id
                                    base runtime-source-paths rt-manifests expected)
  (define rt-info
    (or (session-legacy-ref session 'scheme-rt-world-info #f)
        (let-values ([(rt-wid info)
                      (build-scheme-rt-world!
                       session #:runtime-source-paths runtime-source-paths)])
          (void rt-wid)
          info)))
  (cond
    [(not rt-info)
     (store-diagnostic!
      store scheme-wid 'missing-rt-world
      "scheme world image requires a compiled rt runtime world"
      (list (list 'program program-id)))]
    [(session-has-errors? session)
     (void)]
    [else
     (unless (and program-id
                  (ci:store-has? store program-id 'scheme/boundary-manifest))
       (commit-scheme-boundary-manifests!
        session program-id (rt-world-info-legacy-exports rt-info)
        #:rt-manifests rt-manifests))
     (cond
       [(session-has-errors? session) (void)]
       [else
        (build-scheme-world-image!*+ session store program-id scheme-wid image-id
                                     rt-info base expected)])]))

(define (build-scheme-world-image!*+ session store program-id scheme-wid image-id
                                     rt-info base expected)
  (define pci (ci:store-get store program-id 'program/core-index))
  (unless pci
    (raise-arguments-error 'build-scheme-world-image!
                           "missing program/core-index facet"
                           "program" program-id))
  (define start-label0 (cm:program-core-index-entry-label pci))
  (unless start-label0
    (raise-arguments-error 'build-scheme-world-image!
                           "scheme program has no start label"
                           "program" program-id))
  (define start-label
    (if (ci:label? start-label0)
        start-label0
        (ci:make-label start-label0)))
  (define program-asm (ci:store-get store program-id 'program/asm))
  (define program-data (ci:store-get store program-id 'program/data))
  (define program-metadata (ci:store-get store program-id 'program/metadata))
  (unless (and (ca:asm-program? program-asm)
               (list? program-data)
               (list? program-metadata))
    (raise-arguments-error 'build-scheme-world-image!
                           "scheme backend program facets are incomplete"
                           "program" program-id))
  (define rt-wid (rt-world-info-world-id rt-info))
  (define rt-sections (rt-world-info-new-sections rt-info))
  (define rt-legacy-exports (rt-world-info-legacy-exports rt-info))
  (define rt-exports-new (rt-world-info-new-exports rt-info))

  (define legacy-start-label (bridge:new-label->legacy start-label))
  ;; boot code section
  (define legacy-boot-code
    (append (sapi:scheme-boot-items legacy-start-label 'scheme-halt
                                    #:expected expected)
            (sapi:scheme-world-init-code-items
             (rt-world-info-legacy-frame-map rt-info))))
  (define boot-code-items
    (ca:asm-program-items
     (bridge:legacy-asm-items->asm-program legacy-boot-code)))
  (define boot-section
    (ca:make-section 'boot 'code 4 boot-code-items))
  (define text-section
    (ca:make-section 'scheme-text 'code 4
                     (ca:asm-program-items program-asm)))
  (define data-section
    (ca:make-section 'scheme-data 'data 8 program-data))
  (define rodata-section
    (ca:make-section 'scheme-rodata 'data 8 program-metadata))
  (define boundary-rodata-items
    (bridge:legacy-data-items->data-items
     (sapi:scheme-world-init-desc-items #:entry-label legacy-start-label)))
  (define boundary-section
    (ca:make-section 'boundary-rodata 'data 8 boundary-rodata-items))
  (define boot-data-sections
    (for/list ([s (in-list (sapi:scheme-boot-data-sections))])
      (bridge:legacy-section->section s)))
  (define sections
    (filter non-empty-section?
            (append (list boot-section text-section data-section
                          rodata-section boundary-section)
                    boot-data-sections)))

  ;; exports
  (define start-pair
    (find-final-and-frame store pci start-label))
  (unless start-pair
    (raise-arguments-error 'build-scheme-world-image!
                           "start function has no final/frame facets"
                           "start" start-label))
  (define boot-desc
    (sapi:default-scheme-world-boot-desc
     #:entry-label legacy-start-label #:expected expected))
  (define init-label (ci:make-label '(init-desc)))
  (define context-label (ci:make-label '(world-context)))
  (define exports
    (list
     (scheme-boot-export)
     (scheme-start-export (car start-pair) (cdr start-pair) start-label)
     (ca:make-data-export init-label
                          (sapi:scheme-world-boot-desc-init-desc-size boot-desc)
                          8)
     (ca:make-data-export context-label
                          (sapi:scheme-world-boot-desc-world-context-size boot-desc)
                          16)))
  (define imports
    (for/list ([e (in-list rt-exports-new)])
      (new-export->new-import e)))

  (define link-abi (ca:world-artifact-link-abi
                    (rt-world-info-new-artifact rt-info)))
  (define artifact
    (ca:make-world-artifact link-abi scheme-wid sections exports imports))

  ;; L3 image plan
  (define plan
    (ca:make-image-plan
     rcore:IMAGE-PLAN-VERSION
     (list scheme-wid rt-wid)
     (ca:make-image-ref scheme-wid (ci:make-label '(scheme-boot)))
     (ca:make-image-ref scheme-wid start-label)
     (ca:make-image-ref scheme-wid init-label)
     (ca:make-image-ref scheme-wid context-label)
     (ordered-section-order scheme-wid rt-wid sections rt-sections)))

  ;; Compose through frozen compat linker, then convert back to new record.
  (define legacy-scheme-world
    (bridge:new-world-artifact->legacy-world-artifact artifact))
  (define legacy-plan
    (bridge:new-image-plan->legacy plan))
  (define legacy-image
    (rcore:compose-image
     (list legacy-scheme-world (rt-world-info-legacy-world rt-info))
     legacy-plan #:base base))
  (define image (bridge:legacy-image->new-image legacy-image))

  ;; commit scheme world facets + image facets + scheme abi layout
  (define program-deps
    (list (ci:info-key program-id 'program/core-index)
          (ci:info-key program-id 'program/asm)
          (ci:info-key program-id 'program/data)
          (ci:info-key program-id 'program/metadata)))
  (define rt-world-deps
    (list (ci:info-key rt-wid 'world/sections)
          (ci:info-key rt-wid 'world/exports)
          (ci:info-key rt-wid 'world/artifact)))
  (define start-deps
    (list (ci:info-key program-id 'program/final-index)))
  (define abi-layout (sapi:scheme-abi-layout-typed))
  (ci:store-commit!
   store
   (ci:make-translation-result
    (list
     (ci:make-production (ci:info-key scheme-wid 'world/sections)
                         sections
                         #:deps (append program-deps rt-world-deps))
     (ci:make-production (ci:info-key scheme-wid 'world/exports)
                         exports
                         #:deps (append start-deps
                                        (list (ci:info-key scheme-wid 'world/sections))))
     (ci:make-production (ci:info-key scheme-wid 'world/imports)
                         imports
                         #:deps (append rt-world-deps
                                        (list (ci:info-key scheme-wid 'world/sections))))
     (ci:make-production (ci:info-key scheme-wid 'scheme/abi-layout)
                         abi-layout
                         #:deps (list (ci:info-key scheme-wid 'world/sections)))
     (ci:make-production (ci:info-key scheme-wid 'world/artifact)
                         artifact
                         #:deps (list (ci:info-key scheme-wid 'world/sections)
                                      (ci:info-key scheme-wid 'world/exports)
                                      (ci:info-key scheme-wid 'world/imports)))
     (ci:make-production (ci:info-key image-id 'image/plan)
                         plan
                         #:deps (list (ci:info-key scheme-wid 'world/artifact)
                                      (ci:info-key rt-wid 'world/artifact)))
     (ci:make-production (ci:info-key image-id 'image)
                         image
                         #:deps (list (ci:info-key image-id 'image/plan)
                                      (ci:info-key scheme-wid 'world/artifact)
                                      (ci:info-key rt-wid 'world/artifact))))
    '()))
  (void))
