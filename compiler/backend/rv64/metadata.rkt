#lang racket/base

;; RV64 backend metadata helpers.
;;
;; A call descriptor is a rodata record referenced by lambda-ptr values:
;;   +0   signed relative offset from the descriptor to the function entry (b64)
;;   +8   callee frame size in bytes (b64)
;;   +16  ABI parameter slot offsets[], source params first, hidden sret last (b64)
;;
;; The static call-ptr signature supplies parameter types/counts; emit only
;; needs the dynamic frame size, parameter slot offsets and entry offset.

(provide call-desc-label
         call-desc-physical-param-offsets
         call-desc-rich-items
         (struct-out source-map-entry)
         (struct-out resolved-source-map-entry))

(require racket/list
         racket/vector
         "../../common/api.rkt"
         "../../lang/rt/diagnostic.rkt"
         "../rt/frame.rkt"
         "../rt/ir.rkt")

;; Code-map metadata: anchor labels are emitted at code boundaries so the
;; linker/image can resolve them to absolute addresses while retaining the
;; original source location or synthetic origin.
(struct source-map-entry (anchor function block item loc) #:transparent)
(struct resolved-source-map-entry (address function block item loc)
  #:transparent)

(define (metadata-error fmt . args)
  (rt-error 'rt-metadata (apply format fmt args)
            (origin 'rt-metadata 'descriptor #f)))

(define (as-label-symbol x)
  (cond
    [(symbol? x) x]
    [(string? x) (string->symbol x)]
    [else (metadata-error "label must be symbol/string, got ~s" x)]))

(define (call-desc-label fn-name)
  (string->symbol (format "rt_call_desc_~a" (as-label-symbol fn-name))))

(define (call-desc-physical-param-offsets fl)
  (define params (frame-layout-params fl))
  (define source-offsets
    (for/list ([p (in-vector params)])
      (frame-param-offset p)))
  (cond
    [(frame-sret-slot-id fl)
     (append source-offsets (list (frame-sret-offset fl)))]
    [else source-offsets]))

(define (call-desc-rich-items name entry-label fl)
  (define fn (as-label-symbol name))
  (define entry (as-label-symbol entry-label))
  (define desc (call-desc-label fn))
  (define offsets (call-desc-physical-param-offsets fl))
  (append
   (list
    (list 'align 8)
    (list 'label desc)
    ;; Relative offset from descriptor start to function entry.
    (list 'b64 (list '- (list entry) (list desc)))
    (list 'b64 (frame-layout-size fl)))
   (for/list ([off (in-list offsets)])
     (list 'b64 off))))
