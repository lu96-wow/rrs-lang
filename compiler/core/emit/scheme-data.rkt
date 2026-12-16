#lang racket/base

;; RoData descriptors for scheme functions:
;;   frame-layout, per-point live-map, code-desc, and the global code-map.
;;
;; All internal code/data pointers are base-relative offsets so the image is
;; position independent under the QEMU load address.  Binary layouts are frozen
;; in design/scheme-core-ir.md §5.

(provide scheme-module-metadata-items)

(require racket/list
         "../../common/sexp.rkt"
         "../ir.rkt"
         "../frame.rkt"
         "../bitset.rkt"
         "data.rkt")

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

(define (code-desc-items fun-label layout n-param n-env live-maps)
  (define desc-label (scheme-code-desc-label fun-label))
  (append
   (list (list 'align 8)
         (data-label-def desc-label)
         (data-rel-ref fun-label desc-label)
         (data-word (frame-layout-size layout))
         (data-rel-ref (scheme-frame-layout-label fun-label) desc-label)
         (data-word n-param)
         (data-word n-env)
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
     (define live-maps (frame-map-live-maps frame-map label))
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
  (define live-maps (frame-map-live-maps frame-map label))
  (define meta (core-fun-scheme-meta f))
  (append
   (frame-layout-items label layout)
   (append*
    (for/list ([entry (in-list live-maps)])
      (live-map-items label layout (car entry) (cadr entry))))
   (code-desc-items label layout
                    (core-scheme-meta-n-param meta)
                    (core-scheme-meta-n-env meta)
                    live-maps)))

;; Global roots table: count followed by one base-relative cell offset per
;; module global.  GC scans each cell as a Scheme `value` slot and writes the
;; relocated pointer back in place.
(define (global-root-items module)
  (define globals (core-module-globals module))
  (append
   (list (list 'align 8)
         (data-label-def 'scheme-global-roots)
         (data-word (length globals)))
   (for/list ([g (in-list globals)])
     (data-rel-ref (core-global-label g) 'scheme-global-roots))))

(define (scheme-module-metadata-items module frame-map)
  (define funs (core-module-funs module))
  (append
   (append*
    (for/list ([f (in-list funs)]
               #:when (core-fun-scheme? f))
      (fun-metadata-items f frame-map)))
   (code-map-items (code-map-entry-points funs frame-map))
   (global-root-items module)))
