#lang racket/base

;; Srt compiler bridge + asm artifact merge.
;;
;; Srt sources live in top-level `runtime/srt/*.srt` and use srt module
;; identity (`(module (srt ...) srt ...)`).  This module reads/macro-expands
;; them, reuses the unchanged rt raw frontend and backend algorithm passes
;; (declare/parse/check/optimize/storage/lower, verify/liveness/regalloc/
;; assign/materialize), then emits through srt's own 24B scheme-frame layout
;; and emitter in compiler-scheme/srt/.  rt's compiler flow in compiler/ is
;; not parameterized or modified.

(provide (struct-out srt-helper)
         (struct-out srt-bundle)
         load-srt-bundle
         merge-srt-asm)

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
         "../../compiler/backend/rt/compile.rkt"
         "../../compiler/backend/rt/ir.rkt"
         "../../compiler/backend/rt/assign.rkt"
         "../../compiler/backend/rt/frame.rkt"
         "../../compiler/backend/rt/verify.rkt"
         "../../compiler/backend/rt/materialize.rkt"
         "../../compiler/backend/rv64/asm.rkt"
         "../../compiler/backend/rv64/metadata.rkt"
         "frame.rkt"
         "emit.rkt"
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
  (asm                  ; srt raw asm-program (srt labels)
   helper               ; srt-helper for sc_gc_alloc_raw (convenience alias)
   helpers              ; hash export-name -> srt-helper
   function-aliases     ; list of (source-symbol . target-symbol)
   global-aliases)      ; list of (source-symbol . target-symbol)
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

(define (rename-label-data x)
  (cond
    [(symbol? x) (srt-label-symbol x)]
    [(string? x)
     (define sym (string->symbol x))
     (if (eq? sym (srt-label-symbol sym)) x
         (symbol->string (srt-label-symbol sym)))]
    [(pair? x) (cons (rename-label-data (car x)) (rename-label-data (cdr x)))]
    [(vector? x)
     (for/vector ([v (in-vector x)]) (rename-label-data v))]
    [else x]))

(define (rename-source-map-entry e)
  (define (maybe-sym x) (and x (rename-label-data x)))
  (source-map-entry (rename-label-data (source-map-entry-anchor e))
                    (maybe-sym (source-map-entry-function e))
                    (source-map-entry-block e)
                    (source-map-entry-item e)
                    (source-map-entry-loc e)))

(define (rename-asm-labels asm)
  (asm-program
   (rename-label-data (asm-program-program-items asm))
   (rename-label-data (asm-program-rich-data asm))
   (rename-label-data (asm-program-defined-labels asm))
   (rename-label-data (asm-program-rodata-labels asm))
   (rename-label-data (asm-program-data-rich-data asm))
   (rename-label-data (asm-program-data-labels asm))
   (rename-label-data (asm-program-bss-items asm))
   (rename-label-data (asm-program-bss-labels asm))
   (for/vector ([e (in-vector (asm-program-source-map asm))])
     (rename-source-map-entry e))))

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

