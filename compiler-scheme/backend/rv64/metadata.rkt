#lang racket/base

;; Scheme backend metadata descriptors and their rodata representation
;; (design/scheme-gc.md §3/§2.2).
;;
;; Current metadata is deliberately minimal:
;;   - code-desc: calling-convention fields only (no GC hot-path lookup);
;;   - gc-info: live_mask_ptr + slot_count + site_kind + resume_pc;
;;   - live_mask: one bit per frame slot (all scheme frame slots are values);
;;   - type-desc: plain kind + scan window (no version fields).

(provide (struct-out frame-desc)
         frame-desc->datum
         param-slots-label-name
         code-desc-name-label-name
         code-desc-label-name
         type-desc-label-name
         type-desc-name-label-name
         type-desc-table-label
         live-mask-word-count
         scheme-gc-info-label-name
         scheme-live-mask-label-name
         scheme-prompt-barrier-mask-label-name
         scheme-prompt-barrier-info-label-name
         scheme-type-desc-label-name
         scheme-type-desc-name-label-name
         scheme-type-desc-table-label
         scheme-type-desc-entries
         scheme-type-desc->rich-data
         scheme-type-desc-labels)

(require racket/list
         racket/vector
         "../../abi/api.rkt")

(struct frame-desc (size nparams used-slots capacity slot-classes)
  #:transparent)

(define (frame-desc->datum fd)
  (list 'frame-desc
        (list 'size (frame-desc-size fd))
        (list 'nparams (frame-desc-nparams fd))
        (list 'used-slots (frame-desc-used-slots fd))
        (list 'capacity (frame-desc-capacity fd))
        (list 'slot-classes (vector->list (frame-desc-slot-classes fd)))))

(define (param-slots-label-name name) (list 'param_slots name))
(define (code-desc-name-label-name name) (list 'code_desc_name name))
(define (code-desc-label-name name) (list 'code_desc name))

(define (scheme-gc-info-label-name fn-id site)
  (list 'gc_info fn-id site))

(define (scheme-live-mask-label-name fn-id site)
  (list 'live_mask fn-id site))

(define (scheme-prompt-barrier-mask-label-name fn-id site)
  (list 'prompt_barrier_mask fn-id site))

(define (scheme-prompt-barrier-info-label-name fn-id site)
  (list 'prompt_barrier_info fn-id site))

(define (live-mask-word-count slot-count)
  (unless (and (exact-nonnegative-integer? slot-count))
    (raise-argument-error 'live-mask-word-count
                          "nonnegative slot count" slot-count))
  (quotient (+ slot-count 63) 64))

;; ---------------------------------------------------------------------------
;; type-desc descriptors (rodata)

(define (type-desc-label-name name) (list 'type_desc name))
(define (type-desc-name-label-name name) (list 'type_desc_name name))
(define (type-desc-table-label) (list 'type_desc_table))

(define (plist-value xs key)
  (cond
    [(null? xs) #f]
    [(eq? (car xs) key) (cadr xs)]
    [else (plist-value (cddr xs) key)]))

(define (nptr-encode v)
  (case v
    [(dynamic) abi-type-desc-nptr-dynamic]
    [(n-free) abi-type-desc-nptr-nfree]
    [(fields) abi-type-desc-nptr-fields]
    [(explicit) abi-type-desc-nptr-explicit]
    [else v]))

(define (ptr-off-encode v)
  (if (eq? v 'explicit) abi-type-desc-ptr-explicit v))

;; entries: (list type-code kind-code ptr-off n-ptr type-name)
(define (scheme-type-desc-entries)
  (for/list ([d (in-list abi-type-descriptors)])
    (define name (car d))
    (define fields (cdr d))
    (define kind (plist-value fields 'kind))
    (define ptr-off (plist-value fields 'ptr-off))
    (define n-ptr (plist-value fields 'n-ptr))
    (list (abi-type-code name)
          (abi-type-desc-kind-code kind)
          (ptr-off-encode ptr-off)
          (nptr-encode n-ptr)
          name)))

(define scheme-type-desc-label-name type-desc-label-name)
(define scheme-type-desc-name-label-name type-desc-name-label-name)
(define scheme-type-desc-table-label type-desc-table-label)

(define (scheme-type-desc-labels)
  (append
   (append*
    (for/list ([e (in-list (scheme-type-desc-entries))])
      (define name (list-ref e 4))
      (list (scheme-type-desc-name-label-name name)
            (scheme-type-desc-label-name name))))
   (list (scheme-type-desc-table-label))))

(define (scheme-type-desc->rich-data)
  (define entries (scheme-type-desc-entries))
  (append
   (append*
    (for/list ([e (in-list entries)])
      (define-values (code kind ptr-off n-ptr name)
        (apply values e))
      (list
       (list 'align 8)
       (cons 'label (scheme-type-desc-name-label-name name))
       (list 'utf-stringz (symbol->string name))
       (list 'align 8)
       (cons 'label (scheme-type-desc-label-name name))
       (list 'b64 code)
       (list 'b64 kind)
       (list 'b64 ptr-off)
       (list 'b64 n-ptr)
       (list 'b64 (scheme-type-desc-name-label-name name))
       (list 'b64 0)             ; layout_ptr: null unless object_layout supplied
       (list 'b64 0))))          ; reserved
   (list
    (list 'align 8)
    (cons 'label (scheme-type-desc-table-label))
    (list 'b64 (length entries)))
   (for/list ([e (in-list entries)])
     (list 'b64 (scheme-type-desc-label-name (list-ref e 4))))))
