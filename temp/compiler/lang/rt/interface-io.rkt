#lang racket/base

;; Versioned serialization for rt-interface artifacts.
;;
;; The on-disk/file form is the deterministic printable datum produced by
;; `rt-interface->datum`; this adapter is the explicit serialization boundary.
;; Core passes continue to consume the structs from interface.rkt.

(provide rt-interface->bytes
         bytes->rt-interface
         write-rt-interface
         read-rt-interface)

(require racket/list
         racket/match
         racket/port
         racket/vector
         "../../common/api.rkt"
         "types.rkt"
         "interface.rkt")
(require (only-in "../../abi/raw.rkt" raw-abi-version))

(define (rt-interface->bytes iface)
  (with-output-to-bytes
    (lambda () (write (rt-interface->datum iface)))))

(define (decode-type d who)
  (cond
    [(symbol? d)
     (unless (rt-type? d)
       (error who "unknown rt primitive type in interface: ~s" d))
     d]
    [(and (pair? d) (symbol? (car d)))
     (case (car d)
       [(ptr)
        (unless (= (length d) 2) (error who "malformed ptr type: ~s" d))
        (ptr-type (decode-type (cadr d) who))]
       [(array)
        (unless (and (= (length d) 3)
                     (exact-integer? (caddr d))
                     (> (caddr d) 0))
          (error who "malformed array type: ~s" d))
        (array-type (decode-type (cadr d) who) (caddr d))]
       [(lambda-ptr)
        (unless (>= (length d) 3)
          (error who "malformed lambda-ptr type: ~s" d))
        (define params (cadr d))
        (unless (list? params)
          (error who "malformed lambda-ptr params: ~s" params))
        (lambda-ptr-type (for/vector ([p (in-list params)])
                           (decode-type p who))
                         (decode-type (caddr d) who))]
       [(struct)
        (unless (and (= (length d) 2) (symbol? (cadr d)))
          (error who "malformed struct type: ~s" d))
        (struct-type (cadr d))]
       [else (error who "unknown compound rt type in interface: ~s" d)])]
    [else (error who "malformed rt type in interface: ~s" d)]))

(define (label-chain? x)
  (or (symbol? x)
      (and (pair? x)
           (andmap (lambda (p) (or (symbol? p) (exact-integer? p))) x))))

(define (require-form d tag who)
  (unless (and (pair? d) (eq? (car d) tag))
    (error who "expected ~a form, got ~s" tag d))
  d)

(define (field-list d expected who)
  (unless (= (length d) expected)
    (error who "expected ~a fields for ~a, got ~a" (sub1 expected) (car d)
           (sub1 (length d))))
  (cdr d))

