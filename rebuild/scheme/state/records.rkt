#lang racket/base

(require racket/list)

;; Typed records for Layer S3 (scheme state / boundary / layout facade).
;;
;; These records are the new boundary contract.  They never store legacy
;; compat tagged-list envelopes: conversion to/from compat manifests, metadata
;; descriptors, etc. lives in `api.rkt`.  All lists that represent layout
;; tables are kept in deterministic order by the constructors in `api.rkt` /
;; `views.rkt`.

(provide (struct-out scheme-layout-block)
         (struct-out scheme-layout-table)
         (struct-out scheme-abi-layout)
         (struct-out scheme-boundary-entry)
         (struct-out scheme-boundary-manifest)
         (struct-out scheme-runtime-helper-entry)
         (struct-out scheme-function-meta)
         (struct-out scheme-live-map-desc)
         (struct-out scheme-code-desc)
         (struct-out scheme-case-entry)
         (struct-out scheme-case-desc)
         (struct-out scheme-global-roots)
         (struct-out scheme-app-args-table)
         (struct-out scheme-world-boot-desc)
         ;; layout lookup helpers
         scheme-layout-block-offset
         scheme-layout-table-constant
         scheme-layout-table-block
         scheme-layout-table-block-offset
         scheme-abi-layout-constant
         scheme-abi-layout-block
         scheme-abi-layout-block-offset
         ;; boundary / helper helpers
         scheme-boundary-entry-leaf?
         scheme-boundary-entry-may-gc?
         scheme-boundary-manifest-find
         scheme-runtime-helper-entry->boundary-entry
         scheme-boundary-entry->runtime-helper-entry
         ;; function metadata helpers
         scheme-function-meta-arity-info
         scheme-function-meta-case-clause
         ;; case descriptor helpers
         scheme-case-desc-entry-count)

;; ---------------------------------------------------------------------------
;; layout tables / frozen raw blocks

