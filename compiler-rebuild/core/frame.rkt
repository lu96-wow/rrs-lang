#lang racket/base

;; Frame layout for final core IR.
;;
;;   header 24 bytes: [0] return address, [8] layout pointer, [16] parent seg
;;   raw region:       params (signature order), then other slots in fun order
;;   value region:     val slots, 8 bytes each
;;   size:             16-byte aligned
;;
;; Slot identity is stable; this pass only assigns offsets.  The caller uses
;; `frame-layout-param-offset` to write arguments into the callee frame.

(provide frame-layout?
         make-frame-layout
         frame-layout-size
         frame-layout-align
         frame-layout-header
         frame-layout-params
         frame-layout-slots
         frame-layout-raw
         frame-layout-val
         frame-layout-slot-offset
         frame-layout-param-offset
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
(define frame-align 16)

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

(define (frame-layout? x) (tagged? x 'frame-layout))
(define (make-frame-layout size align header params slots raw val)
  (list 'frame-layout
        (list 'size size)
        (list 'align align)
        (list 'header header)
        (list 'params params)
        (list 'slots slots)
        (list 'raw raw)
        (list 'val val)))
(define (frame-layout-size l) (field l 'size))
(define (frame-layout-align l) (field l 'align))
(define (frame-layout-header l) (field l 'header))
(define (frame-layout-params l) (field l 'params))
(define (frame-layout-slots l) (field l 'slots))
(define (frame-layout-raw l) (field l 'raw))
(define (frame-layout-val l) (field l 'val))

(define (frame-layout-slot-offset l slot-id)
  (define p (assv slot-id (frame-layout-slots l)))
  (and p (cadr p)))

(define (frame-layout-param-offset l index)
  (define p (assv index (frame-layout-params l)))
  (and p (cadr p)))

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

(define (frame-fun fun)
  (define slots (core-fun-slots fun))
  (define params (core-fun-params fun))
  (define param-ids (map core-param-slot params))
  (define slot-by-id (make-hash))
  (for ([s (in-list slots)])
    (hash-set! slot-by-id (core-slot-id s) s))
  (for ([id (in-list param-ids)])
    (unless (hash-has-key? slot-by-id id)
      (raise-arguments-error 'frame
                             "parameter slot does not exist"
                             "slot" id)))
  ;; Params first, in signature order; then the remaining slots in fun order.
  (define ordered
    (append
     (for/list ([id (in-list param-ids)])
       (hash-ref slot-by-id id))
     (for/list ([s (in-list slots)]
                #:unless (memv (core-slot-id s) param-ids))
       s)))

  (define raw-slots '())
  (define val-slots '())
  (define offsets (make-hash))
  (define raw-cursor frame-header-size)
  (for ([s (in-list ordered)])
    (define t (slot-type! s))
    (define id (core-slot-id s))
    (cond
      [(eq? t 'val)
       (set! val-slots (append val-slots (list s)))]
      [else
       (define a (max 1 (type-align t)))
       (define size (type-size t))
       (set! raw-cursor (align-up raw-cursor a))
       (hash-set! offsets id raw-cursor)
       (set! raw-cursor (+ raw-cursor size))
       (set! raw-slots (append raw-slots (list s)))]))

  (define val-base (align-up raw-cursor 8))
  (for ([s (in-list val-slots)] [i (in-naturals)])
    (hash-set! offsets (core-slot-id s) (+ val-base (* 8 i))))

  (define raw-size (- raw-cursor frame-header-size))
  (define val-size (* 8 (length val-slots)))
  (define end (+ val-base val-size))
  (define size (align-up (max frame-header-size end) frame-align))

  (define param-offsets
    (for/list ([id (in-list param-ids)] [i (in-naturals)])
      (list i (hash-ref offsets id))))
  (define slot-offsets
    (for/list ([s (in-list (sort slots < #:key core-slot-id))])
      (list (core-slot-id s) (hash-ref offsets (core-slot-id s)))))

  (make-frame-layout size frame-align frame-header-size
                     param-offsets
                     slot-offsets
                     (list frame-header-size raw-size (length raw-slots))
                     (list val-base val-size (length val-slots))))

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
