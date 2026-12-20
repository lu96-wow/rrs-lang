#lang racket/base

;; L3 boot/image composition contract.
;;
;; An image plan is a printable plan over validated L1 world artifacts:
;; it selects boot/entry code exports, the frozen init-desc/world-context data
;; exports, and the exact physical section order.  It does not know L2 boundary
;; conversions/GC flags or scheme control state.
;;
;; Canonical shape:
;;
;;   (image-plan
;;     (link-abi 1)
;;     (worlds (rt scheme))
;;     (boot (ref rt boot))
;;     (entry (ref scheme (scheme main)))
;;     (init-desc (ref rt init-desc))
;;     (context (ref rt world-context))
;;     (section-order ((rt boot) (scheme scheme-text) ...)))
;;
;; A `ref` is:
;;   (ref (world <symbol>) (symbol <link-label>))

(provide IMAGE-PLAN-VERSION
         image-plan-version
         image-ref? make-image-ref
         image-ref-world image-ref-symbol
         image-plan? make-image-plan
         image-plan-link-abi image-plan-worlds
         image-plan-boot image-plan-entry
         image-plan-init-desc image-plan-context
         image-plan-section-order
         validate-image-plan
         validate-image-plan-against-artifacts
         compose-image)

(require racket/list
         "../common/sexp.rkt"
         "asm.rkt"
         "image.rkt"
         "link-contract.rkt"
         "world.rkt"
         "linker.rkt"
         "rt-abi.rkt")

(define IMAGE-PLAN-VERSION 1)
(define (image-plan-version) IMAGE-PLAN-VERSION)

(define init-desc-align 8)
(define context-align 16)

;; ---------------------------------------------------------------------------
;; image refs

