#lang racket/base

;; Lowering for control/continuation-object primitives:
;; prompt tags, prompt chain, marks, and dynamic-wind normal paths.
;;
;; Full capture/resume/abort semantics remain a later stage; these primitives
;; currently construct the GC-scanned control objects and maintain the module
;; global chains used by normal paths.

(provide lower-control-prim!)

(require racket/list
         "../../../core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../errors.rkt"
         "state.rkt")

;; arg-slots are already evaluated left-to-right by the caller.
(define (lower-control-prim! st name arg-slots src)
  (define (need n)
    (unless (= (length arg-slots) n)
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a arguments" name n)
                   name src)))
  (case name
    [(make-continuation-prompt-tag)
     (need 0)
     (define old-id (new-vreg! st val-type 'value "prompt-tag"))
     (emit! st 'global-get #f (core-v old-id) (core-g control-next-tag-label))
     (define next-id (new-vreg! st val-type 'value "next-prompt-tag"))
     (emit! st 'binop #f 'add (core-v next-id) (core-v old-id) (core-i 8))
     (emit-control-global-set! st control-next-tag-label (core-v next-id))
     (core-v old-id)]
    [(default-continuation-prompt-tag)
     (need 0)
     (core-i (scheme-tag-fixnum 0))]
    [(call-with-continuation-prompt)
     (need 3)
     (define proc-slot (car arg-slots))
     (define tag-slot (cadr arg-slots))
     (define handler-slot (caddr arg-slots))
     (define parent-v (emit-control-global-get! st control-prompt-chain-label
                                                "prompt-parent"))
     (define winders-v (emit-control-global-get! st control-winders-label
                                                 "prompt-winders"))
     (define marks-v (emit-control-global-get! st control-marks-label
                                               "prompt-marks"))
     (define ptr (emit-alloc-object! st prompt-size type-prompt 0))
     (emit-store-field! st val-type ptr prompt-tag-off (core-s tag-slot))
     (emit-store-field! st val-type ptr prompt-handler-off
                        (core-s handler-slot))
     (emit-store-field! st val-type ptr prompt-parent-off parent-v)
     (emit-store-field! st val-type ptr prompt-winders-off winders-v)
     (emit-store-field! st val-type ptr prompt-marks-off marks-v)
     (define seg-v (emit-state-vreg! st 'seg "prompt-seg"))
     (define sfp-v (emit-state-vreg! st 'sfp-off "prompt-sfp-off"))
     (emit-store-field! st raw-type ptr prompt-seg-off seg-v)
     (emit-store-field! st raw-type ptr prompt-sfp-off sfp-v)
     (emit-store-field! st raw-type ptr prompt-resume-off (core-i 0))
     (emit-store-field! st raw-type ptr prompt-flags-off (core-i 0))
     (define prompt-slot (new-temp-slot! st 'prompt-obj))
     (store-slot! st prompt-slot ptr)
     (emit-control-global-set! st control-prompt-chain-label ptr)
     (define result-slot (emit-app-slots! st proc-slot '() "prompt-result"))
     ;; Normal return: pop this prompt and deliver proc's value.
     (define obj-v (load-slot! st prompt-slot val-type 'value "prompt-obj"))
     (define parent-out (new-vreg! st val-type 'value "prompt-parent-out"))
     (emit! st 'load #f val-type (core-v parent-out) obj-v
            (core-i prompt-parent-off))
     (emit-control-global-set! st control-prompt-chain-label
                               (core-v parent-out))
     (core-s result-slot)]
    [(continuation-prompt-available?)
     (need 1)
     (define tag-slot (car arg-slots))
     (define result-slot (new-temp-slot! st 'prompt-available))
     (define cur-slot (new-temp-slot! st 'prompt-cur))
     (define loop-label (fresh-block-label! st))
     (define body-label (fresh-block-label! st))
     (define match-label (fresh-block-label! st))
     (define next-label (fresh-block-label! st))
     (define done-label (fresh-block-label! st))
     (store-slot! st result-slot (core-i scheme-imm-false))
     (define chain-v (emit-control-global-get! st control-prompt-chain-label
                                               "prompt-chain"))
     (store-slot! st cur-slot chain-v)
     (emit-term! st 'jump #f loop-label)
     (start-block! st loop-label)
     (define cur-v (load-slot! st cur-slot val-type 'value "prompt-cur"))
     (define live-flag (new-vreg! st raw-type 'raw "prompt-live"))
     (emit! st 'cmp #f 'ne (core-v live-flag) cur-v
            (core-i scheme-imm-false))
     (emit-term! st 'brnz #f (core-v live-flag) body-label done-label)
     (start-block! st body-label)
     (define cur-b (load-slot! st cur-slot val-type 'value "prompt-cur"))
     (define tag-field (new-vreg! st val-type 'value "prompt-tag"))
     (emit! st 'load #f val-type (core-v tag-field) cur-b
            (core-i prompt-tag-off))
     (define tag-v (load-slot! st tag-slot val-type 'value "prompt-tag-query"))
     (define eq-flag (new-vreg! st raw-type 'raw "prompt-tag-eq"))
     (emit! st 'cmp #f 'eq (core-v eq-flag)
            (core-v tag-field) tag-v)
     (emit-term! st 'brnz #f (core-v eq-flag) match-label next-label)
     (start-block! st match-label)
     (store-slot! st result-slot (core-i scheme-imm-true))
     (emit-term! st 'jump #f done-label)
     (start-block! st next-label)
     (define cur-n (load-slot! st cur-slot val-type 'value "prompt-cur"))
     (define parent-field (new-vreg! st val-type 'value "prompt-parent"))
     (emit! st 'load #f val-type (core-v parent-field) cur-n
            (core-i prompt-parent-off))
     (store-slot! st cur-slot (core-v parent-field))
     (emit-term! st 'jump #f loop-label)
     (start-block! st done-label)
     (core-s result-slot)]
    [(%with-continuation-mark)
     (need 3)
     (define key-slot (car arg-slots))
     (define val-slot (cadr arg-slots))
     (define thunk-slot (caddr arg-slots))
     (define parent-v (emit-control-global-get! st control-marks-label
                                                "mark-parent"))
     (define ptr (emit-alloc-object! st mark-size type-mark 0))
     (emit-store-field! st val-type ptr mark-key-off (core-s key-slot))
     (emit-store-field! st val-type ptr mark-val-off (core-s val-slot))
     (emit-store-field! st val-type ptr mark-parent-off parent-v)
     (define mark-slot (new-temp-slot! st 'mark-obj))
     (store-slot! st mark-slot ptr)
     (emit-control-global-set! st control-marks-label ptr)
     (define result-slot (emit-app-slots! st thunk-slot '() "mark-result"))
     (define obj-v (load-slot! st mark-slot val-type 'value "mark-obj"))
     (define parent-out (new-vreg! st val-type 'value "mark-parent-out"))
     (emit! st 'load #f val-type (core-v parent-out) obj-v
            (core-i mark-parent-off))
     (emit-control-global-set! st control-marks-label (core-v parent-out))
     (core-s result-slot)]
    [(continuation-mark-set-first)
     (need 2)
     (define key-slot (car arg-slots))
     (define default-slot (cadr arg-slots))
     (define result-slot (new-temp-slot! st 'mark-result))
     (define cur-slot (new-temp-slot! st 'mark-cur))
     (define loop-label (fresh-block-label! st))
     (define body-label (fresh-block-label! st))
     (define match-label (fresh-block-label! st))
     (define next-label (fresh-block-label! st))
     (define done-label (fresh-block-label! st))
     (store-slot! st result-slot (core-s default-slot))
     (define chain-v (emit-control-global-get! st control-marks-label "marks"))
     (store-slot! st cur-slot chain-v)
     (emit-term! st 'jump #f loop-label)
     (start-block! st loop-label)
     (define cur-v (load-slot! st cur-slot val-type 'value "mark-cur"))
     (define live-flag (new-vreg! st raw-type 'raw "mark-live"))
     (emit! st 'cmp #f 'ne (core-v live-flag) cur-v
            (core-i scheme-imm-false))
     (emit-term! st 'brnz #f (core-v live-flag) body-label done-label)
     (start-block! st body-label)
     (define cur-b (load-slot! st cur-slot val-type 'value "mark-cur"))
     (define key-field (new-vreg! st val-type 'value "mark-key"))
     (emit! st 'load #f val-type (core-v key-field) cur-b
            (core-i mark-key-off))
     (define key-v (load-slot! st key-slot val-type 'value "mark-key-query"))
     (define eq-flag (new-vreg! st raw-type 'raw "mark-key-eq"))
     (emit! st 'cmp #f 'eq (core-v eq-flag)
            (core-v key-field) key-v)
     (emit-term! st 'brnz #f (core-v eq-flag) match-label next-label)
     (start-block! st match-label)
     (define cur-m (load-slot! st cur-slot val-type 'value "mark-cur"))
     (define val-field (new-vreg! st val-type 'value "mark-val"))
     (emit! st 'load #f val-type (core-v val-field) cur-m
            (core-i mark-val-off))
     (store-slot! st result-slot (core-v val-field))
     (emit-term! st 'jump #f done-label)
     (start-block! st next-label)
     (define cur-n (load-slot! st cur-slot val-type 'value "mark-cur"))
     (define parent-field (new-vreg! st val-type 'value "mark-parent"))
     (emit! st 'load #f val-type (core-v parent-field) cur-n
            (core-i mark-parent-off))
     (store-slot! st cur-slot (core-v parent-field))
     (emit-term! st 'jump #f loop-label)
     (start-block! st done-label)
     (core-s result-slot)]
    [(dynamic-wind)
     (need 3)
     (define pre-slot (car arg-slots))
     (define thunk-slot (cadr arg-slots))
     (define post-slot (caddr arg-slots))
     (emit-app-slots! st pre-slot '() "wind-pre")
     (define parent-v (emit-control-global-get! st control-winders-label
                                                "winder-parent"))
     (define ptr (emit-alloc-object! st winder-size type-winder 0))
     (emit-store-field! st val-type ptr winder-pre-off (core-s pre-slot))
     (emit-store-field! st val-type ptr winder-post-off (core-s post-slot))
     (emit-store-field! st val-type ptr winder-parent-off parent-v)
     (emit-store-field! st raw-type ptr winder-depth-off (core-i 0))
     (define winder-slot (new-temp-slot! st 'winder-obj))
     (store-slot! st winder-slot ptr)
     (emit-control-global-set! st control-winders-label ptr)
     (define result-slot (emit-app-slots! st thunk-slot '() "wind-result"))
     (define obj-v (load-slot! st winder-slot val-type 'value "winder-obj"))
     (define parent-out (new-vreg! st val-type 'value "winder-parent-out"))
     (emit! st 'load #f val-type (core-v parent-out) obj-v
            (core-i winder-parent-off))
     (emit-control-global-set! st control-winders-label (core-v parent-out))
     (emit-app-slots! st post-slot '() "wind-post")
     (core-s result-slot)]
    [else
     (scheme-fail 'scheme-lower
                  (format "internal: not a control primitive: ~a" name)
                  name src)]))
