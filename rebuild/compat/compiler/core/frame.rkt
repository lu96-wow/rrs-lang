#lang racket/base

;; Generic frame layout for final core IR.
;;
;; The engine only understands the common frame-layout shape:
;;   (frame-layout (size n) (align n) (header h)
;;                 (params ((i offset kind width align) ...))
;;                 (slots ((slot-id offset) ...)))
;;
;; World-specific policy (header size, how slot kinds map to param kinds, and
;; any extra profile metadata) belongs to a profile's
;; `abi-profile.frame-layout-builder`.

(provide frame-layout?
         make-frame-layout
         frame-layout-size
         frame-layout-align
         frame-layout-header
         frame-layout-n-param
         frame-layout-params
         frame-layout-slots
         frame-layout-slot-offset
         frame-layout-param-offset
         frame-fun-raw
         frame-fun/profile
         frame-map?
         make-frame-map
         frame-map-entries
         frame-map-layout
         frame-module/profile)

(require racket/list
         "../common/sexp.rkt"
         "ir.rkt"
         "types.rkt"
         "profile.rkt")

(define frame-min-align 8)

(define (frame-layout? x) (tagged-list? x 'frame-layout))
(define (make-frame-layout size align header params slots)
  (list 'frame-layout
        (list 'size size)
        (list 'align align)
        (list 'header header)
        (list 'params params)
        (list 'slots slots)))
(define (frame-layout-size l) (tagged-field l 'size))
(define (frame-layout-align l) (tagged-field l 'align))
(define (frame-layout-header l) (tagged-field l 'header))
(define (frame-layout-n-param l)
  (define p (assq 'n-param (cdr l)))
  (and p (cadr p)))
(define (frame-layout-params l) (tagged-field l 'params))
(define (frame-layout-slots l) (tagged-field l 'slots))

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

;; Raw-slot frame layout used by profiles without traced slot kinds.
;; `header-size` and `param-kind-fn` are the profile-supplied policy.
(define (frame-fun-raw fun header-size
                      #:param-kind [param-kind (lambda (slot) 'raw)])
  (define slots (core-fun-slots fun))
  (define params (core-fun-params fun))
  (define slot-by-id (slot-table slots))
  (define ordered (ordered-slots slots params slot-by-id))
  (define offsets (make-hash))
  (define end
    (for/fold ([cursor header-size]) ([s (in-list ordered)])
      (define a (slot-align s))
      (define at (align-up cursor a))
      (hash-set! offsets (core-slot-id s) at)
      (+ at (slot-size s))))
  (define align
    (for/fold ([m frame-min-align]) ([s (in-list ordered)])
      (max m (slot-align s))))
  (define size (align-up (max header-size end) align))
  (define param-entries
    (for/list ([p (in-list params)] [i (in-naturals)])
      (define id (core-param-slot p))
      (define slot (hash-ref slot-by-id id))
      (list i
            (hash-ref offsets id)
            (param-kind slot)
            (slot-size slot)
            (slot-align slot))))
  (define slot-offsets
    (for/list ([s (in-list (sort slots < #:key core-slot-id))])
      (list (core-slot-id s) (hash-ref offsets (core-slot-id s)))))
  (make-frame-layout size align header-size param-entries slot-offsets))

(define (frame-fun/profile profile fun)
  (define abi (backend-profile-abi profile))
  ((abi-profile-frame-layout-builder abi) fun))

;; ---------------------------------------------------------------------------
;; module frame map

(define (frame-map? x) (tagged-list? x 'frame-map))
(define (make-frame-map entries) (list 'frame-map entries))
(define (frame-map-entries m) (cadr m))
(define (frame-map-layout m label)
  (define p (assoc label (frame-map-entries m)))
  (and p (cadr p)))

(define (frame-module/profile profile module)
  (make-frame-map
   (for/list ([f (in-list (core-module-funs module))])
     (define label (core-fun-label f))
     (define layout (frame-fun/profile profile f))
     (list label layout))))
