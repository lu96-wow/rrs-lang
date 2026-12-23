#lang racket/base

;; Backend metadata descriptors and their rodata representation.

(provide (struct-out frame-desc)
         (struct-out code-map-entry)
         (struct-out code-desc)
         make-code-map-entry
         make-code-desc
         frame-desc->datum
         frame-desc-class-windows
         param-slots-label-name
         frame-layout-label-name
         code-desc-name-label-name
         code-desc-label-name
         code-map-entry->datum
         code-desc->datum
         code-desc->rich-data
         code-desc->labels
         type-desc-label-name
         type-desc-name-label-name
         type-desc-table-label
         builtin-type-desc-entries
         builtin-type-desc->rich-data
         builtin-type-desc-labels
         scheme-code-table-label
         scheme-code-table->rich-data
         scheme-code-table-labels
         ;; scheme v2 metadata helpers (design/scheme-gc.md)
         scheme-gc-info-label-name
         scheme-live-mask-label-name
         live-mask-word-count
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

(define (class-window slot-classes cls)
  (define indices
    (for/list ([c (in-vector slot-classes)]
               [i (in-naturals)]
               #:when (eq? c cls))
      i))
  (cond
    [(null? indices) (cons 0 0)]
    [else
     (define base (car indices))
     (define count (length indices))
     (unless (for/and ([i (in-range base (+ base count))])
               (eq? (vector-ref slot-classes i) cls))
       (error 'frame-desc-class-windows
              "slot class ~a is not contiguous in ~a"
              cls (vector->list slot-classes)))
     (cons base count)]))

;; Returns (values raw-window ptr-window value-window), where each window is
;; (cons base-slot-index count).  An empty window is (cons 0 0).
(define (frame-desc-class-windows fd)
  (unless (frame-desc? fd)
    (raise-argument-error 'frame-desc-class-windows "frame-desc?" fd))
  (define classes (frame-desc-slot-classes fd))
  (values (class-window classes 'raw)
          (class-window classes 'ptr)
          (class-window classes 'value)))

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
(define (frame-layout-label-name name) (list 'frame_layout name))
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
         (frame-layout-label-name name)
         (code-desc-label-name name))
   (for/list ([i (in-range (vector-length (code-desc-code-map cd)))])
     (live-mask-label-name name i))))

;; Returns rich-data items for one code descriptor.  Address fields use label
;; chains understood by riscv-compiler's rich-data/bind-labels.  The descriptor
;; links to its frame_layout_<fn> and code_map_<fn> rodata records.
(define (code-desc->rich-data cd)
  (define name (code-desc-name cd))
  (define fd (code-desc-frame cd))
  (define-values (raw-window ptr-window value-window)
    (frame-desc-class-windows fd))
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
    (cons 'label (frame-layout-label-name name))
    (list 'b64 (frame-desc-size fd))
    (list 'b64 abi-frame-alignment)
    (list 'b64 (car ptr-window))
    (list 'b64 (cdr ptr-window))
    (list 'b64 (car raw-window))
    (list 'b64 (cdr raw-window))
    (list 'b64 (car value-window))
    (list 'b64 (cdr value-window))
    (list 'b64 nparams)
    (list 'b64 (param-slots-label-name name))
    (list 'b64 (code-desc-flags cd))
    (list 'align 8)
    (cons 'label (code-desc-label-name name))
    (list 'b64 (list (code-desc-entry-label cd)))
    (list 'b64 (frame-desc-size fd))
    (list 'b64 nparams)
    (list 'b64 (param-slots-label-name name))
    (list 'b64 (code-desc-flags cd))
    (list 'b64 (code-map-label-name name))
    (list 'b64 (code-desc-name-label-name name))
    (list 'b64 (frame-layout-label-name name)))))

;; ---------------------------------------------------------------------------
;; built-in type-desc descriptors (rodata)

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
(define (builtin-type-desc-entries)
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

(define (builtin-type-desc-labels)
  (append
   (append*
    (for/list ([e (in-list (builtin-type-desc-entries))])
      (define name (list-ref e 4))
      (list (type-desc-name-label-name name)
            (type-desc-label-name name))))
   (list (type-desc-table-label))))

(define (builtin-type-desc->rich-data)
  (define entries (builtin-type-desc-entries))
  (append
   (append*
    (for/list ([e (in-list entries)])
      (define-values (code kind ptr-off n-ptr name)
        (apply values e))
      (list
       (list 'align 8)
       (cons 'label (type-desc-name-label-name name))
       (list 'utf-stringz (symbol->string name))
       (list 'align 8)
       (cons 'label (type-desc-label-name name))
       (list 'b64 code)
       (list 'b64 kind)
       (list 'b64 ptr-off)
       (list 'b64 n-ptr)
       (list 'b64 (type-desc-name-label-name name)))))
   (list
    (list 'align 8)
    (cons 'label (type-desc-table-label))
    (list 'b64 (length entries)))
   (for/list ([e (in-list entries)])
     (list 'b64 (type-desc-label-name (list-ref e 4))))))

;; ---------------------------------------------------------------------------
;; scheme code table (design/scheme-gc.md §2.3)
;;
;; entries: list of (list start-label end-label code-desc-label-chain)

(define (scheme-code-table-label) (list 'sc_code_table))

(define (scheme-code-table-labels)
  (list (scheme-code-table-label)))

(define (scheme-code-table->rich-data entries)
  (append
   (list (list 'align 8)
         (cons 'label (scheme-code-table-label))
         (list 'b64 (length entries)))
   (append*
    (for/list ([e (in-list entries)])
      (unless (and (list? e) (= (length e) 3))
        (error 'scheme-code-table->rich-data "bad entry: ~s" e))
      (define start-label (first e))
      (define end-label (second e))
      (define desc-label (third e))
      (list
       (list 'b64 (if (list? start-label) start-label (list start-label)))
       (list 'b64 (if (list? end-label) end-label (list end-label)))
       (list 'b64 (if (list? desc-label) desc-label (list desc-label)))
       (list 'b64 0))))))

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


;; ---------------------------------------------------------------------------
;; scheme v2 metadata helpers (design/scheme-gc.md §4)

(define (scheme-gc-info-label-name fn-id site)
  (list 'gc_info fn-id site))

(define (scheme-live-mask-label-name fn-id site)
  (list 'live_mask fn-id site))

(define (live-mask-word-count slot-count)
  (unless (and (exact-nonnegative-integer? slot-count))
    (raise-argument-error 'live-mask-word-count
                          "nonnegative slot count" slot-count))
  (quotient (+ slot-count 63) 64))

(define scheme-type-desc-label-name type-desc-label-name)
(define scheme-type-desc-name-label-name type-desc-name-label-name)
(define scheme-type-desc-table-label type-desc-table-label)

(define (scheme-type-desc-entries)
  (for/list ([e (in-list (builtin-type-desc-entries))])
    e))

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
       (list 'b64 (abi-make-type-desc-kind-flags-version kind))
       (list 'b64 ptr-off)
       (list 'b64 n-ptr)
       (list 'b64 (scheme-type-desc-name-label-name name))
       (list 'b64 0)             ; layout_ptr: simple object window
       (list 'b64 0))))          ; reserved
   (list
    (list 'align 8)
    (cons 'label (scheme-type-desc-table-label))
    (list 'b64 (length entries)))
   (for/list ([e (in-list entries)])
     (list 'b64 (scheme-type-desc-label-name (list-ref e 4))))))
