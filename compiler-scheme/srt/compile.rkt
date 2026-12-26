#lang racket/base

;; Srt compiler bridge + pre-layout pcode bundle.
;;
;; Srt sources live in top-level `runtime/srt/*.srt` and use srt module
;; identity (`(module (srt ...) srt ...)`).  This module reads/macro-expands
;; them, reuses the unchanged rt raw frontend and backend algorithm passes
;; (declare/parse/check/optimize/storage/lower, verify/liveness/pre-frame
;; planning), then emits through srt's own 24B scheme-frame pre-layout emitter
;; in compiler-scheme/srt/.  rt's compiler flow in compiler/ is not
;; parameterized or modified.

(provide (struct-out srt-helper)
         (struct-out srt-bundle)
         load-srt-bundle)

(require racket/file
         racket/list
         racket/path
         racket/runtime-path
         racket/string
         racket/vector
         "../../compiler/common/api.rkt"
         "../../compiler/common/diagnostics.rkt"
         "../../compiler/macro/expand-program.rkt"
         "../../compiler/macro/model.rkt"
         "../../compiler/lang/rt/declarations.rkt"
         "../../compiler/lang/rt/frontend.rkt"
         "../../compiler/lang/rt/declare.rkt"
         "../../compiler/backend/rt/ir.rkt"
         "../../compiler/backend/rt/frame.rkt"
         "frame.rkt"
         "pre-compile.rkt"
         "reader.rkt")

(define-runtime-path srt-dir "../../runtime/srt")

