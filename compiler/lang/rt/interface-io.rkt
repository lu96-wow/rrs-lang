#lang racket/base

;; Versioned serialization for rt-interface artifacts.
;;
;; The file form is the deterministic datum produced by `rt-interface->datum`.
;; Decoding validates versions, duplicate IDs, export references, module
;; dependencies and cycles before reconstructing the typed struct.

(provide rt-interface->bytes
         bytes->rt-interface
         write-rt-interface
         read-rt-interface)

(require racket/list
         racket/match
         racket/port
         racket/vector
         "../../common/api.rkt"
         "../../abi/raw.rkt"
         "declarations.rkt"
         "types.rkt"
         "interface.rkt"
         "diagnostic.rkt")

(define (interface-io-error who fmt . args)
  (rt-error who (apply format fmt args)
            (origin (if (symbol? who) who 'rt-interface-io) 'interface-io #f)))

(define (rt-interface->bytes iface)
  (with-output-to-bytes
    (lambda () (write (rt-interface->datum iface)))))

(define (require-form d tag who)
  (unless (and (pair? d) (eq? (car d) tag))
    (interface-io-error who "expected ~a form, got ~s" tag d))
  d)

(define (field-list d expected who)
  (unless (and (list? d) (= (length d) expected))
    (interface-io-error who "expected ~a fields for ~a, got ~s"
           (sub1 expected) (if (pair? d) (car d) d) d))
  (cdr d))

(define (decode-binding-id d who)
  (define f (field-list (require-form d 'binding-id who) 4 who))
  (match-define (list path phase sym) f)
  (unless (symbol? phase) (interface-io-error who "binding-id phase must be a symbol"))
  (unless (symbol? sym) (interface-io-error who "binding-id symbol must be a symbol"))
  (binding-id (datum->module-path path) phase sym))

(define (decode-type d who)
  (cond
    [(symbol? d)
     (unless (rt-type? d) (interface-io-error who "unknown rt type: ~s" d))
     d]
    [(and (pair? d) (symbol? (car d)))
     (case (car d)
       [(ptr)
        (unless (= (length d) 2) (interface-io-error who "malformed ptr type: ~s" d))
        (ptr-type (decode-type (cadr d) who))]
       [(array)
        (unless (and (= (length d) 3)
                     (exact-integer? (caddr d))
                     (> (caddr d) 0))
          (interface-io-error who "malformed array type: ~s" d))
        (array-type (decode-type (cadr d) who) (caddr d))]
       [(lambda-ptr)
        (unless (>= (length d) 3)
          (interface-io-error who "malformed lambda-ptr type: ~s" d))
        (define params (cadr d))
        (unless (list? params)
          (interface-io-error who "malformed lambda-ptr params: ~s" params))
        (lambda-ptr-type
         (for/vector ([p (in-list params)]) (decode-type p who))
         (decode-type (caddr d) who))]
       [(struct)
        (unless (= (length d) 2)
          (interface-io-error who "malformed struct type: ~s" d))
        (struct-type (type-id (decode-binding-id (cadr d) who)))]
       [else (interface-io-error who "unknown compound rt type: ~s" d)])]
    [else (interface-io-error who "malformed rt type: ~s" d)]))

(define (decode-platform d who)
  (define f (field-list (require-form d 'platform who) 6 who))
  (match-define (list profile word header align param-slot) f)
  (unless (symbol? profile) (interface-io-error who "platform profile must be a symbol"))
  (for ([x (in-list (list word header align param-slot))]
        [label (in-list '(word-bytes frame-header-bytes frame-alignment
                          param-slot-bytes))])
    (unless (and (exact-integer? x) (positive? x))
      (interface-io-error who "platform ~a must be positive integer, got ~s" label x)))
  (rt-interface-platform profile word header align param-slot))

(define (decode-param d who)
  (define f (field-list (require-form d 'param who) 9 who))
  (match-define (list index name type kind width align slot-offset slot-width) f)
  (unless (and (exact-integer? index) (>= index 0))
    (interface-io-error who "param index must be nonnegative"))
  (unless (symbol? name) (interface-io-error who "param name must be a symbol"))
  (unless (memq kind '(raw aggregate sret))
    (interface-io-error who "param kind invalid: ~s" kind))
  (unless (and (exact-integer? width) (>= width 0)
               (exact-integer? align) (positive? align)
               (exact-integer? slot-offset) (>= slot-offset 0)
               (exact-integer? slot-width) (> slot-width 0))
    (interface-io-error who "param width/align/slot malformed: ~s" d))
  (rt-interface-param index name (decode-type type who) kind
                      width align slot-offset slot-width))

(define (decode-return d who)
  (define f (field-list (require-form d 'return who) 5 who))
  (match-define (list class type width align) f)
  (unless (memq class '(void raw sret never))
    (interface-io-error who "return class invalid: ~s" class))
  (unless (and (exact-integer? width) (>= width 0)
               (exact-integer? align) (positive? align))
    (interface-io-error who "return width/align malformed"))
  (rt-interface-return class (decode-type type who) width align))

(define (decode-function d who)
  (define f (field-list (require-form d 'function who) 7 who))
  (match-define (list binding-id-d link-label params ret fsize falign) f)
  (define bid (decode-binding-id binding-id-d who))
  (unless (or (symbol? link-label) (string? link-label))
    (interface-io-error who "function link-label malformed: ~s" link-label))
  (unless (list? params) (interface-io-error who "function params must be a list"))
  (define pvec
    (for/vector ([p (in-list params)] [i (in-naturals)])
      (define dp (decode-param p who))
      (unless (= (rt-interface-param-index dp) i)
        (interface-io-error who "function ~a param index ~a out of order" bid i))
      dp))
  (unless (and (exact-integer? fsize) (>= fsize 0)
               (exact-integer? falign) (positive? falign))
    (interface-io-error who "function frame size/align malformed"))
  (rt-interface-function bid link-label pvec
                         (decode-return ret who) fsize falign))

(define (decode-global d who)
  (define f (field-list (require-form d 'global who) 8 who))
  (match-define (list binding-id-d link-label type size align section mutable?) f)
  (define bid (decode-binding-id binding-id-d who))
  (unless (and (exact-integer? size) (>= size 0)
               (exact-integer? align) (positive? align))
    (interface-io-error who "global size/align malformed"))
  (unless (memq section '(data bss rodata))
    (interface-io-error who "global section invalid: ~s" section))
  (unless (boolean? mutable?) (interface-io-error who "global mutable? must be boolean"))
  (rt-interface-global bid link-label (decode-type type who)
                       size align section mutable?))

(define (decode-export d who)
  (define f (field-list (require-form d 'export who) 4 who))
  (match-define (list name bid kind) f)
  (unless (symbol? name) (interface-io-error who "export name must be a symbol"))
  (unless (memq kind '(function global type))
    (interface-io-error who "export kind invalid: ~s" kind))
  (rt-interface-export name (decode-binding-id bid who) kind))

(define (decode-module d who)
  (define f (field-list (require-form d 'module who) 5 who))
  (match-define (list path init-label deps exports) f)
  (unless (or (symbol? init-label) (string? init-label))
    (interface-io-error who "module init-label malformed"))
  (unless (list? deps) (interface-io-error who "module dependencies must be a list"))
  (unless (list? exports) (interface-io-error who "module exports must be a list"))
  (rt-interface-module
   (datum->module-path path)
   init-label
   (for/vector ([p (in-list deps)]) (datum->module-path p))
   (for/vector ([e (in-list exports)]) (decode-export e who))))

(define (check-module-deps modules who)
  (define by-key (make-hash))
  (for ([m (in-vector modules)])
    (define k (module-path-key (rt-interface-module-path m)))
    (when (hash-has-key? by-key k)
      (interface-io-error who "duplicate module: ~a"
             (module-path->datum (rt-interface-module-path m))))
    (hash-set! by-key k m))
  (for ([m (in-vector modules)])
    (for ([d (in-vector (rt-interface-module-dependencies m))])
      (unless (hash-has-key? by-key (module-path-key d))
        (interface-io-error who "module ~a depends on unknown module ~a"
               (module-path->datum (rt-interface-module-path m))
               (module-path->datum d)))))
  ;; cycle check (DFS colors)
  (define color (make-hash))
  (define (visit k path)
    (case (hash-ref color k 0)
      [(1) (interface-io-error who "module dependency cycle: ~a"
                  (map module-path->datum (reverse (cons k path))))]
      [(2) (void)]
      [else
       (hash-set! color k 1)
       (define m (hash-ref by-key k))
       (for ([d (in-vector (rt-interface-module-dependencies m))])
         (visit (module-path-key d) (cons k path)))
       (hash-set! color k 2)]))
  (for ([k (in-list (hash-keys by-key))])
    (visit k '())))

(define (bytes->rt-interface bytes [who 'bytes->rt-interface])
  (define datum
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (interface-io-error who "cannot read interface datum: ~a"
                              (exn-message e)))])
      (parameterize ([read-accept-reader #f]
                     [read-accept-lang #f])
        (read (open-input-bytes bytes)))))
  (unless (and (list? datum) (eq? (car datum) 'rt-interface))
    (interface-io-error who "expected rt-interface datum"))
  (define fields (cdr datum))
  (define (find-entry tag)
    (define x (for/first ([f (in-list fields)]
                          #:when (and (pair? f) (eq? (car f) tag)))
                f))
    (unless x (interface-io-error who "missing ~a field" tag))
    x)
  (unless (eq? (cadr (find-entry 'version)) rt-interface-schema-version)
    (interface-io-error who "unsupported rt-interface version: ~s"
           (cadr (find-entry 'version))))
  (unless (eq? (cadr (find-entry 'abi-version)) raw-abi-version)
    (interface-io-error who "unsupported rt abi version: ~s"
           (cadr (find-entry 'abi-version))))
  (define platform (decode-platform (find-entry 'platform) who))
  (define entry (decode-binding-id (cadr (find-entry 'entry)) who))
  (define module-rows (cadr (find-entry 'modules)))
  (define function-rows (cadr (find-entry 'functions)))
  (define global-rows (cadr (find-entry 'globals)))
  (unless (and (list? module-rows) (list? function-rows) (list? global-rows))
    (interface-io-error who "modules/functions/globals must be lists"))
  (define modules
    (for/vector ([m (in-list module-rows)]) (decode-module m who)))
  (define functions
    (for/vector ([f (in-list function-rows)]) (decode-function f who)))
  (define globals
    (for/vector ([g (in-list global-rows)]) (decode-global g who)))
  (define fn-ids (make-hash))
  (for ([f (in-vector functions)])
    (define id (rt-interface-function-binding-id f))
    (when (hash-has-key? fn-ids id)
      (interface-io-error who "duplicate function binding-id: ~a" (binding-id->symbol id)))
    (hash-set! fn-ids id #t))
  (define global-ids (make-hash))
  (for ([g (in-vector globals)])
    (define id (rt-interface-global-binding-id g))
    (when (hash-has-key? global-ids id)
      (interface-io-error who "duplicate global binding-id: ~a" (binding-id->symbol id)))
    (hash-set! global-ids id #t))
  (check-module-deps modules who)
  (for ([m (in-vector modules)])
    (for ([e (in-vector (rt-interface-module-exports m))])
      (define id (rt-interface-export-binding-id e))
      (case (rt-interface-export-kind e)
        [(function)
         (unless (hash-has-key? fn-ids id)
           (interface-io-error who "export ~a references unknown function ~a"
                  (rt-interface-export-name e) (binding-id->symbol id)))]
        [(global)
         (unless (hash-has-key? global-ids id)
           (interface-io-error who "export ~a references unknown global ~a"
                  (rt-interface-export-name e) (binding-id->symbol id)))]
        [(type) (void)])))
  (unless (hash-has-key? fn-ids entry)
    (interface-io-error who "entry ~a is not a known function" (binding-id->symbol entry)))
  (rt-interface rt-interface-schema-version
                raw-abi-version
                platform
                entry
                modules
                functions
                globals))

(define (write-rt-interface iface path)
  (call-with-output-file path #:exists 'truncate/replace
    (lambda (o) (write-bytes (rt-interface->bytes iface) o))))

(define (read-rt-interface path)
  (bytes->rt-interface (call-with-input-file path port->bytes)
                       'read-rt-interface))
