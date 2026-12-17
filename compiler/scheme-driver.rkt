#lang racket/base

;; Top-level scheme compile driver: unified frontend graph with rt runtime
;; sources + user rt dependencies compiled into the rt world.

(provide compile-scheme-file
         compile-scheme-source
         compile-scheme-file-worlds
         compile-scheme-source-worlds
         write-scheme-image!
         scheme-compilation?
         scheme-compilation-entry
         scheme-compilation-core-module
         scheme-compilation-final-module
         scheme-compilation-asm
         scheme-compilation-image
         scheme-compilation-rt-abi)

(require racket/list
         racket/string
         racket/file
         racket/runtime-path
         racket/path
         "common/api.rkt"
         "common/diagnostic.rkt"
         "common/error.rkt"
         "macro/api.rkt"
         "lang/scheme/api.rkt"
         "lang/scheme/program.rkt"
         "frontend/program.rkt"
         (prefix-in mixed: "frontend/reader.rkt")
         "flow/api.rkt"
         "core/api.rkt")

(define (scheme-compilation? x) (tagged-list? x 'scheme-compilation))
(define (make-scheme-compilation source entry core final asm image rt-abi)
  (list 'scheme-compilation
        (list 'source source)
        (list 'entry entry)
        (list 'core-module core)
        (list 'final-module final)
        (list 'asm asm)
        (list 'image image)
        (list 'rt-abi rt-abi)))
(define (scheme-compilation-entry c) (tagged-field c 'entry))
(define (scheme-compilation-core-module c) (tagged-field c 'core-module))
(define (scheme-compilation-final-module c) (tagged-field c 'final-module))
(define (scheme-compilation-asm c) (tagged-field c 'asm))
(define (scheme-compilation-image c) (tagged-field c 'image))
(define (scheme-compilation-rt-abi c) (tagged-field c 'rt-abi))

(define (raise-if-diags! ds)
  (when (pair? ds) (raise-diagnostics! ds)))

(define-runtime-path runtime-root "..")

;; Default rt-world runtime sources shipped in every scheme image.  They are
;; ordinary rt modules compiled before the scheme module so the scheme backend
;; can consume a printable `rt-abi-export` table.  The RB1 bring-up modules
;; (runtime/scheme/{context,init,alloc,segment}.rt) are exercised by the
;; standalone rt runtime tests and are not part of the default scheme world.
(define runtime-world-files
  (list "runtime/rt/mem.rt"
        "runtime/rt/rt.rt"
        "runtime/rt/object.rt"
        "runtime/scheme/abi.rt"
        "runtime/scheme/meta.rt"
        "runtime/scheme/trap.rt"
        "runtime/scheme/gc.rt"
        "runtime/scheme/world_init.rt"))

(define (default-runtime-sources)
  (for/list ([rel (in-list runtime-world-files)])
    (file->string (build-path runtime-root rel))))

(define (strip-shared-base-helpers items)
  ;; rt-only emission ends with the shared base helpers
  ;; (underflow_entry / stack-fault).  The scheme module emission emits the same
  ;; helpers plus scheme-trap, so keep only one copy when combining asm items.
  (let loop ([xs items] [acc '()])
    (cond
      [(null? xs) (reverse acc)]
      [(and (asm-label? (car xs))
            (eq? (asm-label-name (car xs)) 'underflow_entry))
       (reverse acc)]
      [else (loop (cdr xs) (cons (car xs) acc))])))

(define (non-empty-section? s)
  (pair? (section-items s)))

;; ---------------------------------------------------------------------------
;; combined program input (user modules + rt runtime sources)

(define (module-stx-key m)
  (if (mixed:module-form-syntax? m)
      (mixed:module-form-path-datum m)
      m))

(define (merge-module-stxs module-lists)
  (define seen (make-hash))
  (define out-rev '())
  (for ([mods (in-list module-lists)])
    (for ([m (in-list mods)])
      (define key (module-stx-key m))
      (unless (hash-has-key? seen key)
        (hash-set! seen key #t)
        (set! out-rev (cons m out-rev)))))
  (reverse out-rev))

(define (read-runtime-modules sources)
  (cond
    [(null? sources) '()]
    [else
     (mixed:read-program-string (string-join sources "\n") 'rt-runtime)]))

(define (user-entry-module-from-modules modules)
  ;; Reader output appends default syntax modules before user modules; the
  ;; last module form is the root user module for string inputs.
  (define module-forms
    (filter mixed:module-form-syntax? modules))
  (and (pair? module-forms)
       (entry-module (mixed:module-form-path-datum (last module-forms)))))

(define (combined-program-from-modules user-modules runtime-sources)
  (define runtime-modules
    (read-runtime-modules
     (if runtime-sources runtime-sources (default-runtime-sources))))
  (merge-module-stxs (list user-modules runtime-modules)))

(define (compile-rt-core-to-world rt-core)
  ;; Compile the combined rt world core (runtime modules + any user rt modules
  ;; reached through scheme->rt boundary requires) into final/frame-map/sections.
  (if (not rt-core)
      (values #f #f #f '() '())
      (let* ([rt-backend
              (let-values ([(flow diags)
                            (run-backend-module-flow rt-core)])
                (raise-if-diags! diags)
                flow)]
             [rt-final (flow-result-ref rt-backend 'final-module)]
             [rt-fm (flow-result-ref rt-backend 'frame-map)]
             [rt-asm (flow-result-ref rt-backend 'asm)]
             [rt-code (strip-shared-base-helpers (asm-items rt-asm))]
             [rt-sections
              (filter
               non-empty-section?
               (list
                (make-section 'rt-text 'code 4 rt-code)
                (make-section 'rt-data 'data 8
                              (emit-module-globals rt-final))
                (make-section 'rt-rodata 'data 8
                              (emit-module-metadata rt-final rt-fm))))])
        (values rt-final rt-fm rt-sections rt-code))))

(define (combine-core-modules scheme-core rt-cores)
  (if (null? rt-cores)
      scheme-core
      (make-core-module
       (core-module-path scheme-core)
       (append (core-module-globals scheme-core)
               (append* (map core-module-globals rt-cores)))
       (append (core-module-funs scheme-core)
               (append* (map core-module-funs rt-cores))))))

;; Internal result of compiling both worlds (used by image compilation and by
;; the separate artifact-file workflow consumed by `compiler/link.rkt`).
(struct compiled-world-set
  (source entry core final asm rt-abi scheme-world rt-world)
  #:transparent)

(define (build-world-set program entry-mod-info source
                         #:expected [expected #f]
                         #:boundaries [boundaries '()]
                         #:scope-world [scope-world (make-scope-world)])
  (define-values (frontend diags)
    (analyze-frontend-program program entry-mod-info
                              #:boundaries boundaries
                              #:scope-world scope-world))
  (raise-if-diags! diags)
  (unless (eq? (frontend-program-entry-language frontend) 'scheme)
    (raise-diagnostics!
     (list (make-diagnostic
            'driver
            "scheme driver requires a scheme entry module"
            (list 'entry-path (frontend-program-entry-path frontend)
                  'entry-language (frontend-program-entry-language frontend))))))
  (define scheme-core (frontend-program-scheme-core frontend))
  (define rt-core
    (and (frontend-program-rt-present? frontend)
         (frontend-program-rt-core frontend)))
  ;; The unified frontend analyzed runtime sources + user rt modules together.
  (define-values (rt-final rt-fm rt-sections rt-code-items)
    (compile-rt-core-to-world rt-core))
  (define rt-abi
    (if (not rt-final)
        '()
        (rt-abi-exports rt-final rt-fm #:boundaries boundaries)))
  (raise-if-diags! (validate-boundary-entries boundaries rt-abi))
  (define core (if rt-core
                  (combine-core-modules scheme-core (list rt-core))
                  scheme-core))
  (define entry-label (frontend-program-entry-label frontend))
  (define scheme-start-label
    (or (frontend-program-scheme-entry-label frontend) entry-label))
  ;; Scheme and rt worlds are emitted as separate final artifacts; the scheme
  ;; backend consumes the external rt-abi-export table and never needs rt
  ;; functions in its own code-info.
  (define-values (backend diags2)
    (run-backend-module-flow scheme-core #:boundary-abi rt-abi))
  (raise-if-diags! diags2)
  (define final-scheme (flow-result-ref backend 'final-module))
  (define fm (flow-result-ref backend 'frame-map))
  (define scheme-asm (flow-result-ref backend 'asm))
  (define final
    (if rt-final
        (combine-core-modules final-scheme (list rt-final))
        final-scheme))
  (define all-code-items
    (append rt-code-items (asm-items scheme-asm)))
  ;; Scheme world artifact: boot + scheme code + scheme globals/rodata + fixed
  ;; boot-owned memory sections.  The rt world artifact is independently
  ;; compiled and later combined by the section-table linker.
  (define init-code (world-init-code-items rt-fm))
  (define init-desc
    (world-init-desc-items #:entry-world 'scheme
                           #:entry-label scheme-start-label
                           #:halt-label 'scheme-halt))
  (define scheme-sections
    (filter
     non-empty-section?
     (append
      (list
       (make-section 'boot 'code 4
                     (append
                      (scheme-boot-items scheme-start-label 'scheme-halt
                                         #:expected expected)
                      init-code))
       (make-section 'scheme-text 'code 4 (asm-items scheme-asm))
       (make-section 'scheme-data 'data 8 (emit-module-globals final-scheme))
       (make-section 'scheme-rodata 'data 8 (emit-module-metadata final-scheme fm))
       (make-section 'boundary-rodata 'data 8 init-desc))
      (scheme-boot-data-sections))))
  (define scheme-world
    (make-world-artifact 'scheme scheme-sections
                         (list (list 'scheme-entry
                                     (list 'label scheme-start-label)))))
  (define rt-world-artifact
    (make-world-artifact 'rt rt-sections rt-abi))
  (compiled-world-set source entry-label core final
                      (make-asm all-code-items) rt-abi
                      scheme-world rt-world-artifact))

(define (finish-compilation program entry-mod-info source
                            #:base [base default-image-base]
                            #:expected [expected #f]
                            #:boundaries [boundaries '()]
                            #:scope-world [scope-world (make-scope-world)])
  (define ws (build-world-set program entry-mod-info source
                              #:expected expected
                              #:boundaries boundaries
                              #:scope-world scope-world))
  (define image
    (link-world-artifacts (list (compiled-world-set-scheme-world ws)
                                (compiled-world-set-rt-world ws))
                          #:base base
                          #:entry-label 'scheme-boot))
  (make-scheme-compilation (compiled-world-set-source ws)
                           (compiled-world-set-entry ws)
                           (compiled-world-set-core ws)
                           (compiled-world-set-final ws)
                           (compiled-world-set-asm ws)
                           image
                           (compiled-world-set-rt-abi ws)))

(define (expand-combined-program user-modules runtime-sources #:scope-world scope-world)
  (define modules (combined-program-from-modules user-modules runtime-sources))
  (expand-program modules #:scope-world scope-world))

(define (compile-scheme-file path
                             #:base [base default-image-base]
                             #:expected [expected #f]
                             #:runtime-sources [runtime-sources #f]
                             #:boundaries [boundaries '()])
  (with-diagnostic-boundary
   (lambda ()
     (define-values (user-modules entry-module)
       (mixed:read-program-file path))
     (define scope-world (make-scope-world))
     (define program
       (expand-combined-program user-modules runtime-sources
                                #:scope-world scope-world))
     (finish-compilation program entry-module path
                         #:base base #:expected expected
                         #:boundaries boundaries
                         #:scope-world scope-world))))

(define (compile-scheme-source source [name '<scheme>]
                               #:module-path [module-path #f]
                               #:base [base default-image-base]
                               #:expected [expected #f]
                               #:runtime-sources [runtime-sources #f]
                               #:boundaries [boundaries '()])
  (with-diagnostic-boundary
   (lambda ()
     (define user-modules
       (mixed:read-program-string source name #:module-path module-path))
     (define entry-module (user-entry-module-from-modules user-modules))
     (define scope-world (make-scope-world))
     (define program
       (expand-combined-program user-modules runtime-sources
                                #:scope-world scope-world))
     (finish-compilation program entry-module name
                         #:base base #:expected expected
                         #:boundaries boundaries
                         #:scope-world scope-world))))

(define (compile-scheme-file-worlds path
                                     #:expected [expected #f]
                                     #:runtime-sources [runtime-sources #f]
                                     #:boundaries [boundaries '()])
  (with-diagnostic-boundary
   (lambda ()
     (define-values (user-modules entry-module)
       (mixed:read-program-file path))
     (define scope-world (make-scope-world))
     (define program
       (expand-combined-program user-modules runtime-sources
                                #:scope-world scope-world))
     (define ws
       (build-world-set program entry-module path
                        #:expected expected
                        #:boundaries boundaries
                        #:scope-world scope-world))
     (values (compiled-world-set-scheme-world ws)
             (compiled-world-set-rt-world ws)))))

(define (compile-scheme-source-worlds source [name '<scheme>]
                                      #:module-path [module-path #f]
                                      #:expected [expected #f]
                                      #:runtime-sources [runtime-sources #f]
                                      #:boundaries [boundaries '()])
  (with-diagnostic-boundary
   (lambda ()
     (define user-modules
       (mixed:read-program-string source name #:module-path module-path))
     (define entry-module (user-entry-module-from-modules user-modules))
     (define scope-world (make-scope-world))
     (define program
       (expand-combined-program user-modules runtime-sources
                                #:scope-world scope-world))
     (define ws
       (build-world-set program entry-module name
                        #:expected expected
                        #:boundaries boundaries
                        #:scope-world scope-world))
     (values (compiled-world-set-scheme-world ws)
             (compiled-world-set-rt-world ws)))))

(define (write-scheme-image! image path)
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out))))
