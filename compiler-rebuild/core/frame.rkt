#lang racket/base

;; Frame layout for final core IR (rt-abi §3.4 / §4).
;;
;;   header 24 bytes: [0] return address, [8] layout pointer, [16] parent seg
;;   regions low -> high:  header | ptr | raw | value
;;   align >= 8, max natural alignment of raw fields; size is a multiple of align
;;
;; Compile-time shape:
;;
;;   (frame-layout
;;     (size n) (align n) (header 24)
;;     (params ((i offset kind width align) ...))
;;     (slots ((slot-id offset) ...))
;;     (ptr (base count))
;;     (raw (base size count))
;;     (val (base count)))
;;
;; `kind` for params is raw | value | ptr | sret.  Slot identity is stable; this
;; pass only assigns offsets.  `frame-layout->layout` projects the ABI layout
;; descriptor (rt-abi §4.3); rt itself does not scan frames or run a GC.

(provide frame-layout?
         make-frame-layout
         frame-layout-size
         frame-layout-align
         frame-layout-header
         frame-layout-params
         frame-layout-slots
         frame-layout-ptr
         frame-layout-raw
         frame-layout-val
         frame-layout-slot-offset
         frame-layout-param-offset
         frame-layout->layout
         layout?
         frame-fun
         frame-map?
         make-frame-map
         frame-map-entries
         frame-map-layout
         frame-module)

(require racket/list
         "ir.rkt"
         "types.rkt")

