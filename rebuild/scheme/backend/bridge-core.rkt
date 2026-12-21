#lang racket/base

;; Scheme backend translator-internal bridge.
;;
;; The frozen scheme compiler is built on the compat/rt compiler data shapes
;; (not the generic compat/compiler copy).  This module centralizes conversion
;; between the new core/artifact records and those legacyshapes, preserving
;; scheme-specific core operands (scheme opcodes, boundary-call sig/flags,
;; scheme function metadata) through the S2 bridge helpers.

(provide
 ;; labels / diagnostics
 label-chain legacy-label->chain
 new-label->legacy legacy-label->new
 legacy-diagnostics->core-diagnostics
 legacy-diagnostic->core-diagnostic
 ;; core module/function/global conversion
 store->legacy-scheme-core-module
 core-function->legacy-core-fun
 core-global->legacy-core-global
 legacy-core-fun->core-function*
 legacy-core-global->core-global*
 ;; frame
 legacy-frame-layout->frame-layout
 frame-layout->legacy-frame-layout
 ;; asm / data
 legacy-asm-items->asm-program
 legacy-asm->asm-program
 asm-program->legacy-asm
 legacy-data-item->data-item
 legacy-data-items->data-items
 data-item->legacy-data-item
 data-items->legacy-data-items
 ;; world / exports / imports / plan / image
 legacy-section->section
 section->legacy-section
 legacy-export->new-export
 legacy-import->new-import
 new-export->legacy-export
 new-import->legacy-import
 legacy-world-artifact->new-world-artifact
 new-world-artifact->legacy-world-artifact
 new-image-plan->legacy
 legacy-image->new-image)

(require racket/list
         racket/match
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in ct: "../../core/types.rkt")
         (prefix-in ca: "../../core/artifact.rkt")
         (prefix-in s2: "../../scheme/frontend/bridge-data.rkt")
         (prefix-in oframe: "../../compat/rt/compiler/core/frame.rkt")
         (prefix-in oasm: "../../compat/rt/compiler/core/asm.rkt")
         (prefix-in oworld: "../../compat/rt/compiler/core/world.rkt")
         (prefix-in olink: "../../compat/rt/compiler/core/link-contract.rkt")
         (prefix-in oplan: "../../compat/rt/compiler/core/image-plan.rkt")
         (prefix-in oimage: "../../compat/rt/compiler/core/image.rkt"))

;; ---------------------------------------------------------------------------
;; labels

(define (label-chain x)
  (cond
    [(ci:label? x) (ci:label->chain x)]
    [(list? x) (append* (map label-chain x))]
    [else (list x)]))

(define (legacy-label->chain x)
  (cond
    [(list? x) (append* (map legacy-label->chain x))]
    [else (list x)]))

(define (new-label->legacy l) (s2:core-label->legacy-label l))
(define (legacy-label->new l) (s2:legacy-label->core-label l))

(define legacy-diagnostics->core-diagnostics
  s2:legacy-diagnostics->core-diagnostics)
(define legacy-diagnostic->core-diagnostic
  s2:legacy-diagnostic->core-diagnostic)

;; ---------------------------------------------------------------------------
;; core values

(define store->legacy-scheme-core-module
  s2:store->legacy-scheme-core-module)
(define core-function->legacy-core-fun
  s2:core-function->legacy-core-fun)
(define core-global->legacy-core-global
  s2:core-global->legacy-core-global)

