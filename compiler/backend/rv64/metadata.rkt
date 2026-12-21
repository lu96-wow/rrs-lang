#lang racket/base

;; Backend metadata descriptors and their rodata representation.

(provide (struct-out frame-desc)
         (struct-out code-map-entry)
         (struct-out code-desc)
         make-code-map-entry
         make-code-desc
         frame-desc->datum
         code-map-entry->datum
         code-desc->datum
         code-desc->rich-data
         code-desc->labels)

(require racket/list
         racket/vector
         "../../abi/api.rkt")

(struct frame-desc (size nparams used-slots capacity slot-classes)
  #:transparent)

(struct code-map-entry (label live-slots)
  #:transparent)

(struct code-desc (name entry-label frame flags code-map)
  #:transparent)

(define (make-code-map-entry label live-slots)
  (code-map-entry label (list->vector live-slots)))

(define (make-code-desc name entry-label frame [flags 0] [code-map '()])
  (unless (and (symbol? name) (symbol? entry-label))
    (raise-argument-error 'make-code-desc "symbol name and entry label" name))
  (unless (frame-desc? frame)
    (raise-argument-error 'make-code-desc "frame-desc?" frame))
  (code-desc name entry-label frame flags (list->vector code-map)))

(define (frame-desc->datum fd)
  (list 'frame-desc
        (list 'size (frame-desc-size fd))
        (list 'nparams (frame-desc-nparams fd))
        (list 'used-slots (frame-desc-used-slots fd))
        (list 'capacity (frame-desc-capacity fd))
        (list 'slot-classes (vector->list (frame-desc-slot-classes fd)))))

(define (code-map-entry->datum e)
  (list 'code-map-entry
        (code-map-entry-label e)
        (vector->list (code-map-entry-live-slots e))))

(define (code-desc->datum cd)
  (list 'code-desc
        (list 'name (code-desc-name cd))
        (list 'entry (code-desc-entry-label cd))
        (list 'frame (frame-desc->datum (code-desc-frame cd)))
        (list 'flags (code-desc-flags cd))
        (list 'code-map (for/list ([e (in-vector (code-desc-code-map cd))])
                          (code-map-entry->datum e)))))

(define (param-slots-label-name name) (list 'param_slots name))
(define (code-map-label-name name) (list 'code_map name))
(define (code-desc-name-label-name name) (list 'code_desc_name name))
(define (code-desc-label-name name) (list 'code_desc name))

(define (live-mask-label-name name i)
  (list 'live_mask name i))

(define (code-desc->labels cd)
  (define name (code-desc-name cd))
  (append
   (list (param-slots-label-name name)
         (code-map-label-name name)
         (code-desc-name-label-name name)
         (code-desc-label-name name))
   (for/list ([i (in-range (vector-length (code-desc-code-map cd)))])
     (live-mask-label-name name i))))

(define (addr-expr label-chain)
  `(b64 ,label-chain))

;; Returns rich-data items for one code descriptor.  Address fields use label
;; chains understood by riscv-compiler's rich-data/bind-labels.
;; TODO(B-02): encode frame-desc slot-class windows into rodata and link them
;; from code-desc; current code-desc carries only size/nparams/param offsets.
(define (code-desc->rich-data cd)
  (define name (code-desc-name cd))
  (define fd (code-desc-frame cd))
  (define nparams (frame-desc-nparams fd))
  (define param-offsets
    (for/list ([i (in-range nparams)])
      (list 'b64 (+ abi-frame-header-bytes (* riscv64-word-bytes i)))))
  (define capacity (max 1 (frame-desc-capacity fd)))
  (define code-map-entries
    (append*
     (for/list ([e (in-vector (code-desc-code-map cd))]
                [i (in-naturals)])
       (list (list 'b64 (list (code-map-entry-label e)))
             (list 'b64 (live-mask-label-name name i))))))
  (define live-mask-items
    (append*
     (for/list ([e (in-vector (code-desc-code-map cd))]
                [i (in-naturals)])
       (append
        (list (list 'align 8)
              (cons 'label (live-mask-label-name name i)))
        (for/list ([w (in-list (live-slot-mask-words
                                (code-map-entry-live-slots e)
                                capacity))])
          (list 'b64 w))))))
  (append
   (list
    (cons 'label (param-slots-label-name name)))
   (if (null? param-offsets) (list (list 'b64 0)) param-offsets)
   (list
    (list 'align 8)
    (cons 'label (code-map-label-name name))
    (list 'b64 (vector-length (code-desc-code-map cd))))
   code-map-entries
   live-mask-items
   (list
    (list 'align 8)
    (cons 'label (code-desc-name-label-name name))
    (list 'utf-stringz (symbol->string name))
    (list 'align 8)
    (cons 'label (code-desc-label-name name))
    (list 'b64 (list (code-desc-entry-label cd)))
    (list 'b64 (frame-desc-size fd))
    (list 'b64 nparams)
    (list 'b64 (param-slots-label-name name))
    (list 'b64 (code-desc-flags cd))
    (list 'b64 (code-map-label-name name))
    (list 'b64 (code-desc-name-label-name name)))))

(define (live-slot-mask-words slots capacity)
  (define nwords (max 1 (quotient (+ capacity 63) 64)))
  (define words (make-vector nwords 0))
  (for ([i (in-vector slots)])
    (when (and (>= i 0) (< i capacity))
      (define w (quotient i 64))
      (define b (modulo i 64))
      (vector-set! words w
                   (bitwise-ior (vector-ref words w)
                                (arithmetic-shift 1 b)))))
  (vector->list words))