(define (located-frame-info located)
  (for/hash ([lf (in-vector (located-program-functions located))])
    (define fn (located-function-function lf))
    (define name (as-symbol-name (lir-function-name fn)))
    (define fl (build-srt-frame-layout fn))
    (define callees
      (remove-duplicates
       (append
        (for*/list ([b (in-vector (lir-function-blocks fn))]
                    [i (in-vector (lir-block-instrs b))]
                    #:when (lir-call? i))
          (as-symbol-name (lir-call-callee i)))
        (for/list ([b (in-vector (lir-function-blocks fn))]
                   #:when (term-tailcall? (lir-block-term b)))
          (as-symbol-name (term-tailcall-callee (lir-block-term b)))))))
    (values name (list (frame-layout-size fl) callees))))

(define (compute-budget located root)
  (define info (located-frame-info located))
  (define (dfs name path)
    (when (memq name path)
      (error 'srt "srt call graph cycle at ~a" name))
    (define hit (hash-ref info name
                          (lambda ()
                            (error 'srt
                                   "srt callee ~a missing from located program"
                                   name))))
    (define fs (car hit))
    (define callees (cadr hit))
    (+ fs
       (for/fold ([m 0]) ([c (in-list callees)])
         (max m (dfs c (cons name path))))))
  (dfs root '()))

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

  ;; Reuse rt's backend passes (verify/optimize/liveness/regalloc/assign)
  ;; without rt's frame layout or emitter, then materialize and emit with
  ;; srt's own 24B scheme-frame layout/emitter.
  (define located (compile-rt-typed-located typed declared))
  (define-values (materialized mdiags)
    (materialize-located-program/raw located))
  (when (pair? mdiags) (raise-diagnostics! mdiags))
  (define-values (final fdiags)
    (verify-located-program materialized #:final? #t))
  (when (pair? fdiags) (raise-diagnostics! fdiags))
  (define asm0 (emit-srt-located-program final))
  (define asm (rename-asm-labels asm0))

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
    (define helper-lf
      (for/first ([lf (in-vector (located-program-functions located))]
                  #:when (eq? (as-symbol-name
                               (lir-function-name (located-function-function lf)))
                              link-label-raw))
        lf))
    (unless helper-lf
      (error 'srt "missing located function for ~a" export-name))
    (define helper-fl
      (build-srt-frame-layout (located-function-function helper-lf)))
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
    (srt-helper export-name
                (srt-label-symbol link-label-raw)
                (frame-layout-size helper-fl)
                param-offsets
                (compute-budget located link-label-raw)))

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
  (srt-bundle asm helper helpers function-aliases global-aliases))

(define (load-srt-bundle)
  (or (unbox cached)
      (let ([bundle (compile-srt-bundle)])
        (set-box! cached bundle)
        bundle)))

;; ---------------------------------------------------------------------------
;; asm-program merging (scheme image + srt runtime artifact)

(define (label-item-name item)
  (and (pair? item) (eq? (car item) 'label)
       (let ([v (cadr item)])
         (cond
           [(symbol? v) v]
           [(and (list? v) (pair? v) (symbol? (car v)) (null? (cdr v)))
            (car v)]
           [else #f]))))

(define (alias-table aliases)
  (for/hash ([p (in-list aliases)])
    (values (cdr p) (car p))))

(define (insert-code-aliases items fn-aliases)
  (define table (alias-table fn-aliases))
  (define out '())
  (for ([item (in-list items)])
    (define target (label-item-name item))
    (when target
      (define alias (hash-ref table target #f))
      (when alias
        (set! out (cons (list 'label alias) out))))
    (set! out (cons item out)))
  (reverse out))

(define (insert-bss-aliases items global-aliases)
  (define table (alias-table global-aliases))
  (define out '())
  (for ([item (in-list items)])
    (define target (label-item-name item))
    (when target
      (define alias (hash-ref table target #f))
      (when alias
        (set! out (cons (list 'label alias) out))))
    (set! out (cons item out)))
  (reverse out))

(define (merge-srt-asm scheme-asm bundle)
  (define srt-asm (srt-bundle-asm bundle))
  (define fn-aliases (srt-bundle-function-aliases bundle))
  (define gl-aliases (srt-bundle-global-aliases bundle))

  (define scheme-items (asm-program-program-items scheme-asm))
  (define srt-items (insert-code-aliases
                     (asm-program-program-items srt-asm) fn-aliases))
  (define scheme-defined (asm-program-defined-labels scheme-asm))
  (define alias-labels (for/list ([p (in-list fn-aliases)]) (car p)))
  (define merged-defined
    (append scheme-defined alias-labels
            (asm-program-defined-labels srt-asm)))

  (define merged-rodata-rich
    (append (asm-program-rich-data scheme-asm)
            (asm-program-rich-data srt-asm)))
  (define merged-rodata-labels
    (append (asm-program-rodata-labels scheme-asm)
            (asm-program-rodata-labels srt-asm)))
  (define merged-data-rich
    (append (asm-program-data-rich-data scheme-asm)
            (asm-program-data-rich-data srt-asm)))
  (define merged-data-labels
    (append (asm-program-data-labels scheme-asm)
            (asm-program-data-labels srt-asm)))
  (define merged-bss-items
    (append (asm-program-bss-items scheme-asm)
            (insert-bss-aliases (asm-program-bss-items srt-asm) gl-aliases)))
  (define merged-bss-labels
    (append (asm-program-bss-labels scheme-asm)
            (for/list ([p (in-list gl-aliases)]) (list (car p)))
            (asm-program-bss-labels srt-asm)))
  (define merged-source-map
    (vector-append (asm-program-source-map scheme-asm)
                   (asm-program-source-map srt-asm)))

  (asm-program (append scheme-items srt-items)
               merged-rodata-rich
               merged-defined
               merged-rodata-labels
               merged-data-rich
               merged-data-labels
               merged-bss-items
               merged-bss-labels
               merged-source-map))
