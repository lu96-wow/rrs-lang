#lang racket/base

;; Lowering for control/continuation primitives.
;;
;; Implemented here:
;;   - prompt tags and the module-level prompt/winder/mark control chains;
;;   - call-with-continuation-prompt (normal return, abort handler, and
;;     composable-continuation boundary interception);
;;   - abort-current-continuation;
;;   - call-with-composable-continuation / call/cc / call/ec capture built on
;;     bounded frame-slice snapshots (continuation objects);
;;   - continuation application dispatch for dynamic `app` (type 9 values);
;;   - continuation marks and dynamic-wind normal paths.
;;
;; The machine-level snapshot copy / restore / abort primitives are core IR
;; operations handled by the emitter; lowering keeps GC roots in frame slots
;; across every safepoint and allocates snapshots from the scheme snapshot
;; arena.
;;
;; File layout:
;;   1. control-object field offsets and small IR helper builders
;;   2. winder-chain travel / prompt-chain lookup / capture helpers
;;   3. continuation application dispatch (dynamic app type 9)
;;   4. call-with-continuation-prompt / dynamic-wind / marks lowering
;;   5. `lower-control-prim!` primitive entry point

(provide lower-control-prim!
         lower-continuation-dispatch!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../errors.rkt"
         "../../state/compiler/layout.rkt"
         "state.rkt"
         "../meta.rkt")

;; ---------------------------------------------------------------------------
;; 1. control-object field offsets and small IR helper builders

;; Continuation/control object field offsets and flags come from
;; state/compiler/layout.rkt (single source).

;; Compose-target entries are 32B vectors: +8 target prompt, +16 caller C,
;; +24 previous entry.
(define compose-entry-size 32)
(define compose-entry-target-off 8)
(define compose-entry-cont-off 16)
(define compose-entry-prev-off 24)