(define (image-ref? x)
  (and (tagged-list? x 'ref)
       (keyed-record? x 'ref)))
(define (make-image-ref world symbol)
  (list 'ref
        (list 'world world)
        (list 'symbol symbol)))
(define (image-ref-world r) (tagged-field r 'world))
(define (image-ref-symbol r) (tagged-field r 'symbol))

;; ---------------------------------------------------------------------------
;; image plan

(define (image-plan? x)
  (and (tagged-list? x 'image-plan)
       (keyed-record? x 'image-plan)))
(define (make-image-plan worlds boot entry init-desc context section-order)
  (list 'image-plan
        (list 'link-abi IMAGE-PLAN-VERSION)
        (list 'worlds worlds)
        (list 'boot boot)
        (list 'entry entry)
        (list 'init-desc init-desc)
        (list 'context context)
        (list 'section-order section-order)))
(define (image-plan-link-abi p) (tagged-field p 'link-abi))
(define (image-plan-worlds p) (tagged-field p 'worlds))
(define (image-plan-boot p) (tagged-field p 'boot))
(define (image-plan-entry p) (tagged-field p 'entry))
(define (image-plan-init-desc p) (tagged-field p 'init-desc))
(define (image-plan-context p) (tagged-field p 'context))
(define (image-plan-section-order p) (tagged-field p 'section-order))

(define (validate-image-ref who r)
  (unless (image-ref? r)
    (raise-arguments-error who "not an image ref" "ref" r))
  (unless (equal? (field-keys r) '(world symbol))
    (raise-arguments-error who "ref fields must be world/symbol in order"
                           "ref" r))
  (unless (symbol? (image-ref-world r))
    (raise-arguments-error who "ref world must be a symbol" "ref" r))
  (unless (link-label? (image-ref-symbol r))
    (raise-arguments-error who "ref symbol must be a link label" "ref" r))
  r)

(define (validate-image-plan p)
  (unless (image-plan? p)
    (raise-arguments-error 'image-plan "not an image-plan" "plan" p))
  (unless (equal? (field-keys p)
                  '(link-abi worlds boot entry init-desc context section-order))
    (raise-arguments-error 'image-plan
                           "image-plan fields must be link-abi/worlds/boot/entry/init-desc/context/section-order in order"
                           "plan" p))
  (unless (= (image-plan-link-abi p) IMAGE-PLAN-VERSION)
    (raise-arguments-error 'image-plan "unsupported image-plan link-abi"
                           "link-abi" (image-plan-link-abi p)))
  (define worlds (image-plan-worlds p))
  (unless (and (list? worlds) (pair? worlds) (andmap symbol? worlds))
    (raise-arguments-error 'image-plan
                           "worlds must be a nonempty list of symbols"
                           "plan" p))
  (unless (= (length worlds) (length (remove-duplicates worlds)))
    (raise-arguments-error 'image-plan "duplicate world labels"
                           "worlds" worlds))
  (for ([r (in-list (list (image-plan-boot p)
                          (image-plan-entry p)
                          (image-plan-init-desc p)
                          (image-plan-context p)))])
    (validate-image-ref 'image-plan r)
    (unless (memq (image-ref-world r) worlds)
      (raise-arguments-error 'image-plan
                             "ref world is not listed in worlds"
                             "ref" r)))
  (define order (image-plan-section-order p))
  (unless (list? order)
    (raise-arguments-error 'image-plan
                           "section-order must be a list" "plan" p))
  (for ([entry (in-list order)])
    (unless (and (list? entry) (= 2 (length entry))
                 (symbol? (car entry)) (symbol? (cadr entry)))
      (raise-arguments-error 'image-plan
                             "section-order entries must be (world section-name)"
                             "entry" entry))
    (unless (memq (car entry) worlds)
      (raise-arguments-error 'image-plan
                             "section-order refers to unknown world"
                             "entry" entry)))
  (unless (= (length order) (length (remove-duplicates order)))
    (raise-arguments-error 'image-plan "duplicate section-order entry"
                           "section-order" order))
  p)

;; ---------------------------------------------------------------------------
;; validation against concrete world artifacts

(define (chain-key label) (format "~s" (link-label->chain label)))

(define (section-label-chains s)
  (for/list ([it (in-list (section-items s))] #:when (asm-label? it))
    (link-label->chain (asm-label-name it))))

(define (validate-image-plan-against-artifacts p artifacts)
  (validate-image-plan p)
  (unless (list? artifacts)
    (raise-arguments-error 'image-plan
                           "artifacts must be a list" "artifacts" artifacts))
  (for ([a (in-list artifacts)])
    (validate-world-artifact a))
  (define worlds (image-plan-worlds p))
  (define artifact-worlds (map world-artifact-world artifacts))
  (unless (= (length artifact-worlds) (length (remove-duplicates artifact-worlds)))
    (raise-arguments-error 'image-plan
                           "duplicate artifact world label"
                           "worlds" artifact-worlds))
  (unless (and (= (length worlds) (length artifact-worlds))
               (andmap (lambda (w) (memq w artifact-worlds)) worlds))
    (raise-arguments-error 'image-plan
                           "plan worlds must match artifact worlds exactly"
                           "plan-worlds" worlds
                           "artifact-worlds" artifact-worlds))
  ;; Global export table: key -> (world export).
  (define export-table (make-hash))
  (for ([a (in-list artifacts)])
    (for ([e (in-list (world-artifact-exports a))])
      (define key (chain-key (export-symbol e)))
      (when (hash-has-key? export-table key)
        (raise-arguments-error 'image-plan
                               "duplicate exported symbol across artifacts"
                               "symbol" (export-symbol e)))
      (hash-set! export-table key (list (world-artifact-world a) e))))
  (define (resolve-ref r expected-kind what)
    (define key (chain-key (image-ref-symbol r)))
    (define hit (hash-ref export-table key #f))
    (unless hit
      (raise-arguments-error 'image-plan
                             "image-plan reference has no L1 export"
                             "role" what
                             "ref" r))
    (define target-world (car hit))
    (define export (cadr hit))
    (unless (equal? target-world (image-ref-world r))
      (raise-arguments-error 'image-plan
                             "image-plan ref world does not match export world"
                             "role" what
                             "ref" r
                             "export-world" target-world))
    (unless (eq? (export-kind export) expected-kind)
      (raise-arguments-error 'image-plan
                             "image-plan ref has wrong L1 export kind"
                             "role" what
                             "ref" r
                             "expected" expected-kind
                             "actual" (export-kind export)))
    export)
  ;; boot / entry are code exports
  (resolve-ref (image-plan-boot p) 'code 'boot)
  (resolve-ref (image-plan-entry p) 'code 'entry)
  ;; init-desc / context are frozen data blocks
  (define init-export (resolve-ref (image-plan-init-desc p) 'data 'init-desc))
  (unless (= (export-size init-export) rt-init-desc-size)
    (raise-arguments-error 'image-plan
                           "init-desc export size does not match frozen layout"
                           "expected" rt-init-desc-size
                           "actual" (export-size init-export)))
  (unless (= (export-align init-export) init-desc-align)
    (raise-arguments-error 'image-plan
                           "init-desc export align does not match frozen layout"
                           "expected" init-desc-align
                           "actual" (export-align init-export)))
  (define context-export (resolve-ref (image-plan-context p) 'data 'context))
  (unless (= (export-size context-export) rt-context-size)
    (raise-arguments-error 'image-plan
                           "world-context export size does not match frozen layout"
                           "expected" rt-context-size
                           "actual" (export-size context-export)))
  (unless (= (export-align context-export) context-align)
    (raise-arguments-error 'image-plan
                           "world-context export align does not match frozen layout"
                           "expected" context-align
                           "actual" (export-align context-export)))
  ;; Section table: plan order must partition all artifact sections exactly.
  (define all-sections
    (append*
     (for/list ([a (in-list artifacts)])
       (for/list ([s (in-list (world-artifact-sections a))])
         (list (world-artifact-world a) s)))))
  (define section-table (make-hash))
  (for ([ws (in-list all-sections)])
    (define key (list (car ws) (section-name (cadr ws))))
    (when (hash-has-key? section-table key)
      (raise-arguments-error 'image-plan "duplicate artifact section reference"
                             "section" key))
    (hash-set! section-table key (cadr ws)))
  (define order (image-plan-section-order p))
  (define order-keys
    (map (lambda (e) (list (car e) (cadr e))) order))
  (for ([key (in-list order-keys)])
    (unless (hash-has-key? section-table key)
      (raise-arguments-error 'image-plan
                             "section-order refers to unknown section"
                             "section" key)))
  (unless (= (length order-keys) (length (hash-keys section-table)))
    (raise-arguments-error 'image-plan
                           "section-order must list every artifact section exactly once"
                           "order" order-keys))
  ;; First section is the boot code section; all code precedes data/hole.
  (define first-key (car order-keys))
  (define first-section (hash-ref section-table first-key))
  (unless (eq? (section-kind first-section) 'code)
    (raise-arguments-error 'image-plan
                           "boot section must be a code section"
                           "section" first-key))
  (unless (eq? (car first-key) (image-ref-world (image-plan-boot p)))
    (raise-arguments-error 'image-plan
                           "boot section must belong to the boot ref world"
                           "boot" (image-plan-boot p)
                           "section" first-key))
  ;; boot ref symbol must be defined in the boot section (its first label).
  (define boot-chain (link-label->chain (image-ref-symbol (image-plan-boot p))))
  (define first-label-chain
    (let ([items (section-items first-section)])
      (and (pair? items)
           (asm-label? (car items))
           (link-label->chain (asm-label-name (car items))))))
  (unless (and first-label-chain (equal? first-label-chain boot-chain))
    (raise-arguments-error 'image-plan
                           "boot section must start with the boot export label"
                           "boot" (image-plan-boot p)
                           "section" first-key))
  (define seen-data? #f)
  (for ([key (in-list order-keys)])
    (define s (hash-ref section-table key))
    (case (section-kind s)
      [(code)
       (when seen-data?
         (raise-arguments-error 'image-plan
                                "code section must precede data/hole sections"
                                "section" key))]
      [(data hole) (set! seen-data? #t)]))
  p)

;; ---------------------------------------------------------------------------
;; composition

(define (image-has-symbol? image label)
  (and (assoc (link-label->chain label) (image-symbols image)) #t))

(define (compose-image artifacts plan
                       #:base [base default-image-base])
  (validate-image-plan-against-artifacts plan artifacts)
  (validate-world-links artifacts)
  (define materialized (map materialize-artifact-anchors artifacts))
  (define by-world-section (make-hash))
  (for ([a (in-list materialized)])
    (define w (world-artifact-world a))
    (for ([s (in-list (world-artifact-sections a))])
      (hash-set! by-world-section (list w (section-name s)) s)))
  (define ordered-sections
    (for/list ([entry (in-list (image-plan-section-order plan))])
      (define key (list (car entry) (cadr entry)))
      (hash-ref by-world-section key
                (lambda ()
                  (raise-arguments-error 'image-plan
                                         "missing materialized section"
                                         "section" key)))))
  (define boot-label (image-ref-symbol (image-plan-boot plan)))
  (define image
    (link-sections ordered-sections
                   #:base base
                   #:entry-label boot-label))
  ;; The composed image must expose the plan's four anchors.
  (for ([r (in-list (list (image-plan-boot plan)
                          (image-plan-entry plan)
                          (image-plan-init-desc plan)
                          (image-plan-context plan)))])
    (unless (image-has-symbol? image (image-ref-symbol r))
      (raise-arguments-error 'image-plan
                             "composed image is missing plan symbol"
                             "ref" r)))
  image)
