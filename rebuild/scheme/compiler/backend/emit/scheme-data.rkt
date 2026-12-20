#lang racket/base

;; RoData descriptors for scheme functions:
;;   frame-layout, per-point live-map, code-desc, and the global code-map.
;;
;; All internal code/data pointers are base-relative offsets so the image is
;; position independent under the QEMU load address.  Binary layouts are frozen
;; in design/scheme-core-ir.md §5.

(provide scheme-module-metadata-items)

(require racket/list
         "../../meta.rkt"
         "../../../../rt/compiler/common/sexp.rkt"
         "../../../../rt/compiler/core/ir.rkt"
         "../../../../rt/compiler/core/frame.rkt"
         "layout-compat.rkt"
         "../../../../rt/compiler/core/bitset.rkt"
         "../../../../rt/compiler/core/emit/data.rkt"
         "../../../../rt/compiler/core/types.rkt")

(define (slot-kind-code kind)
  (case kind
    [(raw) 0]
    [(value) 1]
    [(ptr) 2]
    [else
     (raise-arguments-error 'emit "bad scheme slot kind" "kind" kind)]))

(define (frame-layout-items fun-label layout)
  (define param-entries (frame-layout-params layout))
  (define slot-entries (frame-layout-slots layout))
  (append
   (list (list 'align 8)
         (data-label-def (scheme-frame-layout-label fun-label))
         (data-word (frame-layout-size layout))
         (data-word (frame-layout-align layout))
         (data-word (frame-layout-header layout))
         (data-word (length param-entries))
         (data-word (length slot-entries)))
   (append*
    (for/list ([p (in-list param-entries)])
      (list (data-word (cadr p))
            (data-word (slot-kind-code (caddr p)))
            (data-word (cadddr p))
            (data-word (car (cddddr p))))))
   (append*
    (for/list ([slot (in-list slot-entries)])
      (list (data-word (car slot))
            (data-word (cadr slot))
            (data-word (slot-kind-code (caddr slot)))
            (data-word (cadddr slot))
            (data-word (car (cddddr slot))))))))

(define (bits->64-words mask)
  ;; Core bitsets use 32-bit words; the rodata live mask uses 64-bit words.
  (define words (bits-words mask))
  (define word-count (quotient (+ (bits-n mask) 63) 64))
  (for/list ([i (in-range word-count)])
    (define lo-index (* 2 i))
    (define hi-index (add1 lo-index))
    (define lo (if (< lo-index (length words))
                   (list-ref words lo-index)
                   0))
    (define hi (if (< hi-index (length words))
                   (list-ref words hi-index)
                   0))
    (+ lo (arithmetic-shift hi 32))))

(define (live-map-items fun-label layout point-label lm)
  (define mask-words (bits->64-words (tagged-field lm 'live-mask)))
  (define lm-label (scheme-live-map-label fun-label point-label))
  (append
   (list (list 'align 8)
         (data-label-def lm-label)
         (data-rel-ref (scheme-frame-layout-label fun-label) lm-label)
         (data-word (frame-layout-size layout))
         (data-word (tagged-field lm 'slots))
         (data-word (length mask-words)))
   (for/list ([w (in-list mask-words)])
     (data-word w))))

;; The emitted word order matches the offsets in ../scheme-layout.rkt:
;; entry, frame-size, frame-layout, n-param, n-env, arity-flags,
;; required-arity, n-live-maps, live-map entries.
(define (code-desc-items fun-label layout n-param n-env
                          arity-flags required live-maps)
  (define desc-label (scheme-code-desc-label fun-label))
  (append
   (list (list 'align 8)
         (data-label-def desc-label)
         (data-rel-ref fun-label desc-label)
         (data-word (frame-layout-size layout))
         (data-rel-ref (scheme-frame-layout-label fun-label) desc-label)
         (data-word n-param)
         (data-word n-env)
         (data-word arity-flags)
         (data-word required)
         (data-word (length live-maps)))
   (append*
    (for/list ([entry (in-list live-maps)])
      (define point-label (car entry))
      (list (data-rel-ref (scheme-point-label fun-label point-label) desc-label)
            (data-rel-ref (scheme-live-map-label fun-label point-label)
                          desc-label))))))

(define (code-map-entry-points funs frame-map)
  (append*
   (for/list ([f (in-list funs)])
     (define label (core-fun-label f))
     (define live-maps (scheme-frame-map-live-maps frame-map label))
     (if (and live-maps (pair? live-maps))
         (for/list ([entry (in-list live-maps)])
           (list label (car entry)))
         '()))))

(define (code-map-items entries)
  (append
   (list (list 'align 8)
         (data-label-def 'scheme-code-map)
         (data-word (length entries)))
   (append*
    (for/list ([entry (in-list entries)])
      (define fun-label (car entry))
      (define point-label (cadr entry))
      (list (data-rel-ref (scheme-point-label fun-label point-label)
                          'scheme-code-map)
            (data-rel-ref (scheme-live-map-label fun-label point-label)
                          'scheme-code-map))))))

(define (fun-metadata-items f frame-map)
  (unless (core-fun-scheme? f) (error 'scheme-data "not a scheme fun: ~a" f))
  (define label (core-fun-label f))
  (define layout (frame-map-layout frame-map label))
  (define live-maps (scheme-frame-map-live-maps frame-map label))
  (define meta (core-fun-scheme-meta f))
  (define arity (core-scheme-arity-info meta))
  (append
   (frame-layout-items label layout)
   (append*
    (for/list ([entry (in-list live-maps)])
      (live-map-items label layout (car entry) (cadr entry))))
   (code-desc-items label layout
                    (core-scheme-meta-n-param meta)
                    (core-scheme-meta-n-env meta)
                    (car arity)
                    (cadr arity)
                    live-maps)))

;; Global roots table: count followed by one base-relative cell offset per
;; module global.  GC scans each cell as a Scheme `value` slot and writes the
;; relocated pointer back in place.
(define (global-root-items module)
  ;; Only Scheme value globals are GC roots.  Raw globals (for example the
  ;; scheme boundary-state pointer cell) live in the same data section but are
  ;; explicitly outside the value root table.
  (define globals
    (filter (lambda (g) (eq? (core-global-type g) val-type))
            (core-module-globals module)))
  (append
   (list (list 'align 8)
         (data-label-def 'scheme-global-roots)
         (data-word (length globals)))
   (for/list ([g (in-list globals)])
     (data-rel-ref (core-global-label g) 'scheme-global-roots))))

;; Case-lambda clause functions carry their owning case closure label and
;; source order in scheme metadata flags.  Group them into one case-desc per
;; owner.  Entry layout (see scheme-layout.rkt): min-arity, flags
;; (0 = fixed / 1 = rest), clause code-desc relative offset.
(define (case-clause-meta f)
  (define meta (core-fun-scheme-meta f))
  (define flags (and meta (core-scheme-meta-flags meta)))
  (define e (and (list? flags) (assq 'case-lambda flags)))
  (and e
       ;; (case-lambda owner index min-arity rest-flag)
       (list (cadr e) (caddr e) (cadddr e) (car (cddddr e))
             (core-fun-label f))))

(define (case-desc-items funs)
  (define owners-rev '())
  (define groups (make-hash))
  (for ([f (in-list funs)])
    (define ce (case-clause-meta f))
    (when ce
      (define owner (car ce))
      (unless (hash-has-key? groups owner)
        (set! owners-rev (cons owner owners-rev))
        (hash-set! groups owner '()))
      (hash-set! groups owner (cons ce (hash-ref groups owner)))))
  (append*
   (for/list ([owner (in-list (reverse owners-rev))])
     (define entries
       (sort (hash-ref groups owner) < #:key cadr))
     (define desc-label (scheme-case-desc-label owner))
     (append
      (list (list 'align 8)
            (data-label-def desc-label)
            (data-word (length entries)))
      (append*
       (for/list ([e (in-list entries)])
         (define arity (caddr e))
         (define flags (cadddr e))
         (define clause-label (car (cddddr e)))
         (list (data-word arity)
               (data-word (if (= flags 0)
                              scheme-case-arity-fixed
                              scheme-case-arity-rest))
               (data-rel-ref (scheme-code-desc-label clause-label)
                             desc-label))))))))

(define (empty-case-desc-item)
  (list (list 'align 8)
        (data-label-def scheme-empty-case-desc-label)
        (data-word 0)))

;; Per-call-site table for dynamic app arguments (layout in scheme-layout.rkt):
;; count word followed by caller-SFP-relative slot offsets in call order.
;; The rest-clause path uses it to copy required args and gather extra args.
(define (layout-slot-offset! layout id)
  (or (frame-layout-slot-offset layout id)
      (raise-arguments-error 'scheme-data
                             "app argument slot missing from frame layout"
                             "slot" id)))

(define (app-arg-table-items funs frame-map)
  (append*
   (for/list ([f (in-list funs)]
              #:when (core-fun-scheme? f))
     (define layout (frame-map-layout frame-map (core-fun-label f)))
     (define fun-label (core-fun-label f))
     (append*
      (for/list ([instr (in-list (core-fun-instrs f))]
                 #:when (memq (core-instr-op instr) '(app tailcall-app)))
        (define args (core-instr-args instr))
        (define ret-label (last args))
        (define rants
          (if (eq? (core-instr-op instr) 'app)
              (drop-right (cddr args) 1)
              (drop-right (cdr args) 1)))
        (define offsets
          (for/list ([r (in-list rants)])
            (unless (core-operand-slot? r)
              (raise-arguments-error
               'scheme-data
               "scheme app argument must be a frame slot"
               "operand" r))
            (layout-slot-offset! layout (core-operand-slot-id r))))
        (define label (scheme-app-args-label fun-label ret-label))
        (append
         (list (list 'align 8)
               (data-label-def label)
               (data-word (length offsets)))
         (for/list ([off (in-list offsets)])
           (data-word off))))))))

(define (scheme-frame-map-live-maps frame-map label)
  (define p (assoc label (frame-map-entries frame-map)))
  (and p (>= (length p) 3) (caddr p)))
(define (scheme-frame-map-code-desc frame-map label)
  (define p (assoc label (frame-map-entries frame-map)))
  (and p (>= (length p) 4) (cadddr p)))

(define (scheme-module-metadata-items module frame-map)
  (define funs (core-module-funs module))
  (append
   (append*
    (for/list ([f (in-list funs)]
               #:when (core-fun-scheme? f))
      (fun-metadata-items f frame-map)))
   (case-desc-items funs)
   (empty-case-desc-item)
   (app-arg-table-items funs frame-map)
   (code-map-items (code-map-entry-points funs frame-map))
   (global-root-items module)))