(define frame-header-size 24)
(define frame-min-align 8)

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (frame-layout? x) (tagged? x 'frame-layout))
(define (make-frame-layout size align header params slots ptr raw val)
  (list 'frame-layout
        (list 'size size)
        (list 'align align)
        (list 'header header)
        (list 'params params)
        (list 'slots slots)
        (list 'ptr ptr)
        (list 'raw raw)
        (list 'val val)))
(define (frame-layout-size l) (field l 'size))
(define (frame-layout-align l) (field l 'align))
(define (frame-layout-header l) (field l 'header))
(define (frame-layout-params l) (field l 'params))
(define (frame-layout-slots l) (field l 'slots))
(define (frame-layout-ptr l) (field l 'ptr))
(define (frame-layout-raw l) (field l 'raw))
(define (frame-layout-val l) (field l 'val))

(define (frame-layout-slot-offset l slot-id)
  (define p (assv slot-id (frame-layout-slots l)))
  (and p (cadr p)))

(define (frame-layout-param-offset l index)
  (define p (assv index (frame-layout-params l)))
  (and p (cadr p)))

(define (layout? x) (tagged? x 'layout))

(define (align-up n a)
  (if (zero? a) n (* a (quotient (+ n (sub1 a)) a))))

(define (slot-type! s)
  (define t (core-slot-type s))
  (when (memq t '(void never))
    (raise-arguments-error 'frame
                           "void/never slot cannot be laid out"
                           "slot" (core-slot-id s)
                           "type" t))
  t)

;; Slot region (rt-abi §3.2/§3.4):
;;   kind ptr            -> ptr region (ABI seam; rt normally empty)
;;   kind sret           -> raw region (hidden sret is a raw pointer)
;;   type val            -> value region (opaque value slot)
;;   everything else     -> raw region
(define (slot-region s)
  (cond
    [(eq? (core-slot-kind s) 'ptr) 'ptr]
    [(eq? (core-slot-kind s) 'sret) 'raw]
    [(type-value? (core-slot-type s)) 'val]
    [else 'raw]))

(define (slot-size s region)
  (define t (slot-type! s))
  (case region
    [(ptr val) 8]
    [else (if (type-aggregate? t) (type-size t) (type-width t))]))

(define (slot-align s region)
  (define t (slot-type! s))
  (case region
    [(ptr val) 8]
    [else (max 1 (type-align t))]))

(define (ordered-slots slots params)
  (define param-ids (map core-param-slot params))
  (define slot-by-id (make-hash))
  (for ([s (in-list slots)])
    (hash-set! slot-by-id (core-slot-id s) s))
  (for ([id (in-list param-ids)])
    (unless (hash-has-key? slot-by-id id)
      (raise-arguments-error 'frame
                             "parameter slot does not exist"
                             "slot" id)))
  (append
   (for/list ([id (in-list param-ids)]) (hash-ref slot-by-id id))
   (for/list ([s (in-list slots)]
              #:unless (memv (core-slot-id s) param-ids))
     s)))

(define (region-slots ordered region)
  (for/list ([s (in-list ordered)] #:when (eq? (slot-region s) region)) s))

(define (frame-fun fun)
  (define slots (core-fun-slots fun))
  (define params (core-fun-params fun))
  (define ordered (ordered-slots slots params))

  (define ptr-slots (region-slots ordered 'ptr))
  (define raw-slots (region-slots ordered 'raw))
  (define val-slots (region-slots ordered 'val))

  (define offsets (make-hash))

  ;; ptr region: 8 bytes per slot
  (define ptr-base (align-up frame-header-size 8))
  (for ([s (in-list ptr-slots)] [i (in-naturals)])
    (hash-set! offsets (core-slot-id s) (+ ptr-base (* 8 i))))
  (define ptr-end (+ ptr-base (* 8 (length ptr-slots))))

  ;; raw region: align base to max(8, raw field alignment), then each slot
  (define raw-max-align
    (for/fold ([m frame-min-align]) ([s (in-list raw-slots)])
      (max m (slot-align s 'raw))))
  (define raw-base (align-up ptr-end raw-max-align))
  (define raw-end
    (for/fold ([cursor raw-base]) ([s (in-list raw-slots)])
      (define a (slot-align s 'raw))
      (define at (align-up cursor a))
      (hash-set! offsets (core-slot-id s) at)
      (+ at (slot-size s 'raw))))
  (define raw-size (- raw-end raw-base))
  (define raw-count (quotient (+ raw-size 7) 8))

  ;; value region: 8 bytes per val slot
  (define val-base (align-up raw-end 8))
  (for ([s (in-list val-slots)] [i (in-naturals)])
    (hash-set! offsets (core-slot-id s) (+ val-base (* 8 i))))
  (define val-count (length val-slots))

  (define end (max frame-header-size (+ val-base (* 8 val-count))))
  (define align
    (for/fold ([m frame-min-align]) ([s (in-list ordered)])
      (max m (slot-align s (slot-region s)))))
  (define size (align-up end align))

  (define param-entries
    (for/list ([p (in-list params)] [i (in-naturals)])
      (define id (core-param-slot p))
      (define slot (findf (lambda (x) (= id (core-slot-id x))) slots))
      (define region (slot-region slot))
      (define kind
        (cond
          [(eq? (core-slot-kind slot) 'sret) 'sret]
          [(eq? region 'raw) 'raw]
          [(eq? region 'val) 'value]
          [else 'ptr]))
      (define width (if (eq? kind 'sret) 8 (slot-size slot region)))
      (define al (if (eq? kind 'sret) 8 (slot-align slot region)))
      (list i (hash-ref offsets id) kind width al)))

  (define slot-offsets
    (for/list ([s (in-list (sort slots < #:key core-slot-id))])
      (list (core-slot-id s) (hash-ref offsets (core-slot-id s)))))

  (make-frame-layout size align frame-header-size
                     param-entries
                     slot-offsets
                     (list ptr-base (length ptr-slots))
                     (list raw-base raw-size raw-count)
                     (list val-base val-count)))

;; ---------------------------------------------------------------------------
;; ABI layout descriptor projection (rt-abi §4.3)

(define (frame-layout->layout fl)
  (define params (frame-layout-params fl))
  (define ptr (frame-layout-ptr fl))
  (define raw (frame-layout-raw fl))
  (define val (frame-layout-val fl))
  (define n-param
    (for/sum ([p (in-list params)])
      (if (eq? (caddr p) 'sret) 0 1)))
  (define sret?
    (for/or ([p (in-list params)]) (eq? (caddr p) 'sret)))
  (define all-value-init? (and (= (cadr ptr) 0) (= (cadr val) 0)))
  (define has-raw? (> (cadr raw) 0))
  (list 'layout
        (list 'size (frame-layout-size fl))
        (list 'align (frame-layout-align fl))
        (list 'ptr ptr)
        (list 'raw raw)
        (list 'val val)
        (list 'n-param n-param)
        (list 'params params)
        (list 'flags
              (list 'sret? sret?)
              (list 'all-value-init? all-value-init?)
              (list 'has-raw? has-raw?))))

;; ---------------------------------------------------------------------------
;; module frame map

(define (frame-map? x) (tagged? x 'frame-map))
(define (make-frame-map entries) (list 'frame-map entries))
(define (frame-map-entries m) (cadr m))
(define (frame-map-layout m label)
  (define p (assoc label (frame-map-entries m)))
  (and p (cadr p)))

(define (frame-module module)
  (make-frame-map
   (for/list ([f (in-list (core-module-funs module))])
     (list (core-fun-label f) (frame-fun f)))))
