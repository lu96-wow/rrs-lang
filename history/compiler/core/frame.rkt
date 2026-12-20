#lang racket/base

;; Frame layout for final core IR (rt-abi §4).
;;
;; rt has no GC.  A frame is a single raw slot area; `val` is an opaque
;; 8-byte word, not a traced pointer.  The 24-byte header is kept for the
;; shared stack/call skeleton:
;;
;;   [0]  return address
;;   [8]  no-scan / reserved marker (rt writes 0)
;;   [16] parent segment offset
;;
;; Compile-time shape:
;;
;;   (frame-layout
;;     (size n) (align n) (header 24)
;;     (params ((i offset kind width align) ...))
;;     (slots ((slot-id offset) ...)))
;;
;; `kind` for params is raw | sret.  Slot identity is stable; this pass only
;; assigns offsets.  There is no GC layout descriptor in the rt trunk.

(provide frame-layout?
         make-frame-layout
         make-scheme-frame-layout
         frame-layout-size
         frame-layout-align
         frame-layout-header
         frame-layout-n-param
         frame-layout-params
         frame-layout-slots
         frame-layout-flags
         frame-layout-scheme?
         frame-layout-slot-offset
         frame-layout-param-offset
         frame-fun
         frame-map?
         make-frame-map
         frame-map-entries
         frame-map-layout
         frame-map-live-maps
         frame-map-code-desc
         frame-map-scheme?
         frame-module)

(require racket/list
         "../common/sexp.rkt"
         "ir.rkt"
         "types.rkt"
         "scheme-live-map.rkt")

(define frame-header-size 24)
(define frame-min-align 8)