(define (legacy-core-fun->core-function* lf fid [template #f])
  (define cf (s2:legacy-core-fun->core-function lf fid))
  (cond
    [(not template) cf]
    [else
     (define template-slots (cir:core-function-slots template))
     (define slots
       (for/list ([s (in-list (cir:core-function-slots cf))])
         (define ts
           (findf (lambda (x) (= (cir:core-slot-id x) (cir:core-slot-id s)))
                  template-slots))
         (if ts
             (struct-copy cir:core-slot s [key (cir:core-slot-key ts)])
             s)))
     (define template-vregs (cir:core-function-vregs template))
     (define vregs
       (for/list ([v (in-list (cir:core-function-vregs cf))])
         (define tv
           (findf (lambda (x) (= (cir:core-vreg-id x) (cir:core-vreg-id v)))
                  template-vregs))
         (if (and tv (not (cir:core-vreg-key v)) (cir:core-vreg-key tv))
             (struct-copy cir:core-vreg v [key (cir:core-vreg-key tv)])
             v)))
     (struct-copy cir:core-function cf
                  [id fid]
                  [label (cir:core-function-label template)]
                  [vregs vregs]
                  [slots slots]
                  [srcloc (or (cir:core-function-srcloc cf)
                              (cir:core-function-srcloc template))]
                  [meta (or (cir:core-function-meta cf)
                            (cir:core-function-meta template))])]))

(define (legacy-core-global->core-global* lg gid [template #f])
  (define cg (s2:legacy-core-global->core-global lg gid))
  (if (and template (not (cir:core-global-srcloc cg)))
      (struct-copy cir:core-global cg
                   [label (cir:core-global-label template)]
                   [srcloc (cir:core-global-srcloc template)])
      cg))

;; ---------------------------------------------------------------------------
;; frame layout

(define (legacy-frame-layout->frame-layout l)
  (unless (oframe:frame-layout? l)
    (error 'legacy-frame-layout->frame-layout
           "not a legacy frame-layout: ~s" l))
  (ca:make-frame-layout
   (oframe:frame-layout-size l)
   (oframe:frame-layout-align l)
   (oframe:frame-layout-header l)
   (oframe:frame-layout-params l)
   (oframe:frame-layout-slots l)))

(define (frame-layout->legacy-frame-layout l)
  (unless (ca:frame-layout? l)
    (error 'frame-layout->legacy-frame-layout
           "not a frame-layout: ~s" l))
  (oframe:make-frame-layout
   (ca:frame-layout-size l)
   (ca:frame-layout-align l)
   (ca:frame-layout-header l)
   (ca:frame-layout-params l)
   (ca:frame-layout-slots l)))

;; ---------------------------------------------------------------------------
;; asm program

(define (legacy-asm-operand->new op)
  (cond
    [(oasm:asm-sym? op)
     (ca:make-asm-operand-sym (legacy-label->new (oasm:asm-sym-label op)))]
    [(symbol? op) (ca:make-asm-operand-reg op)]
    [(integer? op) (ca:make-asm-operand-imm op)]
    [else
     (error 'legacy-asm-operand->new "unsupported asm operand ~s" op)]))

(define (new-asm-operand->legacy op)
  (cond
    [(ca:asm-operand-reg? op) (ca:asm-operand-reg-preg op)]
    [(ca:asm-operand-imm? op) (ca:asm-operand-imm-value op)]
    [(ca:asm-operand-sym? op)
     (oasm:asm-sym (new-label->legacy (ca:asm-operand-sym-label op)))]
    [else
     (error 'new-asm-operand->legacy "unknown asm operand ~s" op)]))

(define (legacy-src->srcloc x)
  (cond
    [(not x) #f]
    [(ci:srcloc? x) x]
    [(ci:origin? x) (ci:origin-srcloc x)]
    [(and (pair? x) (memq (car x) '(srcloc src)) (= 4 (length x)))
     (ci:srcloc (s2:legacy-source->source-id (cadr x)) (caddr x) (cadddr x))]
    [else #f]))

(define (srcloc->legacy-src x)
  (cond
    [(not x) #f]
    [(ci:srcloc? x)
     (list 'src (ci:source-id->display (ci:srcloc-source-id x))
           (ci:srcloc-start x) (ci:srcloc-end x))]
    [(ci:origin? x) (srcloc->legacy-src (ci:origin-srcloc x))]
    [else x]))

(define (legacy-asm-item->new it)
  (cond
    [(oasm:asm-label? it)
     (ca:make-asm-label-item (legacy-label->new (oasm:asm-label-name it)))]
    [(oasm:asm-insn? it)
     (ca:make-asm-insn-item
      (oasm:asm-insn-mnemonic it)
      (for/list ([op (in-list (oasm:asm-insn-operands it))])
        (legacy-asm-operand->new op)))]
    [(oasm:asm-raw? it)
     (ca:make-asm-raw-item
      (oasm:asm-raw-datum it)
      (legacy-src->srcloc (oasm:asm-raw-src it)))]
    [else
     (error 'legacy-asm-item->new "bad legacy asm item ~s" it)]))

(define (new-asm-item->legacy it)
  (cond
    [(ca:asm-label-item? it)
     (oasm:asm-label (new-label->legacy (ca:asm-label-item-name it)))]
    [(ca:asm-insn-item? it)
     (apply oasm:asm-insn
            (ca:asm-insn-item-mnemonic it)
            (for/list ([op (in-list (ca:asm-insn-item-operands it))])
              (new-asm-operand->legacy op)))]
    [(ca:asm-raw-item? it)
     (oasm:asm-raw
      (ca:asm-raw-item-datum it)
      (srcloc->legacy-src (ca:asm-raw-item-srcloc it)))]
    [else
     (error 'new-asm-item->legacy "bad asm item ~s" it)]))

(define (legacy-asm-items->asm-program items)
  (ca:make-asm-program
   (for/list ([it (in-list items)]) (legacy-asm-item->new it))))

(define (legacy-asm->asm-program a)
  (unless (oasm:asm? a)
    (error 'legacy-asm->asm-program "not a legacy asm program: ~s" a))
  (legacy-asm-items->asm-program (oasm:asm-items a)))

(define (asm-program->legacy-asm p)
  (unless (ca:asm-program? p)
    (error 'asm-program->legacy-asm "not an asm-program: ~s" p))
  (oasm:make-asm
   (for/list ([it (in-list (ca:asm-program-items p))])
     (new-asm-item->legacy it))))

;; ---------------------------------------------------------------------------
;; data items

(define (bytes-value->bytes x)
  (cond
    [(bytes? x) x]
    [(list? x) (list->bytes x)]
    [else (error 'bytes-value->bytes "bad bytes value ~s" x)]))

(define (data-value->legacy v)
  (if (ci:label? v)
      (new-label->legacy v)
      v))

(define (legacy-data-item->data-item it)
  (cond
    [(and (pair? it) (eq? (car it) 'align) (= 2 (length it)))
     (ca:make-align-item (cadr it))]
    [(and (pair? it) (eq? (car it) 'label) (= 2 (length it)))
     (ca:make-label-item (legacy-label->new (cadr it)))]
    [(and (pair? it) (eq? (car it) 'value) (= 3 (length it)))
     (define raw (caddr it))
     (ca:make-value-item (cadr it)
                         (if (ci:label? raw)
                             raw
                             (cond
                               [(and (pair? raw) (symbol? (car raw)))
                                raw]
                               [else raw])))]
    [(and (pair? it) (eq? (car it) 'reserve) (= 2 (length it)))
     (ca:make-reserve-item (cadr it))]
    [(and (pair? it) (eq? (car it) 'bytes) (= 2 (length it)))
     (ca:make-bytes-item (bytes-value->bytes (cadr it)))]
    [else
     (error 'legacy-data-item->data-item "bad legacy data item ~s" it)]))

(define (legacy-data-items->data-items items)
  (for/list ([it (in-list items)])
    (legacy-data-item->data-item it)))

(define (data-item->legacy-data-item it)
  (cond
    [(ca:align-item? it)
     (list 'align (ca:align-item-value it))]
    [(ca:label-item? it)
     (list 'label (new-label->legacy (ca:label-item-name it)))]
    [(ca:value-item? it)
     (list 'value (ca:value-item-size it)
           (data-value->legacy (ca:value-item-value it)))]
    [(ca:reserve-item? it)
     (list 'reserve (ca:reserve-item-size it))]
    [(ca:bytes-item? it)
     (list 'bytes (ca:bytes-item-bytes it))]
    [else
     (error 'data-item->legacy-data-item "bad data item ~s" it)]))

(define (data-items->legacy-data-items items)
  (for/list ([it (in-list items)]) (data-item->legacy-data-item it)))

;; ---------------------------------------------------------------------------
;; sections

(define (legacy-section->section s)
  (define kind (oworld:section-kind s))
  (define items (oworld:section-items s))
  (ca:make-section
   (oworld:section-name s)
   kind
   (oworld:section-align s)
   (if (eq? kind 'code)
       (ca:asm-program-items (legacy-asm-items->asm-program items))
       (legacy-data-items->data-items items))))

(define (section->legacy-section s)
  (define kind (ca:section-kind s))
  (define items (ca:section-items s))
  (oworld:make-section
   (ca:section-name s)
   kind
   (ca:section-align s)
   (if (eq? kind 'code)
       (oasm:asm-items (asm-program->legacy-asm (ca:make-asm-program items)))
       (data-items->legacy-data-items items))))

;; ---------------------------------------------------------------------------
;; exports / imports (L1)

(define (legacy-code-abi->new abi)
  (ca:make-code-abi
   (olink:code-abi-frame-size abi)
   (olink:code-abi-header abi)
   (for/list ([p (in-list (olink:code-abi-params abi))])
     (ca:make-code-abi-param
      (olink:code-abi-param-index p)
      (olink:code-abi-param-offset p)
      (olink:code-abi-param-kind p)
      (olink:code-abi-param-width p)
      (olink:code-abi-param-align p)))
   (let ([r (olink:code-abi-ret abi)])
     (ca:make-code-ret (olink:code-ret-kind r)
                       (olink:code-ret-width r)))))

(define (new-code-abi->legacy abi)
  (olink:make-code-abi
   (ca:code-abi-frame-size abi)
   (ca:code-abi-header abi)
   (for/list ([p (in-list (ca:code-abi-params abi))])
     (olink:make-code-abi-param
      (ca:code-abi-param-index p)
      (ca:code-abi-param-offset p)
      (ca:code-abi-param-kind p)
      (ca:code-abi-param-width p)
      (ca:code-abi-param-align p)))
   (let ([r (ca:code-abi-ret abi)])
     (olink:make-code-ret (ca:code-ret-kind r) (ca:code-ret-width r)))))

(define (legacy-export->new-export e)
  (define label (legacy-label->new (olink:export-symbol e)))
  (case (olink:export-kind e)
    [(code)
     (ca:make-code-export label
                          (legacy-code-abi->new (olink:export-abi e)))]
    [(data)
     (ca:make-data-export label
                          (olink:export-size e)
                          (olink:export-align e))]
    [(section-anchor)
     (ca:make-anchor-export label
                            (olink:export-section e)
                            (olink:export-position e))]
    [else
     (error 'legacy-export->new-export "bad legacy export ~s" e)]))

(define (new-export->legacy-export e)
  (cond
    [(ca:code-export? e)
     (olink:make-code-export
      (new-label->legacy (ca:code-export-symbol e))
      (new-code-abi->legacy (ca:code-export-abi e)))]
    [(ca:data-export? e)
     (olink:make-data-export
      (new-label->legacy (ca:data-export-symbol e))
      (ca:data-export-size e)
      (ca:data-export-align e))]
    [(ca:anchor-export? e)
     (olink:make-anchor-export
      (new-label->legacy (ca:anchor-export-symbol e))
      (ca:anchor-export-section-name e)
      (ca:anchor-export-position e))]
    [else
     (error 'new-export->legacy-export "bad export record ~s" e)]))

(define (legacy-import->new-import i)
  (define label (legacy-label->new (olink:import-symbol i)))
  (case (olink:import-kind i)
    [(code)
     (ca:make-code-import label
                          (legacy-code-abi->new (olink:import-abi i)))]
    [(data)
     (ca:make-data-import label
                          (olink:import-size i)
                          (olink:import-align i))]
    [(section-anchor)
     (ca:make-anchor-import label
                            (olink:import-section i)
                            (olink:import-position i))]
    [else
     (error 'legacy-import->new-import "bad legacy import ~s" i)]))

(define (new-import->legacy-import i)
  (cond
    [(ca:code-import? i)
     (olink:make-code-import
      (new-label->legacy (ca:code-import-symbol i))
      (new-code-abi->legacy (ca:code-import-abi i)))]
    [(ca:data-import? i)
     (olink:make-data-import
      (new-label->legacy (ca:data-import-symbol i))
      (ca:data-import-size i)
      (ca:data-import-align i))]
    [(ca:anchor-import? i)
     (olink:make-anchor-import
      (new-label->legacy (ca:anchor-import-symbol i))
      (ca:anchor-import-section-name i)
      (ca:anchor-import-position i))]
    [else
     (error 'new-import->legacy-import "bad import record ~s" i)]))

;; ---------------------------------------------------------------------------
;; world artifacts / image plans / images

(define (legacy-world-artifact->new-world-artifact a)
  (ca:make-world-artifact
   (oworld:world-artifact-link-abi a)
   (ci:make-world-id (oworld:world-artifact-world a))
   (for/list ([s (in-list (oworld:world-artifact-sections a))])
     (legacy-section->section s))
   (for/list ([e (in-list (oworld:world-artifact-exports a))])
     (legacy-export->new-export e))
   (for/list ([i (in-list (oworld:world-artifact-imports a))])
     (legacy-import->new-import i))))

(define (new-world-artifact->legacy-world-artifact a)
  (oworld:make-world-artifact
   (ci:world-id-name (ca:world-artifact-world a))
   (for/list ([s (in-list (ca:world-artifact-sections a))])
     (section->legacy-section s))
   (for/list ([e (in-list (ca:world-artifact-exports a))])
     (new-export->legacy-export e))
   (for/list ([i (in-list (ca:world-artifact-imports a))])
     (new-import->legacy-import i))))

(define (new-image-ref->legacy r)
  (oplan:make-image-ref
   (ci:world-id-name (ca:image-ref-world-id r))
   (new-label->legacy (ca:image-ref-symbol r))))

(define (new-image-plan->legacy p)
  (oplan:make-image-plan
   (for/list ([w (in-list (ca:image-plan-worlds p))])
     (ci:world-id-name w))
   (new-image-ref->legacy (ca:image-plan-boot p))
   (new-image-ref->legacy (ca:image-plan-entry p))
   (new-image-ref->legacy (ca:image-plan-init-desc p))
   (new-image-ref->legacy (ca:image-plan-context p))
   (for/list ([entry (in-list (ca:image-plan-section-order p))])
     (list (ci:world-id-name (car entry)) (cadr entry)))))

(define (legacy-image->new-image li)
  (ca:make-image
   (oimage:image-base li)
   (oimage:image-entry li)
   (for/list ([seg (in-list (oimage:image-segments li))])
     (match-define (list name kind start size bytes) seg)
     (ca:make-image-segment name kind start size bytes))
   (for/list ([row (in-list (oimage:image-symbols li))])
     (list (car row) (cadr row)))
   (oimage:image-bytes li)))
