#lang racket/base

;; Driver facade: source/file -> image, rt-interface, raw artifact.
;;
;; The pipeline is:
;;   reader/module -> macro expansion -> declare/parse/check/optimize
;;   -> storage/lower -> backend passes -> emit/interface/artifact/link/image.

(provide compile-rt-source
         compile-rt-source/interface
         compile-rt-source/artifact
         compile-rt-source/all
         compile-rt-file
         compile-rt-file/interface
         compile-rt-file/artifact
         compile-rt-file/all)

(require racket/list
         "common/api.rkt"
         "common/diagnostics.rkt"
         "frontend/reader.rkt"
         "macro/expand-program.rkt"
         "macro/model.rkt"
         "lang/rt/declare.rkt"
         "lang/rt/frontend.rkt"
         "lang/rt/interface.rkt"
         "backend/rv64/artifact.rkt"
         "backend/rv64/link.rkt"
         "backend/rt/compile.rkt")

(define (ensure-ok! diags)
  (when (pair? diags)
    (raise-diagnostics! diags)))

(define (compile-declared-all declared typed)
  (define iface (compile-rt-typed-interface typed declared))
  (define artifact (compile-rt-typed-artifact typed declared))
  (define image (link-raw-artifacts->image (list artifact)))
  (values image iface artifact))

(define (compile-source-all source [name '<rt>]
                            #:entry [entry-path #f]
                            #:default-paths [default-paths #f])
  (define-values (declared typed diags)
    (compile-rt-source/stages source name
                              #:entry entry-path
                              #:default-paths default-paths))
  (ensure-ok! diags)
  (unless (and declared typed)
    (error 'driver "frontend produced no program"))
  (compile-declared-all declared typed))

(define (compile-rt-source/all source [name '<rt>]
                               #:entry [entry-path #f]
                               #:default-paths [default-paths #f])
  (compile-source-all source name #:entry entry-path
                      #:default-paths default-paths))

(define (compile-rt-source/artifact source [name '<rt>]
                                    #:entry [entry-path #f]
                                    #:default-paths [default-paths #f])
  (define-values (_image _iface artifact)
    (compile-source-all source name #:entry entry-path
                        #:default-paths default-paths))
  artifact)

(define (compile-rt-source/interface source [name '<rt>]
                                     #:entry [entry-path #f]
                                     #:default-paths [default-paths #f])
  (define-values (_image iface _artifact)
    (compile-source-all source name #:entry entry-path
                        #:default-paths default-paths))
  iface)

(define (compile-rt-source source [name '<rt>]
                           #:entry [entry-path #f]
                           #:default-paths [default-paths #f])
  (define-values (image _iface _artifact)
    (compile-source-all source name #:entry entry-path
                        #:default-paths default-paths))
  image)

(define (compile-file-all path #:entry [entry-path #f]
                          #:default-paths [default-paths #f])
  (define-values (forms root-entry)
    (if default-paths
        (read-program-file path #:default-paths default-paths)
        (read-program-file path)))
  (define mp (expand-program forms))
  (define-values (declared ddiags)
    (declare-rt-program (macro-program-modules mp)
                        (or entry-path root-entry)))
  (ensure-ok! ddiags)
  (unless declared (error 'driver "declare produced no program"))
  (define-values (typed tdiags)
    (compile-rt-declared/optimized declared))
  (ensure-ok! tdiags)
  (unless typed (error 'driver "frontend produced no typed program"))
  (compile-declared-all declared typed))

(define (compile-rt-file/all path #:entry [entry-path #f]
                             #:default-paths [default-paths #f])
  (compile-file-all path #:entry entry-path #:default-paths default-paths))

(define (compile-rt-file/artifact path #:entry [entry-path #f]
                                  #:default-paths [default-paths #f])
  (define-values (_image _iface artifact)
    (compile-file-all path #:entry entry-path #:default-paths default-paths))
  artifact)

(define (compile-rt-file/interface path #:entry [entry-path #f]
                                   #:default-paths [default-paths #f])
  (define-values (_image iface _artifact)
    (compile-file-all path #:entry entry-path #:default-paths default-paths))
  iface)

(define (compile-rt-file path #:entry [entry-path #f]
                         #:default-paths [default-paths #f])
  (define-values (image _iface _artifact)
    (compile-file-all path #:entry entry-path #:default-paths default-paths))
  image)
