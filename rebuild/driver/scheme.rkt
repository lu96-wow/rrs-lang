#lang racket/base

;; Top-level scheme compile driver over the CompileStore/session pipeline.
;;
;;   source/file
;;     -> S1 mixed reader + macro facets
;;     -> rt runtime world (frozen rt pipeline; stored as new rt world)
;;     -> S2 scheme frontend facets (program/core-index)
;;     -> S3 boundary manifest facets + validation against rt L1 exports
;;     -> S4 scheme backend facets
;;     -> S4 scheme world / image plan / composed image facets

(provide analyze-scheme-source
         analyze-scheme-file
         compile-scheme-source
         compile-scheme-file
         write-scheme-image!
         scheme-default-output-path
         scheme-default-image-base
         scheme-compilation-image
         scheme-compilation-image-plan
         scheme-compilation-world-artifact
         scheme-compilation-rt-world-artifact
         scheme-compilation-entry
         scheme-compilation-start-label
         scheme-compilation-core-module
         scheme-compilation-final-module
         scheme-compilation-asm)

(require racket/file
         racket/list
         racket/path
         racket/string
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in ca: "../core/artifact.rkt")
         (prefix-in cm: "../core/module.rkt")
         (prefix-in cir: "../core/ir.rkt")
         (prefix-in rtimage: "../compat/rt/compiler/core/image.rkt")
         "../scheme/reader.rkt"
         "../scheme/frontend/macro-layer.rkt"
         (prefix-in sfront: "../scheme/frontend/api.rkt")
         (prefix-in sapi: "../scheme/state/api.rkt")
         "../scheme/backend/engine.rkt"
         "../link/scheme-world-image.rkt"
         "session.rkt")

(define scheme-default-image-base rtimage:default-image-base)

(define scheme-default-output-path
  (case-lambda
    [(input-path) (path-replace-extension input-path (string->path ".bin"))]))

(define (source-id-for-name name)
  (cond
    [(ci:source-id? name) name]
    [(path? name) (ci:path-source-id (path->string name))]
    [(string? name) (ci:path-source-id name)]
    [(symbol? name) (ci:virtual-source-id (symbol->string name))]
    [else (ci:virtual-source-id (format "~a" name))]))

(define (register-all-facets! session)
  (register-scheme-reader-facets! session)
  (register-scheme-macro-facets! session)
  (sfront:register-scheme-facets! session)
  (sapi:register-scheme-state-facets! session)
  (register-scheme-backend-facets! session)
  (register-scheme-world-image-facets! session)
  (void))

(define (session-has-errors? session)
  (for/or ([d (in-list (session-diagnostics session))])
    (ci:diagnostic-error? d)))