;; One raw block layout: NAME, SIZE (bytes), and a deterministic association
;; list of symbolic field-name -> byte-offset.
(struct scheme-layout-block (name size offsets) #:transparent)

;; Full compiler-side layout snapshot derived from the compat single source:
;; all layout constants, the value-ABI and state-ABI projections, and the
;; declared raw blocks.
(struct scheme-layout-table
  (layout-constants      ; sorted alist symbol -> exact integer
   value-abi-constants   ; sorted alist symbol -> exact integer
   state-abi-constants   ; sorted alist symbol -> exact integer
   blocks)               ; listof scheme-layout-block (deterministic order)
  #:transparent)

;; Stable world-facing ABI layout facade.  Contains the full layout table plus
;; convenience projections (type codes, frozen rt-owned blocks, sizes).
(struct scheme-abi-layout
  (layout-table          ; scheme-layout-table
   value-abi-constants   ; sorted alist
   state-abi-constants   ; sorted alist
   layout-constants      ; sorted alist
   type-codes            ; sorted alist of canonical object type codes
   blocks                ; listof scheme-layout-block
   frozen-blocks         ; listof scheme-layout-block (rt-owned frozen blocks)
   rt-context-size
   rt-init-desc-size
   rt-stack-size
   rt-arena-size)
  #:transparent)

(define (assoc-ref alist key [default #f])
  (define p (assq key alist))
  (if p (cdr p) default))

(define (scheme-layout-block-offset b key [default #f])
  (assoc-ref (scheme-layout-block-offsets b) key default))

(define (scheme-layout-table-constant t key [default #f])
  (assoc-ref (scheme-layout-table-layout-constants t) key default))

(define (scheme-layout-table-block t name)
  (findf (lambda (b) (eq? (scheme-layout-block-name b) name))
         (scheme-layout-table-blocks t)))

(define (scheme-layout-table-block-offset t block-name key [default #f])
  (define b (scheme-layout-table-block t block-name))
  (and b (scheme-layout-block-offset b key default)))

(define (scheme-abi-layout-constant l key [default #f])
  (assoc-ref (scheme-abi-layout-layout-constants l) key default))

(define (scheme-abi-layout-block l name)
  (or (findf (lambda (b) (eq? (scheme-layout-block-name b) name))
             (scheme-abi-layout-blocks l))
      (findf (lambda (b) (eq? (scheme-layout-block-name b) name))
             (scheme-abi-layout-frozen-blocks l))))

(define (scheme-abi-layout-block-offset l block-name key [default #f])
  (define b (scheme-abi-layout-block l block-name))
  (and b (scheme-layout-block-offset b key default)))

;; ---------------------------------------------------------------------------
;; L2 boundary manifest / runtime helper manifest

;; symbol   : link-label chain (list of symbols/strings/exact integers) or a
;;            plain symbol accepted by the conversion layer
;; args     : listof conversion symbols (raw addr fixnum boolean)
;; ret      : conversion symbol (raw addr fixnum boolean void)
;; state-param : #f | exact-nonnegative-integer (rt parameter index)
;; flags    : '(leaf) | '(may-gc?)
(struct scheme-boundary-entry
  (symbol args ret state-param flags)
  #:transparent)

(struct scheme-boundary-manifest (link-abi entries) #:transparent)

;; Runtime helper manifest row.  Same field shape as a boundary entry but a
;; distinct nominal type so helper-manifest facets do not masquerade as
;; external import manifests.
(struct scheme-runtime-helper-entry
  (symbol args ret state-param flags)
  #:transparent)

(define (scheme-boundary-entry-leaf? e)
  (equal? (if (scheme-runtime-helper-entry? e)
              (scheme-runtime-helper-entry-flags e)
              (scheme-boundary-entry-flags e))
          '(leaf)))

(define (scheme-boundary-entry-may-gc? e)
  (equal? (if (scheme-runtime-helper-entry? e)
              (scheme-runtime-helper-entry-flags e)
              (scheme-boundary-entry-flags e))
          '(may-gc?)))

(define (label-chain-equal? a b)
  (define (chain x)
    (cond
      [(list? x) (append* (map chain x))]
      [else (list x)]))
  (equal? (chain a) (chain b)))

(define (scheme-boundary-manifest-find manifest symbol)
  (define entries
    (cond
      [(scheme-boundary-manifest? manifest)
       (scheme-boundary-manifest-entries manifest)]
      [(list? manifest) manifest]
      [else '()]))
  (findf (lambda (e)
           (define esym
             (cond
               [(scheme-boundary-entry? e) (scheme-boundary-entry-symbol e)]
               [(scheme-runtime-helper-entry? e)
                (scheme-runtime-helper-entry-symbol e)]
               [else #f]))
           (and esym (label-chain-equal? esym symbol)))
         entries))

(define (scheme-runtime-helper-entry->boundary-entry e)
  (if (scheme-runtime-helper-entry? e)
      (scheme-boundary-entry (scheme-runtime-helper-entry-symbol e)
                             (scheme-runtime-helper-entry-args e)
                             (scheme-runtime-helper-entry-ret e)
                             (scheme-runtime-helper-entry-state-param e)
                             (scheme-runtime-helper-entry-flags e))
      e))

(define (scheme-boundary-entry->runtime-helper-entry e)
  (if (scheme-boundary-entry? e)
      (scheme-runtime-helper-entry (scheme-boundary-entry-symbol e)
                                   (scheme-boundary-entry-args e)
                                   (scheme-boundary-entry-ret e)
                                   (scheme-boundary-entry-state-param e)
                                   (scheme-boundary-entry-flags e))
      e))

;; ---------------------------------------------------------------------------
;; scheme function metadata / GC metadata descriptors

;; Typed form of compat `(scheme (n-param n) (n-env m) (flags ...))`.
;; `flags` is the printable metadata flag list (arity/case-lambda info).
(struct scheme-function-meta (n-param n-env flags) #:transparent)

(define (scheme-function-meta-arity-info m)
  (define flags (scheme-function-meta-flags m))
  (define a (and (list? flags) (assq 'arity flags)))
  (if a
      (list (if (eq? (cadr a) 'rest) 1 0) (caddr a))
      (list 0 (scheme-function-meta-n-param m))))

(define (scheme-function-meta-case-clause m)
  (define flags (scheme-function-meta-flags m))
  (define e (and (list? flags) (assq 'case-lambda flags)))
  (and e (cdr e)))

;; Typed GC live-map descriptor.  The legacy bitset `(bits n words)` is stored
;; as separate `mask-n` / `mask-words` fields so no compat tagged-list remains
;; inside the record.
(struct scheme-live-map-desc
  (frame-size       ; exact integer bytes
   frame-layout     ; label chain
   slots            ; slot count
   mask-n           ; bitset width (slot count)
   mask-words       ; listof exact integers (32-bit words)
   live-slots       ; listof slot ids (only scannable value/ptr slots)
   point            ; label chain
   kind)            ; safepoint | return-point
  #:transparent)

;; Typed code descriptor.  `live-maps` is a deterministic list of
;; `(point-label live-map-label)` pairs (plain two-element lists).
(struct scheme-code-desc
  (entry            ; function label chain
   name             ; symbol/string
   frame-size
   frame-layout-label
   n-param
   n-env
   arity-flags
   required-arity
   live-maps        ; listof (list point-label live-map-label)
   flags)
  #:transparent)

(struct scheme-case-entry
  (min-arity
   flags            ; 'fixed | 'rest
   desc-label)      ; clause code-desc label chain
  #:transparent)

(struct scheme-case-desc
  (owner            ; owning case-closure label chain
   desc-label       ; case-desc label chain
   entries)         ; listof scheme-case-entry (source order)
  #:transparent)

(define (scheme-case-desc-entry-count cd)
  (length (scheme-case-desc-entries cd)))

;; ---------------------------------------------------------------------------
;; roots / app args / world boot

;; Deterministic ordered module global root labels (scheme value globals only).
(struct scheme-global-roots (labels) #:transparent)

;; Per-call-site dynamic app argument table descriptor.
(struct scheme-app-args-table
  (label            ; app-args table label chain
   offsets)         ; listof caller-SFP-relative slot offsets
  #:transparent)

;; Scheme world boot/init-descriptor policy description.  Sizes come from the
;; compat boot section definitions / shared rt ABI, not restated magic numbers.
(struct scheme-world-boot-desc
  (entry-world
   entry-label
   boot-label
   halt-label
   underflow-label
   expected
   stack-arena-size
   snapshot-arena-size
   semispace-size
   rt-stack-size
   rt-arena-size
   world-context-size
   init-desc-size)
  #:transparent)
