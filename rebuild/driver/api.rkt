#lang racket/base

;; Compatibility query helpers over a compile session/store.
;;
;; New code stores typed records; these helpers locate the program/world/image
;; entities in a session's CompileStore and return the new core/artifact records
;; rather than legacy tagged-list values.

(provide compilation?
         compilation-store
         current-store
         session-store
         session-diagnostics
         compilation-source
         compilation-module-path
         compilation-entry-function
         compilation-core-module
         compilation-program-core-index
         compilation-final-module
         compilation-asm
         compilation-image
         compilation-world-artifact
         compilation-image-plan
         compilation->datum
         program-id-of-session
         world-id-of-session
         image-id-of-session
         write-image!
         default-output-path)

(require racket/list
         racket/path
         racket/string
         (prefix-in ci: "../core/info/api.rkt")
         (prefix-in ca: "../core/artifact.rkt")
         (prefix-in cm: "../core/module.rkt")
         (prefix-in cir: "../core/ir.rkt")
         (prefix-in oimage: "../compat/compiler/core/image.rkt")
         "session.rkt")

(define default-output-path
  (case-lambda
    [(input-path) (path-replace-extension input-path (string->path ".bin"))]))

(define (compilation? x)
  (compile-session? x))

(define (->store x)
  (cond
    [(compile-session? x) (session-store x)]
    [(ci:compile-store? x) x]
    [else (error 'compilation "expected a compile-session or compile-store, got ~s" x)]))

(define (compilation-store x) (->store x))
(define (current-store x) (->store x))

(define (sorted-store-keys store)
  (sort (ci:store-all-keys store)
        string<?
        #:key (lambda (k)
                (format "~s ~s"
                        (ci:info-key-facet k)
                        (ci:entity-id->datum (ci:info-key-entity k))))))

(define (find-entity store facet)
  (for/first ([k (in-list (sorted-store-keys store))]
              #:when (eq? (ci:info-key-facet k) facet))
    (ci:info-key-entity k)))

(define (program-id-of-session x)
  (find-entity (->store x) 'program/core-index))

(define (world-id-of-session x)
  (or (find-entity (->store x) 'world/artifact)
      (find-entity (->store x) 'world/sections)))

(define (image-id-of-session x)
  (find-entity (->store x) 'image))

(define (entity-facet-value x entity facet)
  (define store (->store x))
  (and entity (ci:store-get store entity facet)))

(define (compilation-program-core-index x)
  (entity-facet-value x (program-id-of-session x) 'program/core-index))

(define (compilation-core-module x)
  ;; New typed program core index is the program-level core module description.
  (compilation-program-core-index x))

(define (compilation-world-artifact x)
  (entity-facet-value x (world-id-of-session x) 'world/artifact))

(define (compilation-image-plan x)
  (entity-facet-value x (image-id-of-session x) 'image/plan))

(define (compilation-image x)
  (entity-facet-value x (image-id-of-session x) 'image))

(define (compilation-final-module x)
  (define store (->store x))
  (define pid (program-id-of-session x))
  (define final-index (and pid (ci:store-get store pid 'program/final-index)))
  (for/list ([fid (in-list (or final-index '()))])
    (ci:store-get store fid 'function/final)))

(define (compilation-asm x)
  (define store (->store x))
  (define pid (program-id-of-session x))
  (and pid (ci:store-get store pid 'program/asm)))

(define (compilation-source x)
  (define store (->store x))
  (define units
    (for/list ([k (in-list (sorted-store-keys store))]
               #:when (eq? (ci:info-key-facet k) 'source/unit))
      (ci:store-get store (ci:info-key-entity k) 'source/unit)))
  (define pci (compilation-program-core-index x))
  (define entry-mid
    (and pci
         (let ([mids (cm:program-core-index-module-ids pci)]
               [pid (cm:program-core-index-program-id pci)])
           (and (pair? mids)
                (or (and pid
                         (let ([key (ci:program-id-key pid)])
                           (findf (lambda (mid)
                                    (equal? (ci:module-id-path mid) key))
                                  mids)))
                    (car mids))))))
  (define header (and entry-mid (ci:store-get store entry-mid 'module/header)))
  (define sid (and header (cm:module-header-source-id header)))
  (define su (and sid (ci:store-get store sid 'source/unit)))
  (cond
    [su (ci:source-unit-text su)]
    [(pair? units) (ci:source-unit-text (car units))]
    [else #f]))

(define (compilation-module-path x)
  (define pci (compilation-program-core-index x))
  (and pci
       (let ([pid (cm:program-core-index-program-id pci)])
         (and pid (ci:program-id-key pid)))))

(define (compilation-entry-function x)
  (define store (->store x))
  (define pci (compilation-program-core-index x))
  (and pci
       (let ([entry-label (cm:program-core-index-entry-label pci)])
         (and entry-label
              (for/first ([fid (in-list (cm:program-core-index-function-ids pci))]
                          #:when
                          (let ([f (ci:store-get store fid 'function/final)])
                            (and f
                                 (equal? (ci:label->chain (cir:core-function-label f))
                                         (ci:label->chain entry-label)))))
                (ci:store-get store fid 'function/final))))))

(define (compilation->datum x)
  (define store (->store x))
  (define pid (program-id-of-session x))
  (define wid (world-id-of-session x))
  (define iid (image-id-of-session x))
  (list 'compilation
        (list 'source (compilation-source x))
        (list 'program-id (and pid (ci:entity-id->datum pid)))
        (list 'world-id (and wid (ci:entity-id->datum wid)))
        (list 'image-id (and iid (ci:entity-id->datum iid)))
        (list 'core (and pid
                         (ci:store-get store pid 'program/core-index)))
        (list 'final-count (length (compilation-final-module x)))
        (list 'image-plan (and iid (ci:store-get store iid 'image/plan)))
        (list 'image (and iid (ci:store-get store iid 'image)))))

(define (write-image! image path)
  (unless (ca:image? image)
    (error 'write-image! "expected a core artifact image, got ~s" image))
  (call-with-output-file path
    #:exists 'replace
    (lambda (out)
      (write-bytes (ca:image-bytes image) out))))