(struct srt-helper
  (export-name          ; symbol in srt source
   link-label           ; symbol emitted in merged scheme asm
   frame-size
   param-offsets        ; vector index -> byte offset in srt frame
   budget)              ; static max srt frame chain bytes
  #:transparent)

(struct srt-bundle
  (helper               ; srt-helper for sc_gc_alloc_raw (convenience alias)
   helpers              ; hash export-name -> srt-helper
   function-aliases     ; list of (source-symbol . target-symbol)
   global-aliases       ; list of (source-symbol . target-symbol)
   renamed-prelayout    ; pre-RA pcode bundle renamed+aliased for scheme merge
   call-graph)          ; hash renamed-fn-label -> list of renamed callee labels
  #:transparent)

(define cached (box #f))

(define (srt-source-files)
  (define files
    (sort
     (for/list ([p (in-list (directory-list srt-dir))]
                #:when (and (file-exists? (build-path srt-dir p))
                            (regexp-match? #rx"\\.srt$" (path->string p))))
       (build-path srt-dir p))
     path<?))
  (unless (pair? files)
    (error 'srt "no srt source files in ~a" srt-dir))
  files)

(define (as-symbol-name x)
  (cond
    [(symbol? x) x]
    [(string? x) (string->symbol x)]
    [else x]))

;; Rewrite rt_* machine label symbols to srt_* in the srt artifact.
(define (srt-label-symbol sym)
  (define s (symbol->string sym))
  (if (and (>= (string-length s) 3)
           (string=? (substring s 0 3) "rt_"))
      (string->symbol (string-append "srt_" (substring s 3)))
      sym))

;; Adapt srt macro modules to the shared raw frontend passes.  The runtime
;; semantic identity remains srt (paths, reader, frame layout, labels); this
;; only lets compiler-scheme reuse the unchanged raw typed frontend.
(define (srt-macro-module->raw-frontend m)
  (define iface (macro-module-interface m))
  (define iface*
    (if (macro-interface? iface)
        (make-macro-interface (macro-interface-path iface)
                              'rt
                              (macro-interface-exports iface)
                              (macro-interface-imports iface))
        iface))
  (make-macro-module (macro-module-path m)
                     'rt
                     (macro-module-scope m)
                     (macro-module-syntax m)
                     (macro-module-definitions m)
                     (macro-module-bindings m)
                     (macro-module-protocol m)
                     iface*
                     (macro-module-source-form m)))

(define (declared-module-by-path declared path-datum)
  (for/first ([dm (in-vector (declared-program-modules declared))]
              #:when (equal? (module-path->datum (declared-module-path dm))
                             path-datum))
    dm))

(define (find-export-binding-id dm export-name)
  (define exp
    (for/first ([e (in-vector (declared-module-exports dm))]
                #:when (and (eq? (module-export-space e) 'value)
                            (eq? (module-export-name e) export-name)))
      e))
  (unless exp
    (error 'srt "srt module ~a does not export ~a"
           (module-path->datum (declared-module-path dm)) export-name))
  (rt-binding-id (module-export-binding exp)))

(define (find-export-module declared export-name)
  (for/first ([dm (in-vector (declared-program-modules declared))]
              #:when (for/first ([e (in-vector (declared-module-exports dm))]
                                 #:when (and (eq? (module-export-space e) 'value)
                                             (eq? (module-export-name e) export-name)))
                        e))
    dm))

(define (declared-helper-function dm export-name)
  (define bid (find-export-binding-id dm export-name))
  (for/first ([fd (in-vector (declared-module-functions dm))]
              #:when (binding-id=? (function-decl-binding-id fd) bid))
    fd))

(define (build-call-graph lir)
  (for/hash ([fn (in-vector (lir-program-functions lir))])
    (define name (srt-label-symbol (as-symbol-name (lir-function-name fn))))
    (define callees
      (remove-duplicates
       (append
        (for*/list ([b (in-vector (lir-function-blocks fn))]
                    [i (in-vector (lir-block-instrs b))]
                    #:when (lir-call? i))
          (srt-label-symbol (as-symbol-name (lir-call-callee i))))
        (for/list ([b (in-vector (lir-function-blocks fn))]
                   #:when (term-tailcall? (lir-block-term b)))
          (srt-label-symbol
           (as-symbol-name (term-tailcall-callee (lir-block-term b))))))))
    (values name callees)))

(define (compile-srt-bundle)
  (define files (srt-source-files))
  (define src
    (string-join (for/list ([f (in-list files)]) (file->string f)) "\n"))
  (define entry-module '(srt gc))
  (define forms (read-program-string src '<srt-runtime>))
  (define mp (expand-program forms))
  (define raw-modules
    (map srt-macro-module->raw-frontend (macro-program-modules mp)))
  (define-values (declared ddiags)
    (declare-rt-program raw-modules entry-module))
  (when (pair? ddiags) (raise-diagnostics! ddiags))
  (unless declared (error 'srt "srt declare produced no program"))
  (define-values (typed tdiags)
    (compile-rt-declared/optimized declared))
  (when (pair? tdiags) (raise-diagnostics! tdiags))
  (unless typed (error 'srt "srt frontend produced no typed program"))

  ;; Pre-RA pcode bundle: scheme compilation merges the raw pcode units
  ;; before layout/relaxation for precise cross-artifact branches.
  (define pre-build (prepare-srt-typed-prelayout typed declared))
  (define lir (srt-prelayout-build-lir pre-build))
  (define-values (_final-pipeline final-frame-layouts)
    (srt-prelayout-final-facts pre-build))
  ;; Parameter slot offsets are fixed by the original L2 layout; frame sizes and
  ;; static stack budgets consume final L5 frame facts through one canonical
  ;; srt_* label namespace shared with the scheme merge.
  (define frame-layouts (srt-prelayout-build-frame-layouts pre-build))
  (define call-graph (build-call-graph lir))
  (define final-frame-sizes-by-label
    (for/hash ([(name fl) (in-hash final-frame-layouts)])
      (values (srt-label-symbol (as-symbol-name name))
              (frame-layout-size fl))))

  (define (build-helper export-name expected-params)
    (define dm (find-export-module declared export-name))
    (unless dm
      (error 'srt "no srt module exports ~a" export-name))
    (define helper-fd (declared-helper-function dm export-name))
    (unless helper-fd
      (error 'srt "missing ~a declaration in ~a"
             export-name (module-path->datum (declared-module-path dm))))
    (define link-label-raw
      (as-symbol-name (function-decl-link-label helper-fd)))
    (define link-label (srt-label-symbol link-label-raw))
    (define helper-fn
      (for/first ([fn (in-vector (lir-program-functions lir))]
                  #:when (eq? (as-symbol-name (lir-function-name fn))
                              link-label-raw))
        fn))
    (unless helper-fn
      (error 'srt "missing lowered function for ~a" export-name))
    (define helper-fl (hash-ref frame-layouts (lir-function-name helper-fn)))
    (define params (frame-layout-params helper-fl))
    (unless (= (vector-length params) expected-params)
      (error 'srt "~a must have ~a raw params, got ~a"
             export-name expected-params (vector-length params)))
    (define param-offsets
      (for/vector ([i (in-range (vector-length params))])
        (let ([p (vector-ref params i)])
          (unless (= (frame-param-index p) i)
            (error 'srt "unexpected param index in helper ~a" export-name))
          (frame-param-offset p))))
    (define helper-frame-size
      (hash-ref final-frame-sizes-by-label link-label
                (lambda ()
                  (error 'srt "missing final frame layout for ~a"
                         link-label-raw))))
    (srt-helper export-name
                link-label
                helper-frame-size
                param-offsets
                (srt-call-budget call-graph final-frame-sizes-by-label
                                 link-label)))

  ;; Runtime entry points consumed by scheme emit, with required raw arity.
  (define helper-specs
    '((sc_gc_alloc_raw . 5)
      (sc_stack_capture . 9)
      (sc_stack_restore . 8)
      (sc_stack_abort . 6)
      (sc_stack_apply . 13)))
  (define helpers
    (for/hash ([spec (in-list helper-specs)])
      (values (car spec) (build-helper (car spec) (cdr spec)))))
  (define helper (hash-ref helpers 'sc_gc_alloc_raw))
  (define function-aliases
    (append*
     (for/list ([dm (in-vector (declared-program-modules declared))])
       (for/list ([fd (in-vector (declared-module-functions dm))])
         (cons (as-symbol-name (function-decl-source-name fd))
               (srt-label-symbol
                (as-symbol-name (function-decl-link-label fd))))))))
  (define global-aliases
    (append*
     (for/list ([dm (in-vector (declared-program-modules declared))])
       (for/list ([gd (in-vector (declared-module-globals dm))])
         (cons (as-symbol-name (global-decl-source-name gd))
               (srt-label-symbol
                (as-symbol-name (global-decl-link-label gd))))))))
  (define renamed-prelayout
    (rename-srt-prelayout-for-scheme
     (srt-prelayout-build-prelayout-program pre-build)
     function-aliases global-aliases))
  (srt-bundle helper helpers function-aliases global-aliases
              renamed-prelayout call-graph))

(define (load-srt-bundle)
  (or (unbox cached)
      (let ([bundle (compile-srt-bundle)])
        (set-box! cached bundle)
        bundle)))