(define (finish-pipeline! session module-ids entry-id base expected
                          runtime-source-paths rt-manifests)
  (define-values (expanded-mids _order)
    (if (or (session-has-errors? session) (null? module-ids))
        (values '() '())
        (expand-scheme-program! session module-ids #:entry-module entry-id)))
  (define rt-info
    (and (not (session-has-errors? session))
         (let-values ([(wid info)
                       (build-scheme-rt-world!
                        session
                        #:module-ids module-ids
                        #:runtime-source-paths runtime-source-paths)])
           (void wid)
           info)))
  (define program-id
    (and rt-info
         (not (session-has-errors? session))
         (let ([mids (if (pair? expanded-mids) expanded-mids module-ids)])
           (sfront:analyze-scheme-program!
            session mids entry-id
            #:rt-providers rt-manifests))))
  (when (and program-id rt-info (not (session-has-errors? session)))
    (commit-scheme-boundary-manifests!
     session program-id
     (rt-world-info-legacy-exports rt-info)
     #:rt-manifests rt-manifests))
  (when (and program-id rt-info (not (session-has-errors? session)))
    (run-scheme-backend!
     session program-id
     #:boundary-exports (rt-world-info-legacy-exports rt-info)))
  (when (and program-id rt-info (not (session-has-errors? session)))
    (build-scheme-world-image!
     session program-id
     #:base base
     #:runtime-source-paths runtime-source-paths
     #:rt-manifests rt-manifests
     #:expected expected))
  (values session (session-diagnostics session)))

(define (analyze-scheme-source source [name '<scheme>]
                               #:module-path [module-path #f]
                               #:base [base scheme-default-image-base]
                               #:expected [expected #f]
                               #:runtime-source-paths [runtime-source-paths #f]
                               #:rt-manifests [rt-manifests (hash)])
  (define session (make-compile-session))
  (register-all-facets! session)
  (define sid (source-id-for-name name))
  (define su (ci:make-source-unit sid 'scheme source
                                  (ci:source-id->display sid)))
  (define-values (module-ids entry-id)
    (read-mixed-source! session su #:module-path module-path))
  (finish-pipeline! session module-ids entry-id base expected
                    runtime-source-paths rt-manifests))

(define (analyze-scheme-file path
                             #:module-path [module-path #f]
                             #:base [base scheme-default-image-base]
                             #:expected [expected #f]
                             #:runtime-source-paths [runtime-source-paths #f]
                             #:rt-manifests [rt-manifests (hash)])
  (define session (make-compile-session))
  (register-all-facets! session)
  (define-values (module-ids entry-id)
    (if module-path
        (let* ([abs (simplify-path
                     (path->complete-path
                      (if (path? path) path (string->path path)))
                     #f)]
               [text (if (file-exists? abs) (file->string abs) "")])
          (read-mixed-source!
           session
           (ci:make-source-unit (ci:path-source-id (path->string abs))
                                'scheme text (path->string abs))
           #:module-path module-path))
        (read-mixed-file! session path)))
  (finish-pipeline! session module-ids entry-id base expected
                    runtime-source-paths rt-manifests))

(define (raise-if-errors! session diags)
  (define errors (filter ci:diagnostic-error? diags))
  (when (pair? errors)
    (error 'compile-scheme "~a" (ci:diagnostics->text errors #f))))

(define (compile-scheme-source source [name '<scheme>]
                               #:module-path [module-path #f]
                               #:base [base scheme-default-image-base]
                               #:expected [expected #f]
                               #:runtime-source-paths [runtime-source-paths #f]
                               #:rt-manifests [rt-manifests (hash)])
  (define-values (session diags)
    (analyze-scheme-source source name
                           #:module-path module-path
                           #:base base
                           #:expected expected
                           #:runtime-source-paths runtime-source-paths
                           #:rt-manifests rt-manifests))
  (raise-if-errors! session diags)
  session)

(define (compile-scheme-file path
                             #:module-path [module-path #f]
                             #:base [base scheme-default-image-base]
                             #:expected [expected #f]
                             #:runtime-source-paths [runtime-source-paths #f]
                             #:rt-manifests [rt-manifests (hash)])
  (define-values (session diags)
    (analyze-scheme-file path
                         #:module-path module-path
                         #:base base
                         #:expected expected
                         #:runtime-source-paths runtime-source-paths
                         #:rt-manifests rt-manifests))
  (raise-if-errors! session diags)
  session)

;; ---------------------------------------------------------------------------
;; session/store accessors

(define (scheme-program-id session)
  (for/first ([pair (in-list (ci:store-list (session-store session)
                                            'program/core-index))])
    (car pair)))

(define (compilation-image session)
  (ci:store-get (session-store session)
                (ci:make-image-id 'scheme) 'image))

(define (scheme-compilation-image session)
  (compilation-image session))

(define (scheme-compilation-image-plan session)
  (ci:store-get (session-store session)
                (ci:make-image-id 'scheme) 'image/plan))

(define (scheme-compilation-world-artifact session [world 'scheme])
  (ci:store-get (session-store session)
                (ci:make-world-id world) 'world/artifact))

(define (scheme-compilation-rt-world-artifact session)
  (scheme-compilation-world-artifact session 'rt))

(define (scheme-compilation-core-module session)
  (define pid (scheme-program-id session))
  (and pid (ci:store-get (session-store session) pid 'program/core-index)))

(define (scheme-compilation-entry session)
  (define pid (scheme-program-id session))
  (and pid
       (let ([info (sfront:scheme-program-info-for (session-store session) pid)])
         (and info (sfront:scheme-program-info-entry-label info)))))

(define (scheme-compilation-start-label session)
  (define pid (scheme-program-id session))
  (and pid
       (let ([info (sfront:scheme-program-info-for (session-store session) pid)])
         (and info (sfront:scheme-program-info-start-label info)))))

(define (scheme-compilation-final-module session)
  (define store (session-store session))
  (define pid (scheme-program-id session))
  (define index (and pid (ci:store-get store pid 'program/final-index)))
  (for/list ([fid (in-list (or index '()))])
    (ci:store-get store fid 'function/final)))

(define (scheme-compilation-asm session)
  (define pid (scheme-program-id session))
  (and pid (ci:store-get (session-store session) pid 'program/asm)))

(define (write-scheme-image! image path)
  (define img
    (cond
      [(ca:image? image) image]
      [(compile-session? image) (scheme-compilation-image image)]
      [else
       (error 'write-scheme-image! "expected a core artifact image or session, got ~s"
              image)]))
  (unless (ca:image? img)
    (error 'write-scheme-image! "no scheme image available"))
  (call-with-output-file path
    #:exists 'replace
    (lambda (out)
      (write-bytes (ca:image-bytes img) out))))