(define (store-raw-slot! st slot op)
  (emit! st 'store #f raw-type (core-s slot) (core-i 0) op))

(define (emit-false-branch! st to-label other-label)
  ;; Static CFG edge to a dynamically entered resume block without taking it
  ;; at runtime: compare 0 == 1 (always false) and branch on the result.
  (define zero-id (new-vreg! st raw-type 'raw "always-false"))
  (emit! st 'cmp #f 'eq (core-v zero-id) (core-i 0) (core-i 1))
  (emit-term! st 'brnz #f (core-v zero-id) to-label other-label))

(define (emit-raw-cmp-flag st cc a b name)
  (define id (new-vreg! st raw-type 'raw name))
  (emit! st 'cmp #f cc (core-v id) a b)
  (core-v id))

(define (emit-load-depth! st chain-slot depth-slot)
  (define false-label (fresh-block-label! st))
  (define node-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (define v (load-slot! st chain-slot val-type 'value "depth-chain"))
  (define is-false (new-vreg! st raw-type 'raw "depth-chain-false"))
  (emit! st 'cmp #f 'eq (core-v is-false) v (core-i scheme-imm-false))
  (emit-term! st 'brnz #f (core-v is-false) false-label node-label)
  (start-block! st false-label)
  (store-raw-slot! st depth-slot (core-i 0))
  (emit-term! st 'jump #f done-label)
  (start-block! st node-label)
  (define node-v (load-slot! st chain-slot val-type 'value "depth-node"))
  (define d (new-vreg! st raw-type 'raw "depth-value"))
  (emit! st 'load #f raw-type (core-v d) node-v (core-i winder-depth-off))
  (store-raw-slot! st depth-slot (core-v d))
  (emit-term! st 'jump #f done-label)
  (start-block! st done-label))

(define (emit-copy-value-slot! st dst-slot src-op)
  (define v (ensure-vreg! st src-op val-type 'value "slot-copy"))
  (store-slot! st dst-slot v))

(define (emit-copy-raw-slot! st dst-slot src-slot)
  (define v (new-vreg! st raw-type 'raw "raw-slot-copy"))
  (emit! st 'load #f raw-type (core-v v) (core-s src-slot) (core-i 0))
  (store-raw-slot! st dst-slot (core-v v)))

(define (emit-store-global-value! st label src-op)
  (emit-control-global-set! st label src-op))

;; Run dynamic-wind post/pre transitions from the current winder chain to the
;; target winder chain.  Chains are linked via +24 parent and carry depth at
;; +32; pre/post thunks are at +8/+16.  All intermediate state lives in frame
;; slots so thunk calls (safepoints) stay GC-safe.
;; ---------------------------------------------------------------------------
;; 2. winder travel, prompt-chain lookup, and capture helpers

(define (emit-winder-travel! st target-op)
  (define target-slot (new-temp-slot! st 'winder-target))
  (define tgt-cmp-slot (new-temp-slot! st 'winder-tgt-cmp))
  (define cur-slot (new-temp-slot! st 'winder-cur))
  (define node-slot (new-temp-slot! st 'winder-node))
  (define post-slot (new-temp-slot! st 'winder-post))
  (define pre-slot (new-temp-slot! st 'winder-pre))
  (define dcur-slot (new-slot! st 'raw "winder-dcur" raw-type))
  (define dtgt-slot (new-slot! st 'raw "winder-dtgt" raw-type))
  (define orig-td-slot (new-slot! st 'raw "winder-orig-td" raw-type))
  (define pre-depth-slot (new-slot! st 'raw "winder-pre-depth" raw-type))
  (define steps-slot (new-slot! st 'raw "winder-steps" raw-type))

  (emit-copy-value-slot! st target-slot target-op)
  (emit-copy-value-slot! st tgt-cmp-slot (core-s target-slot))
  (define cur-v (emit-control-global-get! st control-winders-label
                                          "winder-current"))
  (store-slot! st cur-slot cur-v)
  (emit-load-depth! st cur-slot dcur-slot)
  (emit-load-depth! st tgt-cmp-slot dtgt-slot)
  (emit-copy-raw-slot! st orig-td-slot dtgt-slot)

  (define travel-end-label (fresh-block-label! st))
  (define already-equal-label (fresh-block-label! st))
  (define travel-go-label (fresh-block-label! st))
  (define cur-init-v (load-slot! st cur-slot val-type 'value "wind-cur-init"))
  (define tgt-init-v (load-slot! st target-slot val-type 'value "wind-tgt-init"))
  (define f-eq (emit-raw-cmp-flag st 'eq cur-init-v tgt-init-v
                                  "wind-already-equal"))
  (emit-term! st 'brnz #f f-eq already-equal-label travel-go-label)
  (start-block! st already-equal-label)
  (emit-store-global-value! st control-winders-label (core-s target-slot))
  (emit-term! st 'jump #f travel-end-label)

  (start-block! st travel-go-label)
  ;; Phase 1: align depths and run `post` for current-side winders until the
  ;; two comparison chains meet at their common ancestor.
  (define loop-label (fresh-block-label! st))
  (define check2-label (fresh-block-label! st))
  (define checkeq-label (fresh-block-label! st))
  (define post-step-label (fresh-block-label! st))
  (define align-label (fresh-block-label! st))
  (define post-pair-label (fresh-block-label! st))
  (define done1-label (fresh-block-label! st))
  (emit-term! st 'jump #f loop-label)

  (start-block! st loop-label)
  (define dc1 (new-vreg! st raw-type 'raw "dc1"))
  (define dt1 (new-vreg! st raw-type 'raw "dt1"))
  (emit! st 'load #f raw-type (core-v dc1) (core-s dcur-slot) (core-i 0))
  (emit! st 'load #f raw-type (core-v dt1) (core-s dtgt-slot) (core-i 0))
  (define f-gt (emit-raw-cmp-flag st 'gt (core-v dc1) (core-v dt1)
                                  "wind-dcur-gt"))
  (emit-term! st 'brnz #f f-gt post-step-label check2-label)

  (start-block! st check2-label)
  (define dc2 (new-vreg! st raw-type 'raw "dc2"))
  (define dt2 (new-vreg! st raw-type 'raw "dt2"))
  (emit! st 'load #f raw-type (core-v dc2) (core-s dcur-slot) (core-i 0))
  (emit! st 'load #f raw-type (core-v dt2) (core-s dtgt-slot) (core-i 0))
  (define f-lt (emit-raw-cmp-flag st 'lt (core-v dc2) (core-v dt2)
                                  "wind-dcur-lt"))
  (emit-term! st 'brnz #f f-lt align-label checkeq-label)

  (start-block! st checkeq-label)
  (define cur-eq-v (load-slot! st cur-slot val-type 'value "wind-cur-eq"))
  (define tgt-eq-v (load-slot! st tgt-cmp-slot val-type 'value "wind-tgt-eq"))
  (define f-ne (emit-raw-cmp-flag st 'ne cur-eq-v tgt-eq-v "wind-chains-diff"))
  (emit-term! st 'brnz #f f-ne post-pair-label done1-label)

  ;; post current only (dcur > dtgt)
  (start-block! st post-step-label)
  (define n1 (load-slot! st cur-slot val-type 'value "wind-node"))
  (define post1 (new-vreg! st val-type 'value "wind-post"))
  (emit! st 'load #f val-type (core-v post1) n1 (core-i winder-post-off))
  (store-slot! st post-slot (core-v post1))
  (emit-app-slots! st post-slot '() "winder-out")
  (define n1b (load-slot! st cur-slot val-type 'value "wind-node"))
  (define p1 (new-vreg! st val-type 'value "wind-parent"))
  (emit! st 'load #f val-type (core-v p1) n1b (core-i winder-parent-off))
  (store-slot! st cur-slot (core-v p1))
  (define dc3 (new-vreg! st raw-type 'raw "dc3"))
  (emit! st 'load #f raw-type (core-v dc3) (core-s dcur-slot) (core-i 0))
  (define dc3m (new-vreg! st raw-type 'raw "dc3m"))
  (emit! st 'binop #f 'sub (core-v dc3m) (core-v dc3) (core-i 1))
  (store-raw-slot! st dcur-slot (core-v dc3m))
  (emit-store-global-value! st control-winders-label (core-s cur-slot))
  (emit-term! st 'jump #f loop-label)

  ;; align target comparison pointer upward (dtgt > dcur); no thunk yet
  (start-block! st align-label)
  (define t1 (load-slot! st tgt-cmp-slot val-type 'value "wind-tgt"))
  (define t1p (new-vreg! st val-type 'value "wind-tgt-parent"))
  (emit! st 'load #f val-type (core-v t1p) t1 (core-i winder-parent-off))
  (store-slot! st tgt-cmp-slot (core-v t1p))
  (define dt3 (new-vreg! st raw-type 'raw "dt3"))
  (emit! st 'load #f raw-type (core-v dt3) (core-s dtgt-slot) (core-i 0))
  (define dt3m (new-vreg! st raw-type 'raw "dt3m"))
  (emit! st 'binop #f 'sub (core-v dt3m) (core-v dt3) (core-i 1))
  (store-raw-slot! st dtgt-slot (core-v dt3m))
  (emit-term! st 'jump #f loop-label)

  ;; post current and ascend both comparison pointers
  (start-block! st post-pair-label)
  (define n2 (load-slot! st cur-slot val-type 'value "wind-node"))
  (define post2 (new-vreg! st val-type 'value "wind-post"))
  (emit! st 'load #f val-type (core-v post2) n2 (core-i winder-post-off))
  (store-slot! st post-slot (core-v post2))
  (emit-app-slots! st post-slot '() "winder-out")
  (define n2b (load-slot! st cur-slot val-type 'value "wind-node"))
  (define p2 (new-vreg! st val-type 'value "wind-parent"))
  (emit! st 'load #f val-type (core-v p2) n2b (core-i winder-parent-off))
  (store-slot! st cur-slot (core-v p2))
  (define t2 (load-slot! st tgt-cmp-slot val-type 'value "wind-tgt"))
  (define t2p (new-vreg! st val-type 'value "wind-tgt-parent"))
  (emit! st 'load #f val-type (core-v t2p) t2 (core-i winder-parent-off))
  (store-slot! st tgt-cmp-slot (core-v t2p))
  (define dc4 (new-vreg! st raw-type 'raw "dc4"))
  (emit! st 'load #f raw-type (core-v dc4) (core-s dcur-slot) (core-i 0))
  (define dc4m (new-vreg! st raw-type 'raw "dc4m"))
  (emit! st 'binop #f 'sub (core-v dc4m) (core-v dc4) (core-i 1))
  (store-raw-slot! st dcur-slot (core-v dc4m))
  (define dt4 (new-vreg! st raw-type 'raw "dt4"))
  (emit! st 'load #f raw-type (core-v dt4) (core-s dtgt-slot) (core-i 0))
  (define dt4m (new-vreg! st raw-type 'raw "dt4m"))
  (emit! st 'binop #f 'sub (core-v dt4m) (core-v dt4) (core-i 1))
  (store-raw-slot! st dtgt-slot (core-v dt4m))
  (emit-store-global-value! st control-winders-label (core-s cur-slot))
  (emit-term! st 'jump #f loop-label)

  ;; common ancestor reached: install it as current winders
  (start-block! st done1-label)
  (emit-store-global-value! st control-winders-label (core-s cur-slot))

  ;; Phase 2: run `pre` for target-side winders from ancestor+1 out to target.
  (define d1 (new-vreg! st raw-type 'raw "wind-depth1"))
  (emit! st 'load #f raw-type (core-v d1) (core-s dcur-slot) (core-i 0))
  (define d1p (new-vreg! st raw-type 'raw "wind-depth1p"))
  (emit! st 'binop #f 'add (core-v d1p) (core-v d1) (core-i 1))
  (store-raw-slot! st pre-depth-slot (core-v d1p))
  (define pre-loop-label (fresh-block-label! st))
  (define pre-body-label (fresh-block-label! st))
  (define pre-done-label (fresh-block-label! st))
  (define walk-loop-label (fresh-block-label! st))
  (define walk-body-label (fresh-block-label! st))
  (define walk-done-label (fresh-block-label! st))
  (emit-term! st 'jump #f pre-loop-label)

  (start-block! st pre-loop-label)
  (define pv (new-vreg! st raw-type 'raw "wind-pv"))
  (define od (new-vreg! st raw-type 'raw "wind-od"))
  (emit! st 'load #f raw-type (core-v pv) (core-s pre-depth-slot) (core-i 0))
  (emit! st 'load #f raw-type (core-v od) (core-s orig-td-slot) (core-i 0))
  (define f-le (emit-raw-cmp-flag st 'le (core-v pv) (core-v od)
                                  "wind-pre-more"))
  (emit-term! st 'brnz #f f-le pre-body-label pre-done-label)

  (start-block! st pre-body-label)
  (define pv2 (new-vreg! st raw-type 'raw "wind-pv2"))
  (define od2 (new-vreg! st raw-type 'raw "wind-od2"))
  (emit! st 'load #f raw-type (core-v pv2) (core-s pre-depth-slot) (core-i 0))
  (emit! st 'load #f raw-type (core-v od2) (core-s orig-td-slot) (core-i 0))
  (define steps0 (new-vreg! st raw-type 'raw "wind-steps0"))
  (emit! st 'binop #f 'sub (core-v steps0) (core-v od2) (core-v pv2))
  (store-raw-slot! st steps-slot (core-v steps0))
  (emit-copy-value-slot! st node-slot (core-s target-slot))
  (emit-term! st 'jump #f walk-loop-label)

  (start-block! st walk-loop-label)
  (define stv (new-vreg! st raw-type 'raw "wind-steps"))
  (emit! st 'load #f raw-type (core-v stv) (core-s steps-slot) (core-i 0))
  (define f-steps (emit-raw-cmp-flag st 'ne (core-v stv) (core-i 0)
                                     "wind-walk-more"))
  (emit-term! st 'brnz #f f-steps walk-body-label walk-done-label)

  (start-block! st walk-body-label)
  (define nv (load-slot! st node-slot val-type 'value "walk-node"))
  (define np (new-vreg! st val-type 'value "walk-parent"))
  (emit! st 'load #f val-type (core-v np) nv (core-i winder-parent-off))
  (store-slot! st node-slot (core-v np))
  (define stv2 (new-vreg! st raw-type 'raw "wind-steps2"))
  (emit! st 'load #f raw-type (core-v stv2) (core-s steps-slot) (core-i 0))
  (define stv2m (new-vreg! st raw-type 'raw "wind-steps2m"))
  (emit! st 'binop #f 'sub (core-v stv2m) (core-v stv2) (core-i 1))
  (store-raw-slot! st steps-slot (core-v stv2m))
  (emit-term! st 'jump #f walk-loop-label)

  (start-block! st walk-done-label)
  (define pnode (load-slot! st node-slot val-type 'value "wind-node"))
  (define pre1 (new-vreg! st val-type 'value "wind-pre"))
  (emit! st 'load #f val-type (core-v pre1) pnode (core-i winder-pre-off))
  (store-slot! st pre-slot (core-v pre1))
  (emit-app-slots! st pre-slot '() "winder-in")
  ;; Enter the winder only after its pre thunk returns.
  (emit-store-global-value! st control-winders-label (core-s node-slot))
  (define pv3 (new-vreg! st raw-type 'raw "wind-pv3"))
  (emit! st 'load #f raw-type (core-v pv3) (core-s pre-depth-slot) (core-i 0))
  (define pv3i (new-vreg! st raw-type 'raw "wind-pv3i"))
  (emit! st 'binop #f 'add (core-v pv3i) (core-v pv3) (core-i 1))
  (store-raw-slot! st pre-depth-slot (core-v pv3i))
  (emit-term! st 'jump #f pre-loop-label)

  (start-block! st pre-done-label)
  (emit-store-global-value! st control-winders-label (core-s target-slot))
  (emit-term! st 'jump #f travel-end-label)
  (start-block! st travel-end-label))

(define (emit-find-prompt-in-chain! st tag-slot chain-slot)
  ;; Returns a value slot holding the matching prompt object or #f.
  ;; Leaves the current block at the lookup-done block.
  (define result-slot (new-temp-slot! st 'prompt-found))
  (define cur-slot (new-temp-slot! st 'prompt-cur))
  (define loop-label (fresh-block-label! st))
  (define body-label (fresh-block-label! st))
  (define match-label (fresh-block-label! st))
  (define next-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (store-slot! st result-slot (core-i scheme-imm-false))
  (store-slot! st cur-slot (core-s chain-slot))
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
  (define cur-m (load-slot! st cur-slot val-type 'value "prompt-hit"))
  (store-slot! st result-slot cur-m)
  (emit-term! st 'jump #f done-label)

  (start-block! st next-label)
  (define cur-n (load-slot! st cur-slot val-type 'value "prompt-cur"))
  (define parent-field (new-vreg! st val-type 'value "prompt-parent"))
  (emit! st 'load #f val-type (core-v parent-field) cur-n
         (core-i prompt-parent-off))
  (store-slot! st cur-slot (core-v parent-field))
  (emit-term! st 'jump #f loop-label)

  (start-block! st done-label)
  result-slot)

;; Find the prompt in the current chain matching both tag and prompt.sfp-off.
;; Uses caller-provided value slots to avoid growing every dynamic-app frame.
(define (emit-find-prompt-by-tag-off! st tag-op off-op chain-op
                                      result-slot cur-slot)
  (define loop-label (fresh-block-label! st))
  (define body-label (fresh-block-label! st))
  (define check-off-label (fresh-block-label! st))
  (define match-label (fresh-block-label! st))
  (define next-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (store-slot! st result-slot (core-i scheme-imm-false))
  (store-slot! st cur-slot chain-op)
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
  (define tag-eq (new-vreg! st raw-type 'raw "prompt-tag-eq"))
  (emit! st 'cmp #f 'eq (core-v tag-eq) (core-v tag-field) tag-op)
  (emit-term! st 'brnz #f (core-v tag-eq) check-off-label next-label)

  (start-block! st check-off-label)
  (define cur-b2 (load-slot! st cur-slot val-type 'value "prompt-cur"))
  (define off-field (new-vreg! st raw-type 'raw "prompt-sfp-off"))
  (emit! st 'load #f raw-type (core-v off-field) cur-b2
         (core-i prompt-sfp-off))
  (define off-eq (new-vreg! st raw-type 'raw "prompt-off-eq"))
  (emit! st 'cmp #f 'eq (core-v off-eq) (core-v off-field) off-op)
  (emit-term! st 'brnz #f (core-v off-eq) match-label next-label)

  (start-block! st match-label)
  (define cur-m (load-slot! st cur-slot val-type 'value "prompt-hit"))
  (store-slot! st result-slot cur-m)
  (emit-term! st 'jump #f done-label)

  (start-block! st next-label)
  (define cur-n (load-slot! st cur-slot val-type 'value "prompt-cur"))
  (define parent-field (new-vreg! st val-type 'value "prompt-parent"))
  (emit! st 'load #f val-type (core-v parent-field) cur-n
         (core-i prompt-parent-off))
  (store-slot! st cur-slot (core-v parent-field))
  (emit-term! st 'jump #f loop-label)

  (start-block! st done-label))

;; Find the prompt matching a continuation's tag+off and validate that it is
;; the active prompt on the current stack block.  `root-op` is a raw operand;
;; nonzero allows the captured implicit-root boundary.  Stores the found
;; prompt in result-slot and traps on mismatch.
(define (emit-require-target-prompt! st tag-op off-op root-op
                                     result-slot cur-slot name)
  (define chain-op (emit-control-global-get! st control-prompt-chain-label
                                             (format "~a-chain" name)))
  (emit-find-prompt-by-tag-off! st tag-op off-op chain-op
                                result-slot cur-slot)
  (define found-label (fresh-block-label! st))
  (define maybe-root-label (fresh-block-label! st))
  (define ok-label (fresh-block-label! st))
  (define trap-label (fresh-block-label! st))
  (define p-v (load-slot! st result-slot val-type 'value "target-prompt"))
  (define p-flag (new-vreg! st raw-type 'raw "target-prompt-found"))
  (emit! st 'cmp #f 'ne (core-v p-flag) p-v
         (core-i scheme-imm-false))
  (emit-term! st 'brnz #f (core-v p-flag) found-label maybe-root-label)

  (start-block! st found-label)
  (define p-b (load-slot! st result-slot val-type 'value "target-prompt"))
  (define pseg (new-vreg! st raw-type 'raw "target-prompt-seg"))
  (emit! st 'load #f raw-type (core-v pseg) p-b (core-i prompt-seg-off))
  (define curseg (emit-state-vreg! st 'seg "apply-current-seg"))
  (define seg-eq (new-vreg! st raw-type 'raw "target-seg-eq"))
  (emit! st 'cmp #f 'eq (core-v seg-eq) (core-v pseg) curseg)
  (emit-term! st 'brnz #f (core-v seg-eq) ok-label trap-label)

  (start-block! st maybe-root-label)
  (define root-ok (new-vreg! st raw-type 'raw "root-flag-ok"))
  (emit! st 'cmp #f 'ne (core-v root-ok) root-op (core-i 0))
  (emit-term! st 'brnz #f (core-v root-ok) ok-label trap-label)

  (start-block! st trap-label)
  (emit-term! st 'trap #f)

  (start-block! st ok-label))

;; Resolve the target prompt off (frame-base offset) for a capture with the
;; given tag.  Missing prompts are allowed only for the default tag (root
;; boundary off=64); other missing tags trap.  Returns (values off-slot
;; root-flag-slot), where root-flag-slot is 1 on the implicit root path.
(define (emit-capture-off! st tag-slot)
  (define chain-slot (new-temp-slot! st 'capture-chain))
  (define chain-v (emit-control-global-get! st control-prompt-chain-label
                                            "capture-chain"))
  (store-slot! st chain-slot chain-v)
  (define prompt-slot (emit-find-prompt-in-chain! st tag-slot chain-slot))
  (define off-slot (new-slot! st 'raw "capture-off" raw-type))
  (define root-slot (new-slot! st 'raw "capture-root-flag" raw-type))
  (define found-label (fresh-block-label! st))
  (define missing-label (fresh-block-label! st))
  (define root-label (fresh-block-label! st))
  (define trap-label (fresh-block-label! st))
  (define ready-label (fresh-block-label! st))

  (define p-v (load-slot! st prompt-slot val-type 'value "prompt-hit"))
  (define found-flag (new-vreg! st raw-type 'raw "prompt-found"))
  (emit! st 'cmp #f 'ne (core-v found-flag) p-v
         (core-i scheme-imm-false))
  (emit-term! st 'brnz #f (core-v found-flag) found-label missing-label)

  (start-block! st found-label)
  (define p-b (load-slot! st prompt-slot val-type 'value "prompt-hit"))
  (define off-v (new-vreg! st raw-type 'raw "prompt-off"))
  (emit! st 'load #f raw-type (core-v off-v) p-b
         (core-i prompt-sfp-off))
  (store-raw-slot! st off-slot (core-v off-v))
  (store-raw-slot! st root-slot (core-i 0))
  (emit-term! st 'jump #f ready-label)

  (start-block! st missing-label)
  (define tag-v (load-slot! st tag-slot val-type 'value "capture-tag"))
  (define default-flag (new-vreg! st raw-type 'raw "capture-default-tag"))
  (emit! st 'cmp #f 'eq (core-v default-flag) tag-v
         (core-i (scheme-tag-fixnum 0)))
  (emit-term! st 'brnz #f (core-v default-flag) root-label trap-label)

  (start-block! st root-label)
  (store-raw-slot! st off-slot (core-i segment-header-size))
  (store-raw-slot! st root-slot (core-i 1))
  (emit-term! st 'jump #f ready-label)

  (start-block! st trap-label)
  (emit-term! st 'trap #f)

  (start-block! st ready-label)
  (values off-slot root-slot))

;; Build a continuation object and its bounded snapshot in the current block.
;; `off-op` is a raw offset operand, `resume-block` is the block label whose
;; first instruction is a resume-point (also the code-map resume point).
;; `flags-op` is stored in continuation.flags (+88).
(define (emit-make-continuation! st kind tag-slot off-op resume-block
                                 [flags-op (core-i 0)])
  ;; Allocate the continuation object first (safepoint + alloc + header store).
  (define ptr (emit-alloc-object! st continuation-size type-continuation 0))
  (define cont-slot (new-temp-slot! st 'continuation))
  (store-slot! st cont-slot ptr)

  (emit-store-field! st val-type ptr continuation-tag-off (core-s tag-slot))
  (define chain-v (emit-control-global-get! st control-prompt-chain-label
                                            "cont-prompt-chain"))
  (emit-store-field! st val-type ptr continuation-prompt-chain-off chain-v)
  (define winders-v (emit-control-global-get! st control-winders-label
                                              "cont-winders"))
  (emit-store-field! st val-type ptr continuation-winders-off winders-v)
  (define marks-v (emit-control-global-get! st control-marks-label
                                            "cont-marks"))
  (emit-store-field! st val-type ptr continuation-marks-off marks-v)
  (emit-store-field! st val-type ptr continuation-mark-splice-off marks-v)
  (emit-store-field! st raw-type ptr continuation-kind-off (core-i kind))
  (emit-store-field! st raw-type ptr continuation-off-off off-op)
  (define top-off-v (emit-state-vreg! st 'sfp-off "cont-top-off"))
  (emit-store-field! st raw-type ptr continuation-top-off top-off-v)
  (define resume-code
    (core-c (scheme-point-label (lstate-fun-label st) resume-block)))
  (emit-store-field! st raw-type ptr continuation-resume-off resume-code)
  (emit-store-field! st raw-type ptr continuation-flags-off flags-op)

  ;; Capture the frame slice [off, sfp-off + current-frame-size) into the
  ;; snapshot arena.  Leaf machine operation: no safepoint/GC here.
  (define top-end-v (emit-state-vreg! st 'top-end "cont-top-end"))
  (define snap-v (new-vreg! st raw-type 'raw "snapshot"))
  (emit! st 'snapshot-capture #f (core-v snap-v) off-op top-end-v
         resume-code)
  ;; snapshot.owner = continuation pointer (GC field at snapshot+8).
  (emit! st 'store #f val-type (core-v snap-v) (core-i snapshot-owner-off)
         (core-s cont-slot))
  ;; Reload continuation pointer (it may have been spilled across the
  ;; snapshot-capture barrier) and store the snapshot pointer raw field.
  (define cont-v (load-slot! st cont-slot val-type 'value "continuation"))
  (emit-store-field! st raw-type cont-v continuation-stack-off (core-v snap-v))
  cont-slot)

;; Capture then invoke proc with the continuation: shared by
;; call-with-composable-continuation and call/cc.
(define (emit-capture-call! st kind tag-slot proc-slot name)
  (define result-slot (new-temp-slot! st 'capture-result))
  (define resume-block (fresh-block-label! st))
  (define merge-label (fresh-block-label! st))
  (define normal-done-label (fresh-block-label! st))
  (define-values (off-slot root-flag-slot)
    (emit-capture-off! st tag-slot))
  (define cont-slot
    (emit-make-continuation! st kind tag-slot (core-s off-slot) resume-block
                             (core-s root-flag-slot)))
  ;; Normal path: apply proc to k.
  (define proc-result (emit-app-slots! st proc-slot (list cont-slot)
                                      (string-append name "-proc")))
  (store-slot! st result-slot (core-s proc-result))
  ;; Add a static CFG edge to the dynamically entered resume block.
  (emit-false-branch! st resume-block normal-done-label)
  (start-block! st normal-done-label)
  (emit-term! st 'jump #f merge-label)

  (start-block! st resume-block)
  (emit! st 'resume-point #f (core-s result-slot))
  (emit-term! st 'jump #f merge-label)

  (start-block! st merge-label)
  (core-s result-slot))

;; ---------------------------------------------------------------------------
;; 3. continuation application (dynamic app slow path for type 9 values)

;; Escape continuation object: no snapshot (stack = 0) and kind = 2.  Applying
;; it finds the fresh call/ec prompt in the current prompt chain, travels
;; winders, and aborts to that prompt.  Reuse after the prompt exits or after a
;; first escape traps.
(define (emit-make-escape-continuation! st tag-slot prompt-slot)
  (define ptr (emit-alloc-object! st continuation-size type-continuation 0))
  (define cont-slot (new-temp-slot! st 'escape-cont))
  (store-slot! st cont-slot ptr)
  (emit-store-field! st val-type ptr continuation-tag-off (core-s tag-slot))
  (define chain-v (emit-control-global-get! st control-prompt-chain-label
                                            "escape-prompt-chain"))
  (emit-store-field! st val-type ptr continuation-prompt-chain-off chain-v)
  (define winders-v (emit-control-global-get! st control-winders-label
                                              "escape-winders"))
  (emit-store-field! st val-type ptr continuation-winders-off winders-v)
  (define marks-v (emit-control-global-get! st control-marks-label
                                            "escape-marks"))
  (emit-store-field! st val-type ptr continuation-marks-off marks-v)
  (emit-store-field! st val-type ptr continuation-mark-splice-off marks-v)
  (emit-store-field! st raw-type ptr continuation-kind-off (core-i 2))
  (emit-store-field! st raw-type ptr continuation-stack-off (core-i 0))
  (define p-b (load-slot! st prompt-slot val-type 'value "escape-prompt"))
  (define off-v (new-vreg! st raw-type 'raw "escape-off"))
  (emit! st 'load #f raw-type (core-v off-v) p-b (core-i prompt-sfp-off))
  (emit-store-field! st raw-type ptr continuation-off-off (core-v off-v))
  (emit-store-field! st raw-type ptr continuation-top-off (core-i 0))
  (emit-store-field! st raw-type ptr continuation-resume-off (core-i 0))
  (emit-store-field! st raw-type ptr continuation-flags-off (core-i 0))
  cont-slot)

(define (emit-value-eq? st a-op b-op name)
  (define id (new-vreg! st raw-type 'raw name))
  (emit! st 'cmp #f 'eq (core-v id) a-op b-op)
  (core-v id))

(define (lower-continuation-dispatch! st rator-slot arg-slots result-slot
                                      cont-resume-block merge-label src)
  ;; Current block is the continuation-apply block.  v1 continuations accept
  ;; zero or one argument (single value); dispatch on continuation.kind:
  ;;   0 composable -> capture caller C, transition winders, register compose
  ;;                   target, restore k;
  ;;   1 non-composable -> validate target prompt, transition winders, restore k;
  ;;   2 escape -> validate fresh call/ec prompt + one-shot flag, transition
  ;;               winders, abort to prompt.
  ;; All new logic reuses the existing dispatch slots (compose-c and
  ;; cont-winders-target) so normal dynamic-app frames do not grow.
  (define (fail!)
    (emit-term! st 'trap #f))
  (cond
    [(> (length arg-slots) 1)
     (fail!)
     (start-block! st merge-label)]
    [else
     (define arg-slot
       (cond
         [(= (length arg-slots) 1) (car arg-slots)]
         [else
          (define s (new-temp-slot! st 'cont-zero-arg))
          (store-slot! st s (core-i scheme-imm-unspecified))
          s]))
     (define esc-label (fresh-block-label! st))
     (define kind-check-label (fresh-block-label! st))
     (define comp-label (fresh-block-label! st))
     (define noncomp-label (fresh-block-label! st))
     (define no-target-label (fresh-block-label! st))
     (define have-target-label (fresh-block-label! st))
     (define travel-entry-label (fresh-block-label! st))
     (define direct-run-label (fresh-block-label! st))
     (define comp-run-label (fresh-block-label! st))
     (define esc-run-label (fresh-block-label! st))
     (define target-slot #f)
     (define c-slot (new-temp-slot! st 'compose-c))
     (define target-winders-slot (new-temp-slot! st 'cont-winders-target))
     (define mode-slot (new-slot! st 'raw "cont-apply-mode" raw-type))

     (define k-v (load-slot! st rator-slot val-type 'value "cont-k"))
     (define kind-v (new-vreg! st raw-type 'raw "cont-kind"))
     (emit! st 'load #f raw-type (core-v kind-v) k-v
            (core-i continuation-kind-off))
     (define esc-flag (new-vreg! st raw-type 'raw "cont-escape?"))
     (emit! st 'cmp #f 'eq (core-v esc-flag) (core-v kind-v) (core-i 2))
     (emit-term! st 'brnz #f (core-v esc-flag) esc-label kind-check-label)

     (start-block! st kind-check-label)
     (define comp-flag (new-vreg! st raw-type 'raw "cont-composable?"))
     (emit! st 'cmp #f 'eq (core-v comp-flag) (core-v kind-v) (core-i 0))
     (emit-term! st 'brnz #f (core-v comp-flag) comp-label noncomp-label)

     ;; Escape (call/ec): one-shot flag check, target prompt validation, then
     ;; share the common winder transition and abort in esc-run-label.
     (start-block! st esc-label)
     (define esc-k (load-slot! st rator-slot val-type 'value "cont-k"))
     (define esc-flags-v (new-vreg! st raw-type 'raw "escape-flags"))
     (emit! st 'load #f raw-type (core-v esc-flags-v) esc-k
            (core-i continuation-flags-off))
     (define esc-used-v (new-vreg! st raw-type 'raw "escape-used"))
     (emit! st 'binop #f 'and (core-v esc-used-v) (core-v esc-flags-v)
            (core-i cont-flag-used))
     (define esc-already (new-vreg! st raw-type 'raw "escape-already-used"))
     (emit! st 'cmp #f 'ne (core-v esc-already) (core-v esc-used-v) (core-i 0))
     (define esc-fresh-label (fresh-block-label! st))
     (define esc-used-trap-label (fresh-block-label! st))
     (emit-term! st 'brnz #f (core-v esc-already)
                 esc-used-trap-label esc-fresh-label)
     (start-block! st esc-used-trap-label)
     (emit-term! st 'trap #f)
     (start-block! st esc-fresh-label)
     (define esc-k2 (load-slot! st rator-slot val-type 'value "cont-k"))
     (emit! st 'store #f raw-type esc-k2 (core-i continuation-flags-off)
            (core-i cont-flag-used))
     (define esc-tag-v (new-vreg! st val-type 'value "escape-target-tag"))
     (emit! st 'load #f val-type (core-v esc-tag-v) esc-k2
            (core-i continuation-tag-off))
     (define esc-off-v (new-vreg! st raw-type 'raw "escape-target-off"))
     (emit! st 'load #f raw-type (core-v esc-off-v) esc-k2
            (core-i continuation-off-off))
     (emit-require-target-prompt! st (core-v esc-tag-v) (core-v esc-off-v)
                                  (core-i 0) c-slot target-winders-slot
                                  "escape")
     (define ep-b (load-slot! st c-slot val-type 'value "escape-prompt"))
     (define ep-w (new-vreg! st val-type 'value "escape-prompt-winders"))
     (emit! st 'load #f val-type (core-v ep-w) ep-b
            (core-i prompt-winders-off))
     (store-slot! st target-winders-slot (core-v ep-w))
     (store-raw-slot! st mode-slot (core-i 2))
     (emit-term! st 'jump #f travel-entry-label)

     ;; Non-composable (call/cc): validate the target prompt/extent before
     ;; restoring the captured slice.  The implicit root boundary is allowed
     ;; only when the continuation recorded that capture path.
     (start-block! st noncomp-label)
     (define nc-k (load-slot! st rator-slot val-type 'value "cont-k"))
     (define nc-tag-v (new-vreg! st val-type 'value "cont-target-tag"))
     (emit! st 'load #f val-type (core-v nc-tag-v) nc-k
            (core-i continuation-tag-off))
     (define nc-off-v (new-vreg! st raw-type 'raw "cont-target-off"))
     (emit! st 'load #f raw-type (core-v nc-off-v) nc-k
            (core-i continuation-off-off))
     (define nc-flags-v (new-vreg! st raw-type 'raw "cont-target-flags"))
     (emit! st 'load #f raw-type (core-v nc-flags-v) nc-k
            (core-i continuation-flags-off))
     (define nc-root-v (new-vreg! st raw-type 'raw "cont-root-flag"))
     (emit! st 'binop #f 'and (core-v nc-root-v) (core-v nc-flags-v)
            (core-i cont-flag-root-boundary))
     (emit-require-target-prompt! st (core-v nc-tag-v) (core-v nc-off-v)
                                  (core-v nc-root-v)
                                  c-slot target-winders-slot "callcc")
     (define nc-w (new-vreg! st val-type 'value "cont-winders"))
     (emit! st 'load #f val-type (core-v nc-w) nc-k
            (core-i continuation-winders-off))
     (store-slot! st target-winders-slot (core-v nc-w))
     (store-raw-slot! st mode-slot (core-i 0))
     (emit-term! st 'jump #f travel-entry-label)

     ;; Composable: locate target prompt in k.prompt-boundary by k.tag.
     (start-block! st comp-label)
     (define k-b (load-slot! st rator-slot val-type 'value "cont-k"))
     (define k-tag-slot (new-temp-slot! st 'cont-tag))
     (define k-tag-v (new-vreg! st val-type 'value "cont-tag"))
     (emit! st 'load #f val-type (core-v k-tag-v) k-b (core-i continuation-tag-off))
     (store-slot! st k-tag-slot (core-v k-tag-v))
     (define k-chain-slot (new-temp-slot! st 'cont-chain))
     (define k-chain-v (new-vreg! st val-type 'value "cont-chain"))
     (emit! st 'load #f val-type (core-v k-chain-v) k-b
            (core-i continuation-prompt-chain-off))
     (store-slot! st k-chain-slot (core-v k-chain-v))
     (set! target-slot
           (emit-find-prompt-in-chain! st k-tag-slot k-chain-slot))
     (define t-v (load-slot! st target-slot val-type 'value "target-prompt"))
     (define t-flag (new-vreg! st raw-type 'raw "target-prompt?"))
     (emit! st 'cmp #f 'ne (core-v t-flag) t-v
            (core-i scheme-imm-false))
     (emit-term! st 'brnz #f (core-v t-flag)
                 have-target-label no-target-label)

     ;; No explicit target prompt (root/default capture): direct restore.
     (start-block! st no-target-label)
     (define nt-k (load-slot! st rator-slot val-type 'value "cont-k"))
     (define nt-w (new-vreg! st val-type 'value "cont-winders"))
     (emit! st 'load #f val-type (core-v nt-w) nt-k (core-i continuation-winders-off))
     (store-slot! st target-winders-slot (core-v nt-w))
     (store-raw-slot! st mode-slot (core-i 0))
     (emit-term! st 'jump #f travel-entry-label)

     ;; Target found: capture caller C before transitioning winders.
     (start-block! st have-target-label)
     (define c-slot* (emit-make-continuation! st 1 k-tag-slot (core-i segment-header-size)
                                              cont-resume-block))
     ;; emit-make-continuation! returns a fresh slot; keep its id for the
     ;; post-travel compose entry.
     (define tr-k (load-slot! st rator-slot val-type 'value "cont-k"))
     (define tr-w (new-vreg! st val-type 'value "cont-winders"))
     (emit! st 'load #f val-type (core-v tr-w) tr-k (core-i continuation-winders-off))
     (store-slot! st target-winders-slot (core-v tr-w))
     (store-raw-slot! st mode-slot (core-i 1))
     (emit-term! st 'jump #f travel-entry-label)

     ;; Shared winder transition + kind completion.
     (start-block! st travel-entry-label)
     (emit-winder-travel! st (core-s target-winders-slot))
     (define mode-v (new-vreg! st raw-type 'raw "cont-mode"))
     (emit! st 'load #f raw-type (core-v mode-v) (core-s mode-slot) (core-i 0))
     (define mode-comp (new-vreg! st raw-type 'raw "cont-mode-compose?"))
     (emit! st 'cmp #f 'eq (core-v mode-comp) (core-v mode-v) (core-i 1))
     (define check-esc-label (fresh-block-label! st))
     (emit-term! st 'brnz #f (core-v mode-comp)
                 comp-run-label check-esc-label)

     (start-block! st check-esc-label)
     (define mode-esc (new-vreg! st raw-type 'raw "cont-mode-escape?"))
     (emit! st 'cmp #f 'eq (core-v mode-esc) (core-v mode-v) (core-i 2))
     (emit-term! st 'brnz #f (core-v mode-esc) esc-run-label direct-run-label)

     (start-block! st direct-run-label)
     (emit! st 'resume-continuation #f (core-s rator-slot) (core-s arg-slot))
     (emit-term! st 'jump #f merge-label)

     (start-block! st esc-run-label)
     (emit! st 'abort-to-prompt #f (core-s c-slot) (core-s arg-slot))
     (emit-term! st 'jump #f merge-label)

     (start-block! st comp-run-label)
     ;; Allocate compose entry #(target-prompt C old-list) (size 32, vector).
     (define entry-ptr (emit-alloc-object! st compose-entry-size type-vector 0))
     (define entry-slot (new-temp-slot! st 'compose-entry))
     (store-slot! st entry-slot entry-ptr)
     (define old-head (emit-control-global-get!
                       st control-compose-targets-label "compose-old"))
     (emit-store-field! st val-type entry-ptr compose-entry-target-off
                        (core-s target-slot))
     (emit-store-field! st val-type entry-ptr compose-entry-cont-off
                        (core-s c-slot*))
     (emit-store-field! st val-type entry-ptr compose-entry-prev-off old-head)
     (emit-control-global-set! st control-compose-targets-label
                               (core-s entry-slot))
     (emit! st 'resume-continuation #f (core-s rator-slot) (core-s arg-slot))
     (emit-false-branch! st cont-resume-block merge-label)

     (start-block! st cont-resume-block)
     (emit! st 'resume-point #f (core-s result-slot))
     (emit-term! st 'jump #f merge-label)

     (start-block! st merge-label)]))

;; ---------------------------------------------------------------------------
;; 4. prompt/dynamic-wind/mark lowering

(define (arg-slot-or-default! st arg-slots i imm name)
  (cond
    [(< i (length arg-slots)) (list-ref arg-slots i)]
    [else
     (define s (new-temp-slot! st name))
     (store-slot! st s (core-i imm))
     s]))

(define (lower-prompt-call! st proc-slot tag-slot handler-slot
                            proc-args-builder src)
  (define result-slot (new-temp-slot! st 'prompt-result))
  (define abort-arg-slot (new-temp-slot! st 'prompt-abort-arg))
  (define abort-block (fresh-block-label! st))
  (define merge-label (fresh-block-label! st))
  (define check-compose-label (fresh-block-label! st))
  (define no-compose-label (fresh-block-label! st))
  (define normal-done-label (fresh-block-label! st))
  (define compose-label (fresh-block-label! st))
  (define travel-entry-label (fresh-block-label! st))
  (define compose-run-label (fresh-block-label! st))
  (define normal-run-label (fresh-block-label! st))
  (define travel-target-slot (new-temp-slot! st 'prompt-travel-target))
  (define compose-c-slot (new-temp-slot! st 'prompt-compose-c))
  (define mode-slot (new-slot! st 'raw "prompt-return-mode" raw-type))

  ;; Push prompt object with boundary off=current frame base and abort resume
  ;; label.
  (define parent-v (emit-control-global-get! st control-prompt-chain-label
                                             "prompt-parent"))
  (define winders-v (emit-control-global-get! st control-winders-label
                                              "prompt-winders"))
  (define marks-v (emit-control-global-get! st control-marks-label
                                            "prompt-marks"))
  (define ptr (emit-alloc-object! st prompt-size type-prompt 0))
  (emit-store-field! st val-type ptr prompt-tag-off (core-s tag-slot))
  (emit-store-field! st val-type ptr prompt-handler-off (core-s handler-slot))
  (emit-store-field! st val-type ptr prompt-parent-off parent-v)
  (emit-store-field! st val-type ptr prompt-winders-off winders-v)
  (emit-store-field! st val-type ptr prompt-marks-off marks-v)
  (define seg-v (emit-state-vreg! st 'seg "prompt-seg"))
  (define sfp-off-v (emit-state-vreg! st 'sfp-off "prompt-sfp-off"))
  (emit-store-field! st raw-type ptr prompt-seg-off seg-v)
  (emit-store-field! st raw-type ptr prompt-sfp-off sfp-off-v)
  (define abort-code
    (core-c (scheme-point-label (lstate-fun-label st) abort-block)))
  (emit-store-field! st raw-type ptr prompt-resume-off abort-code)
  (emit-store-field! st raw-type ptr prompt-flags-off (core-i 0))
  (define prompt-slot (new-temp-slot! st 'prompt-obj))
  (store-slot! st prompt-slot ptr)
  (emit-control-global-set! st control-prompt-chain-label (core-s prompt-slot))

  ;; Call proc.  proc-args-builder runs after the prompt is installed so
  ;; call/ec can build its escape continuation with the fresh prompt boundary.
  (define proc-result-slot
    (emit-app-slots! st proc-slot (proc-args-builder prompt-slot)
                     "prompt-proc-result"))

  ;; Normal return: if compose-targets head is (this-prompt . C), return to C;
  ;; otherwise pop this prompt and deliver proc-result.
  (define head-slot (new-temp-slot! st 'compose-head))
  (define head-v (emit-control-global-get! st control-compose-targets-label
                                           "compose-head"))
  (store-slot! st head-slot head-v)
  (define head-b (load-slot! st head-slot val-type 'value "compose-head"))
  (define has-head (new-vreg! st raw-type 'raw "compose-head?"))
  (emit! st 'cmp #f 'ne (core-v has-head) head-b
         (core-i scheme-imm-false))
  (emit-term! st 'brnz #f (core-v has-head)
              check-compose-label no-compose-label)

  (start-block! st check-compose-label)
  (define pair-b (load-slot! st head-slot val-type 'value "compose-pair"))
  (define pair-target (new-vreg! st val-type 'value "compose-pair-target"))
  (emit! st 'load #f val-type (core-v pair-target) pair-b (core-i compose-entry-target-off))
  (define this-prompt (load-slot! st prompt-slot val-type 'value "prompt-obj"))
  (define target-match (emit-value-eq? st (core-v pair-target)
                                       this-prompt "compose-match"))
  (emit-term! st 'brnz #f target-match compose-label no-compose-label)

  ;; Prepare normal return: winder target = prompt.winders.
  (start-block! st no-compose-label)
  (define p-bw0 (load-slot! st prompt-slot val-type 'value "prompt-obj"))
  (define w-out0 (new-vreg! st val-type 'value "prompt-winders-out"))
  (emit! st 'load #f val-type (core-v w-out0) p-bw0 (core-i prompt-winders-off))
  (store-slot! st travel-target-slot (core-v w-out0))
  (store-raw-slot! st mode-slot (core-i 0))
  (emit-term! st 'jump #f travel-entry-label)

  ;; Prepare compose return: pop compose-targets, C = entry[2], winder target
  ;; = C.winders.
  (start-block! st compose-label)
  (define pair-b2 (load-slot! st head-slot val-type 'value "compose-entry"))
  (define c-v (new-vreg! st val-type 'value "compose-c"))
  (emit! st 'load #f val-type (core-v c-v) pair-b2 (core-i compose-entry-cont-off))
  (store-slot! st compose-c-slot (core-v c-v))
  (define prev-v (new-vreg! st val-type 'value "compose-prev"))
  (emit! st 'load #f val-type (core-v prev-v) pair-b2 (core-i compose-entry-prev-off))
  (define prev-slot (new-temp-slot! st 'compose-prev))
  (store-slot! st prev-slot (core-v prev-v))
  (emit-control-global-set! st control-compose-targets-label
                            (core-s prev-slot))
  (define c-ptr (load-slot! st compose-c-slot val-type 'value "compose-c"))
  (define cw-v (new-vreg! st val-type 'value "compose-c-winders"))
  (emit! st 'load #f val-type (core-v cw-v) c-ptr (core-i continuation-winders-off))
  (store-slot! st travel-target-slot (core-v cw-v))
  (store-raw-slot! st mode-slot (core-i 1))
  (emit-term! st 'jump #f travel-entry-label)

  ;; Shared winder transition + return dispatch.
  (start-block! st travel-entry-label)
  (emit-winder-travel! st (core-s travel-target-slot))
  (define mode-v (new-vreg! st raw-type 'raw "prompt-mode"))
  (emit! st 'load #f raw-type (core-v mode-v) (core-s mode-slot) (core-i 0))
  (define mode-comp (new-vreg! st raw-type 'raw "prompt-mode-compose?"))
  (emit! st 'cmp #f 'eq (core-v mode-comp) (core-v mode-v) (core-i 1))
  (emit-term! st 'brnz #f (core-v mode-comp)
              compose-run-label normal-run-label)

  (start-block! st compose-run-label)
  (emit! st 'resume-continuation #f (core-s compose-c-slot)
         (core-s proc-result-slot))
  (emit-term! st 'jump #f merge-label)

  (start-block! st normal-run-label)
  (define p-b (load-slot! st prompt-slot val-type 'value "prompt-obj"))
  (define parent-out (new-vreg! st val-type 'value "prompt-parent-out"))
  (emit! st 'load #f val-type (core-v parent-out) p-b
         (core-i prompt-parent-off))
  (emit-control-global-set! st control-prompt-chain-label (core-v parent-out))
  (define p-bw (load-slot! st prompt-slot val-type 'value "prompt-obj"))
  (define w-out (new-vreg! st val-type 'value "prompt-winders-out"))
  (emit! st 'load #f val-type (core-v w-out) p-bw (core-i prompt-winders-off))
  (emit-control-global-set! st control-winders-label (core-v w-out))
  (define p-bm (load-slot! st prompt-slot val-type 'value "prompt-obj"))
  (define m-out (new-vreg! st val-type 'value "prompt-marks-out"))
  (emit! st 'load #f val-type (core-v m-out) p-bm (core-i prompt-marks-off))
  (emit-control-global-set! st control-marks-label (core-v m-out))
  (store-slot! st result-slot (core-s proc-result-slot))
  ;; Static CFG edge to the dynamically entered abort block.
  (emit-false-branch! st abort-block normal-done-label)
  (start-block! st normal-done-label)
  (emit-term! st 'jump #f merge-label)

  ;; Abort path entered by abort-to-prompt with rv = abort argument.
  (start-block! st abort-block)
  (emit! st 'resume-point #f (core-s abort-arg-slot))
  (define handler-v (load-slot! st handler-slot val-type 'value
                               "prompt-handler"))
  (define handler-flag (new-vreg! st raw-type 'raw "prompt-has-handler"))
  (emit! st 'cmp #f 'ne (core-v handler-flag) handler-v
         (core-i scheme-imm-false))
  (define handler-label (fresh-block-label! st))
  (define default-handler-label (fresh-block-label! st))
  (define abort-done-label (fresh-block-label! st))
  (emit-term! st 'brnz #f (core-v handler-flag)
              handler-label default-handler-label)

  (start-block! st handler-label)
  (define handled-slot (emit-app-slots! st handler-slot
                                        (list abort-arg-slot)
                                        "prompt-handler-result"))
  (store-slot! st result-slot (core-s handled-slot))
  (emit-term! st 'jump #f abort-done-label)

  (start-block! st default-handler-label)
  (store-slot! st result-slot (core-s abort-arg-slot))
  (emit-term! st 'jump #f abort-done-label)

  (start-block! st abort-done-label)
  (emit-term! st 'jump #f merge-label)

  (start-block! st merge-label)
  (core-s result-slot))

(define (lower-call-with-prompt! st arg-slots src)
  (when (or (< (length arg-slots) 1) (> (length arg-slots) 3))
    (scheme-fail 'scheme-lower
                 "call-with-continuation-prompt expects 1 to 3 arguments"
                 'call-with-continuation-prompt src))
  (define proc-slot (car arg-slots))
  (define tag-slot
    (arg-slot-or-default! st arg-slots 1 (scheme-tag-fixnum 0) 'prompt-tag))
  (define handler-slot
    (arg-slot-or-default! st arg-slots 2 scheme-imm-false 'prompt-handler))
  (lower-prompt-call! st proc-slot tag-slot handler-slot
                      (lambda (_prompt-slot) '())
                      src))

;; ---------------------------------------------------------------------------
;; dynamic-wind / marks normal paths

(define (lower-dynamic-wind! st arg-slots src)
  (when (not (= (length arg-slots) 3))
    (scheme-fail 'scheme-lower "dynamic-wind expects 3 arguments"
                 'dynamic-wind src))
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
  ;; depth = parent ? parent.depth + 1 : 0
  (define depth-slot (new-slot! st 'raw "winder-depth" raw-type))
  (define parent-false-label (fresh-block-label! st))
  (define parent-node-label (fresh-block-label! st))
  (define depth-done-label (fresh-block-label! st))
  (define parent-is-false (new-vreg! st raw-type 'raw "winder-parent-false"))
  (define parent-raw-v (ensure-vreg! st parent-v val-type 'value "winder-parent-v"))
  (emit! st 'cmp #f 'eq (core-v parent-is-false) parent-raw-v
         (core-i scheme-imm-false))
  (emit-term! st 'brnz #f (core-v parent-is-false)
              parent-false-label parent-node-label)
  (start-block! st parent-false-label)
  ;; #f chain depth is 0; the outermost winder therefore has depth 1.
  (store-raw-slot! st depth-slot (core-i 1))
  (emit-term! st 'jump #f depth-done-label)
  (start-block! st parent-node-label)
  (define pv (ensure-vreg! st parent-v val-type 'value "winder-parent-v"))
  (define pd (new-vreg! st raw-type 'raw "winder-parent-depth"))
  (emit! st 'load #f raw-type (core-v pd) pv (core-i winder-depth-off))
  (define pd1 (new-vreg! st raw-type 'raw "winder-depth+1"))
  (emit! st 'binop #f 'add (core-v pd1) (core-v pd) (core-i 1))
  (store-raw-slot! st depth-slot (core-v pd1))
  (emit-term! st 'jump #f depth-done-label)
  (start-block! st depth-done-label)
  (define depth-v (new-vreg! st raw-type 'raw "winder-depth-val"))
  (emit! st 'load #f raw-type (core-v depth-v) (core-s depth-slot) (core-i 0))
  (emit-store-field! st raw-type ptr winder-depth-off (core-v depth-v))
  (define winder-slot (new-temp-slot! st 'winder-obj))
  (store-slot! st winder-slot ptr)
  (emit-control-global-set! st control-winders-label (core-s winder-slot))
  (define result-slot (emit-app-slots! st thunk-slot '() "wind-result"))
  (define obj-v (load-slot! st winder-slot val-type 'value "winder-obj"))
  (define parent-out (new-vreg! st val-type 'value "winder-parent-out"))
  (emit! st 'load #f val-type (core-v parent-out) obj-v
         (core-i winder-parent-off))
  (emit-control-global-set! st control-winders-label (core-v parent-out))
  (emit-app-slots! st post-slot '() "wind-post")
  (core-s result-slot))

;; ---------------------------------------------------------------------------
;; 5. primitive entry (arg-slots are already evaluated left-to-right)

(define (emit-fresh-prompt-tag! st name)
  (define old-id (new-vreg! st val-type 'value name))
  (emit! st 'global-get #f (core-v old-id) (core-g control-next-tag-label))
  (define next-id (new-vreg! st val-type 'value (format "~a-next" name)))
  (emit! st 'binop #f 'add (core-v next-id) (core-v old-id) (core-i 8))
  (emit-control-global-set! st control-next-tag-label (core-v next-id))
  old-id)

(define (lower-control-prim! st name arg-slots src)
  (define (need n)
    (unless (= (length arg-slots) n)
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a arguments" name n)
                   name src)))
  (case name
    [(make-continuation-prompt-tag)
     (need 0)
     (core-v (emit-fresh-prompt-tag! st "prompt-tag"))]
    [(default-continuation-prompt-tag)
     (need 0)
     (core-i (scheme-tag-fixnum 0))]
    [(call-with-continuation-prompt)
     (lower-call-with-prompt! st arg-slots src)]
    [(continuation-prompt-available?)
     (need 1)
     (define tag-slot (car arg-slots))
     (define chain-slot (new-temp-slot! st 'available-chain))
     (define chain-v (emit-control-global-get! st control-prompt-chain-label
                                               "prompt-chain"))
     (store-slot! st chain-slot chain-v)
     (define found-slot
       (emit-find-prompt-in-chain! st tag-slot chain-slot))
     (define result-slot (new-temp-slot! st 'prompt-available))
     (define found-v (load-slot! st found-slot val-type 'value "found-prompt"))
     (define available? (new-vreg! st raw-type 'raw "prompt-available?"))
     (emit! st 'cmp #f 'ne (core-v available?) found-v
            (core-i scheme-imm-false))
     (define result-v (new-vreg! st val-type 'value "prompt-available-bool"))
     (emit! st 'binop #f 'shl (core-v result-v) (core-v available?) (core-i 3))
     (define result-v2 (new-vreg! st val-type 'value "prompt-available-tag"))
     (emit! st 'binop #f 'or (core-v result-v2) (core-v result-v) (core-i 3))
     (store-slot! st result-slot (core-v result-v2))
     (core-s result-slot)]
    [(abort-current-continuation)
     (when (or (< (length arg-slots) 1) (> (length arg-slots) 2))
       (scheme-fail 'scheme-lower
                    "abort-current-continuation expects 1 or 2 arguments"
                    name src))
     (define tag-slot (car arg-slots))
     (define value-slot
       (arg-slot-or-default! st arg-slots 1 scheme-imm-unspecified
                             'abort-value))
     (define chain-slot (new-temp-slot! st 'abort-chain))
     (define chain-v (emit-control-global-get! st control-prompt-chain-label
                                               "abort-chain"))
     (store-slot! st chain-slot chain-v)
     (define prompt-slot
       (emit-find-prompt-in-chain! st tag-slot chain-slot))
     (define found-label (fresh-block-label! st))
     (define missing-label (fresh-block-label! st))
     (define merge-label (fresh-block-label! st))
     (define result-slot (new-temp-slot! st 'abort-result))
     (store-slot! st result-slot (core-i scheme-imm-unspecified))
     (define p-v (load-slot! st prompt-slot val-type 'value "abort-prompt"))
     (define found-flag (new-vreg! st raw-type 'raw "abort-prompt-found"))
     (emit! st 'cmp #f 'ne (core-v found-flag) p-v
            (core-i scheme-imm-false))
     (emit-term! st 'brnz #f (core-v found-flag) found-label missing-label)
     (start-block! st missing-label)
     (emit-term! st 'trap #f)
     (start-block! st found-label)
     (define ab-p (load-slot! st prompt-slot val-type 'value "abort-prompt"))
     (define ab-w (new-vreg! st val-type 'value "abort-winders"))
     (emit! st 'load #f val-type (core-v ab-w) ab-p (core-i prompt-winders-off))
     (define ab-w-slot (new-temp-slot! st 'abort-winders-target))
     (store-slot! st ab-w-slot (core-v ab-w))
     (emit-winder-travel! st (core-s ab-w-slot))
     (emit! st 'abort-to-prompt #f (core-s prompt-slot) (core-s value-slot))
     (emit-term! st 'jump #f merge-label)
     (start-block! st merge-label)
     (core-s result-slot)]
    [(call-with-composable-continuation)
     (when (or (< (length arg-slots) 1) (> (length arg-slots) 2))
       (scheme-fail 'scheme-lower
                    "call-with-composable-continuation expects 1 or 2 arguments"
                    name src))
     (define proc-slot (car arg-slots))
     (define tag-slot
       (arg-slot-or-default! st arg-slots 1 (scheme-tag-fixnum 0) 'cap-tag))
     (emit-capture-call! st 0 tag-slot proc-slot "composable")]
    [(call-with-current-continuation call/cc)
     (when (or (< (length arg-slots) 1) (> (length arg-slots) 2))
       (scheme-fail 'scheme-lower
                    (format "~a expects 1 or 2 arguments" name)
                    name src))
     (define proc-slot (car arg-slots))
     (define tag-slot
       (arg-slot-or-default! st arg-slots 1 (scheme-tag-fixnum 0) 'cc-tag))
     (emit-capture-call! st 1 tag-slot proc-slot "call/cc")]
    [(call-with-escape-continuation call/ec)
     (need 1)
     (define proc-slot (car arg-slots))
     (define tag-v (emit-fresh-prompt-tag! st "escape-tag"))
     (define tag-slot (new-temp-slot! st 'escape-tag-slot))
     (store-slot! st tag-slot (core-v tag-v))
     (define handler-slot (new-temp-slot! st 'escape-handler))
     (store-slot! st handler-slot (core-i scheme-imm-false))
     (lower-prompt-call! st proc-slot tag-slot handler-slot
                         (lambda (prompt-slot)
                           (list (emit-make-escape-continuation!
                                  st tag-slot prompt-slot)))
                         src)]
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
     (emit-control-global-set! st control-marks-label (core-s mark-slot))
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
     (lower-dynamic-wind! st arg-slots src)]
    [else
     (scheme-fail 'scheme-lower
                  (format "internal: not a control primitive: ~a" name)
                  name src)]))