(define (frame-layout? x) (tagged-list? x 'frame-layout))
(define (make-frame-layout size align header params slots)
  (list 'frame-layout
        (list 'size size)
        (list 'align align)
        (list 'header header)
        (list 'params params)
        (list 'slots slots)))
(define (make-scheme-frame-layout size align n-param params slots flags)
  (list 'frame-layout
        (list 'size size)
        (list 'align align)
        (list 'header 16)
        (list 'n-param n-param)
        (list 'params params)
        (list 'slots slots)
        (list 'flags flags)))
(define (frame-layout-size l) (tagged-field l 'size))
(define (frame-layout-align l) (tagged-field l 'align))
(define (frame-layout-header l) (tagged-field l 'header))
(define (frame-layout-n-param l)
  (let ([p (assq 'n-param (cdr l))]) (and p (cadr p))))
(define (frame-layout-params l) (tagged-field l 'params))
(define (frame-layout-slots l) (tagged-field l 'slots))
(define (frame-layout-flags l)
  (let ([p (assq 'flags (cdr l))]) (and p (cadr p))))
(define (frame-layout-scheme? l)
  (equal? (frame-layout-header l) 16))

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

(define (slot-size s)
  (define t (slot-type! s))
  (if (type-aggregate? t) (type-size t) (type-width t)))

(define (slot-align s)
  (define t (slot-type! s))
  (max 1 (type-align t)))

(define (slot-table slots)
  (for/hash ([s (in-list slots)])
    (values (core-slot-id s) s)))

(define (ordered-slots slots params slot-by-id)
  (define param-ids (map core-param-slot params))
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

;; ---------------------------------------------------------------------------
;; scheme 16-byte-header frame layout
;;
;; Slots are ordered params-first (signature order) then by remaining slot
;; order.  Slot kind is raw/value/ptr and is carried into the code-side layout.

(define (scheme-slot-size s)
  (define t (slot-type! s))
  (if (type-aggregate? t) (type-size t) (type-width t)))

(define (scheme-slot-kind! s)
  (define k (core-slot-kind s))
  (unless (memq k '(raw value ptr))
    (raise-arguments-error 'frame
                           "scheme slot kind must be raw/value/ptr"
                           "slot" (core-slot-id s)
                           "kind" k))
  k)

(define (scheme-frame-fun fun)
  (define slots (core-fun-slots fun))
  (define params (core-fun-params fun))
  (define slot-by-id (slot-table slots))
  (define ordered (ordered-slots slots params slot-by-id))
  (define offsets (make-hash))
  (define end
    (for/fold ([cursor 16]) ([s (in-list ordered)])
      (define a (slot-align s))
      (define at (align-up cursor a))
      (hash-set! offsets (core-slot-id s) at)
      (+ at (scheme-slot-size s))))
  (define align
    (for/fold ([m frame-min-align]) ([s (in-list ordered)])
      (max m (slot-align s))))
  (define size (align-up (max 16 end) align))
  (define param-entries
    (for/list ([p (in-list params)] [i (in-naturals)])
      (define id (core-param-slot p))
      (define slot (hash-ref slot-by-id id))
      (define kind (scheme-slot-kind! slot))
      (list i (hash-ref offsets id) kind
            (scheme-slot-size slot) (slot-align slot))))
  (define slot-entries
    (for/list ([s (in-list (sort slots < #:key core-slot-id))])
      (list (core-slot-id s)
            (hash-ref offsets (core-slot-id s))
            (scheme-slot-kind! s)
            (scheme-slot-size s)
            (slot-align s))))
  (make-scheme-frame-layout size align (length params)
                            param-entries slot-entries '(scheme)))

(define (frame-fun fun)
  (if (core-fun-scheme? fun)
      (scheme-frame-fun fun)
      (frame-fun-rt fun)))

(define (frame-fun-rt fun)
  (define slots (core-fun-slots fun))
  (define params (core-fun-params fun))
  (define slot-by-id (slot-table slots))
  (define ordered (ordered-slots slots params slot-by-id))
  (define offsets (make-hash))

  ;; All slots are raw storage, laid out in deterministic order:
  ;; params first (signature order), then remaining slots (fun slot order).
  (define end
    (for/fold ([cursor frame-header-size]) ([s (in-list ordered)])
      (define a (slot-align s))
      (define at (align-up cursor a))
      (hash-set! offsets (core-slot-id s) at)
      (+ at (slot-size s))))

  (define align
    (for/fold ([m frame-min-align]) ([s (in-list ordered)])
      (max m (slot-align s))))
  (define size (align-up (max frame-header-size end) align))

  (define param-entries
    (for/list ([p (in-list params)] [i (in-naturals)])
      (define id (core-param-slot p))
      (define slot (hash-ref slot-by-id id))
      (define kind
        (if (eq? (core-slot-kind slot) 'sret) 'sret 'raw))
      (list i
            (hash-ref offsets id)
            kind
            (slot-size slot)
            (slot-align slot))))

  (define slot-offsets
    (for/list ([s (in-list (sort slots < #:key core-slot-id))])
      (list (core-slot-id s) (hash-ref offsets (core-slot-id s)))))

  (make-frame-layout size align frame-header-size param-entries slot-offsets))

;; ---------------------------------------------------------------------------
;; module frame map

(define (frame-map? x) (tagged-list? x 'frame-map))
(define (make-frame-map entries) (list 'frame-map entries))
(define (frame-map-entries m) (cadr m))
(define (frame-map-layout m label)
  (define p (assoc label (frame-map-entries m)))
  (and p (cadr p)))
(define (frame-map-live-maps m label)
  (define p (assoc label (frame-map-entries m)))
  (and p (>= (length p) 3) (caddr p)))
(define (frame-map-code-desc m label)
  (define p (assoc label (frame-map-entries m)))
  (and p (>= (length p) 4) (cadddr p)))
(define (frame-map-scheme? m)
  (for/or ([e (in-list (frame-map-entries m))]) (>= (length e) 4)))

(define (frame-module module)
  (make-frame-map
   (for/list ([f (in-list (core-module-funs module))])
     (define label (core-fun-label f))
     (define layout (frame-fun f))
     (if (core-fun-scheme? f)
         (let* ([live-maps (scheme-live-maps-for-fun f layout)]
                [code-desc (scheme-code-desc-for-fun f layout live-maps)])
           (list label layout live-maps code-desc))
         (list label layout)))))