(define (decode-platform d who)
  (define f (field-list (require-form d 'platform who) 6 who))
  (match-define (list profile word frame-header frame-align param-slot) f)
  (unless (symbol? profile) (error who "platform profile must be a symbol"))
  (for ([x (in-list (list word frame-header frame-align param-slot))]
        [label (in-list '(word-bytes frame-header-bytes frame-alignment
                          param-slot-bytes))])
    (unless (and (exact-integer? x) (positive? x))
      (error who "platform ~a must be a positive integer, got ~s" label x)))
  (rt-interface-platform profile word frame-header frame-align param-slot))

(define (decode-param d who)
  (define f (field-list (require-form d 'param who) 8 who))
  (match-define (list index name type width align slot-offset slot-width) f)
  (unless (and (exact-integer? index) (>= index 0))
    (error who "param index must be nonnegative integer"))
  (unless (symbol? name) (error who "param name must be a symbol"))
  (unless (and (or (not width) (and (exact-integer? width) (>= width 0)))
               (or (not align) (and (exact-integer? align) (positive? align))))
    (error who "param width/align malformed"))
  (unless (and (exact-integer? slot-offset) (>= slot-offset 0)
               (exact-integer? slot-width) (positive? slot-width))
    (error who "param slot offset/width malformed"))
  (rt-interface-param index name (decode-type type who)
                      width align slot-offset slot-width))

(define (decode-return d who)
  (define f (field-list (require-form d 'return who) 5 who))
  (match-define (list class type width align) f)
  (unless (memq class '(void raw))
    (error who "unsupported return class: ~s" class))
  (unless (and (exact-integer? width) (>= width 0)
               (exact-integer? align) (positive? align))
    (error who "return width/align malformed"))
  (rt-interface-return class (decode-type type who) width align))

(define (decode-function d who)
  (define f (field-list (require-form d 'function who) 7 who))
  (match-define (list binding-id link-label params ret frame-size frame-align) f)
  (unless (symbol? binding-id) (error who "function binding-id must be a symbol"))
  (unless (label-chain? link-label) (error who "function link-label malformed"))
  (unless (list? params) (error who "function params must be a list"))
  (define decoded-params
    (for/vector ([p (in-list params)] [i (in-naturals)])
      (define dp (decode-param p who))
      (unless (= (rt-interface-param-index dp) i)
        (error who "function ~a param index ~a out of order"
               binding-id (rt-interface-param-index dp)))
      dp))
  (unless (and (exact-integer? frame-size) (>= frame-size 0)
               (exact-integer? frame-align) (positive? frame-align))
    (error who "function frame size/align malformed"))
  (rt-interface-function binding-id link-label decoded-params
                         (decode-return ret who)
                         frame-size frame-align))

(define (decode-global d who)
  (define f (field-list (require-form d 'global who) 8 who))
  (match-define (list binding-id link-label type size align section mutable?) f)
  (unless (symbol? binding-id) (error who "global binding-id must be a symbol"))
  (unless (label-chain? link-label) (error who "global link-label malformed"))
  (unless (and (exact-integer? size) (>= size 0)
               (exact-integer? align) (positive? align))
    (error who "global size/align malformed"))
  (unless (memq section '(data bss))
    (error who "global section must be data or bss, got ~s" section))
  (unless (boolean? mutable?)
    (error who "global mutable? must be boolean"))
  (rt-interface-global binding-id link-label (decode-type type who)
                       size align section mutable?))

(define (decode-export d who)
  (define f (field-list (require-form d 'export who) 4 who))
  (match-define (list name binding-id kind) f)
  (unless (symbol? name) (error who "export name must be a symbol"))
  (unless (symbol? binding-id)
    (error who "export binding-id must be a symbol"))
  (unless (memq kind '(function global))
    (error who "export kind must be function or global, got ~s" kind))
  (rt-interface-export name binding-id kind))

(define (decode-module d who)
  (define f (field-list (require-form d 'module who) 5 who))
  (match-define (list path init-label deps exports) f)
  (define path* (if (module-path? path) path (datum->module-path path)))
  (unless (label-chain? init-label)
    (error who "module init-label malformed"))
  (unless (list? deps) (error who "module dependencies must be a list"))
  (define dep-paths
    (for/vector ([p (in-list deps)])
      (if (module-path? p) p (datum->module-path p))))
  (unless (list? exports) (error who "module exports must be a list"))
  (rt-interface-module path* init-label dep-paths
                       (for/vector ([e (in-list exports)])
                         (decode-export e who))))

(define (bytes->rt-interface bytes
                             [who 'bytes->rt-interface])
  (define datum
    (with-handlers ([exn:fail? (lambda (e)
                                 (error who "cannot read interface datum: ~a"
                                        (exn-message e)))])
      (parameterize ([read-accept-reader #f]
                     [read-accept-lang #f])
        (read (open-input-bytes bytes)))))
  (unless (and (list? datum) (eq? (car datum) 'rt-interface))
    (error who "expected rt-interface datum"))
  (define fields (cdr datum))
  ;; version tag is first, abi-version second, platform third, etc.
  (unless (list? fields)
    (error who "malformed rt-interface fields"))
  (define version-entry
    (for/first ([x (in-list fields)]
                #:when (and (pair? x) (eq? (car x) 'version)))
      x))
  (unless version-entry (error who "missing version field"))
  (define version (cadr version-entry))
  (unless (eq? version rt-interface-schema-version)
    (error who "unsupported rt-interface version: ~s" version))
  (define abi-entry
    (for/first ([x (in-list fields)]
                #:when (and (pair? x) (eq? (car x) 'abi-version)))
      x))
  (unless abi-entry (error who "missing abi-version field"))
  (define abi-version (cadr abi-entry))
  (unless (eq? abi-version raw-abi-version)
    (error who "unsupported rt raw ABI version: ~s" abi-version))
  (define (find-entry tag)
    (define x (for/first ([f (in-list fields)]
                          #:when (and (pair? f) (eq? (car f) tag)))
                f))
    (unless x (error who "missing ~a field" tag))
    x)
  (define platform (decode-platform (find-entry 'platform) who))
  (define entry (cadr (find-entry 'entry)))
  (unless (symbol? entry) (error who "entry must be a symbol"))
  (define module-rows (cadr (find-entry 'modules)))
  (define function-rows (cadr (find-entry 'functions)))
  (define global-rows (cadr (find-entry 'globals)))
  (unless (list? module-rows) (error who "modules field must be a list"))
  (unless (list? function-rows) (error who "functions field must be a list"))
  (unless (list? global-rows) (error who "globals field must be a list"))
  (define modules
    (for/vector ([m (in-list module-rows)]) (decode-module m who)))
  (define functions
    (for/vector ([f (in-list function-rows)]) (decode-function f who)))
  (define globals
    (for/vector ([g (in-list global-rows)]) (decode-global g who)))
  ;; cross-reference integrity and duplicate checks
  (define fn-ids (make-hasheq))
  (for ([f (in-vector functions)])
    (define id (rt-interface-function-binding-id f))
    (when (hash-has-key? fn-ids id)
      (error who "duplicate function binding-id in interface: ~a" id))
    (hash-set! fn-ids id #t))
  (define global-ids (make-hasheq))
  (for ([g (in-vector globals)])
    (define id (rt-interface-global-binding-id g))
    (when (hash-has-key? global-ids id)
      (error who "duplicate global binding-id in interface: ~a" id))
    (hash-set! global-ids id #t))
  (define seen-modules (make-hash))
  (for ([m (in-vector modules)])
    (define p (rt-interface-module-path m))
    (when (hash-has-key? seen-modules (module-path-key p))
      (error who "duplicate module in interface: ~a"
             (module-path->datum p)))
    (hash-set! seen-modules (module-path-key p) #t)
    (for ([e (in-vector (rt-interface-module-exports m))])
      (define id (rt-interface-export-binding-id e))
      (define kind (rt-interface-export-kind e))
      (case kind
        [(function)
         (unless (hash-has-key? fn-ids id)
           (error who "export ~a references unknown function ~a"
                  (rt-interface-export-name e) id))]
        [(global)
         (unless (hash-has-key? global-ids id)
           (error who "export ~a references unknown global ~a"
                  (rt-interface-export-name e) id))])))
  (unless (hash-has-key? fn-ids entry)
    (error who "interface entry ~a is not a known function" entry))
  (rt-interface rt-interface-schema-version abi-version platform entry
                modules functions globals))

(define (write-rt-interface iface path)
  (call-with-output-file path #:exists 'truncate/replace
    (lambda (o) (write-bytes (rt-interface->bytes iface) o))))

(define (read-rt-interface path)
  (bytes->rt-interface (call-with-input-file path port->bytes)
                       'read-rt-interface))
