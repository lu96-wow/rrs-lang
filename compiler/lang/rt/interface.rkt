#lang racket/base

;; rt compiler raw interface artifact.
;;
;; The interface describes raw exported function/global identities, ABI
;; parameter/return layout, final frame sizes (including spill slots), and
;; module init dependencies.  It contains only raw call/link metadata.

(provide
 (struct-out rt-interface)
 (struct-out rt-interface-platform)
 (struct-out rt-interface-module)
 (struct-out rt-interface-export)
 (struct-out rt-interface-function)
 (struct-out rt-interface-param)
 (struct-out rt-interface-return)
 (struct-out rt-interface-global)
 rt-interface-schema-version
 rt-raw-abi-version
 build-rt-interface
 rt-interface->datum
 rt-interface-type-width-align)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../abi/raw.rkt"
         "../../common/api.rkt"
         "../../backend/rt/ir.rkt"
         "../../backend/rt/assign.rkt"
         "../../backend/rt/frame.rkt"
         "ast.rkt"
         "declarations.rkt"
         "types.rkt"
         "diagnostic.rkt")

(define rt-interface-schema-version 'rt-interface-v1)
(define rt-raw-abi-version raw-abi-version)

(struct rt-interface-platform
  (profile word-bytes frame-header-bytes frame-alignment param-slot-bytes)
  #:transparent)

;; kind = raw | aggregate | sret
(struct rt-interface-param
  (index name type kind width align slot-offset slot-width)
  #:transparent)

;; class = void | raw | sret | never
(struct rt-interface-return
  (class type width align)
  #:transparent)

(struct rt-interface-function
  (binding-id link-label params ret frame-size frame-align)
  #:transparent)

(struct rt-interface-global
  (binding-id link-label type size align section mutable?)
  #:transparent)

(struct rt-interface-export
  (name binding-id kind)
  #:transparent)

(struct rt-interface-module
  (path init-label dependencies exports)
  #:transparent)

(struct rt-interface
  (format-version abi-version target-profile entry modules functions globals)
  #:transparent)

;; ---------------------------------------------------------------------------
;; type metadata projection

(define (align-up n a)
  (let ([a (max 1 a)])
    (* a (quotient (+ n a -1) a))))

(define (rt-interface-type-width-align t [layout-lookup (lambda (_tid) #f)])
  (cond
    [(memq t '(b8 s8 bool)) (values 1 1)]
    [(memq t '(b16 s16)) (values 2 2)]
    [(memq t '(b32 s32)) (values 4 4)]
    [(memq t '(b64 s64 addr)) (values 8 8)]
    [(ptr-type? t) (values 8 8)]
    [(lambda-ptr-type? t) (values 8 8)]
    [(eq? t 'void) (values 0 1)]
    [(eq? t 'never) (values 0 1)]
    [(array-type? t)
     (define-values (es ea)
       (rt-interface-type-width-align (array-type-elem t) layout-lookup))
     (values (* es (array-type-count t)) ea)]
    [(struct-type? t)
     (define p (layout-lookup (struct-type-id t)))
     (if p
         (values (car p) (cdr p))
         (values 0 1))]
    [else
     (define-values (s a) (rt-type-interface-fallback t))
     (values s a)]))

(define (rt-type-interface-fallback t)
  (values 0 1))

;; ---------------------------------------------------------------------------
;; builder

(define (as-symbol-name x)
  (cond
    [(symbol? x) x]
    [(string? x) (string->symbol x)]
    [else x]))

(define (collect-struct-layouts declared)
  (define structs (make-hash))
  (for ([dm (in-vector (declared-program-modules declared))])
    (for ([(tid sd) (in-hash (declared-module-structs dm))])
      (hash-set! structs tid sd)))
  (define (lookup tid)
    (define sd (hash-ref structs tid #f))
    (and sd (cons (struct-decl-size sd) (struct-decl-align sd))))
  lookup)

(define (build-rt-interface typed declared located)
  (unless (and (rt-program? typed)
               (declared-program? declared)
               (located-program? located))
    (raise-argument-error
     'build-rt-interface
     "rt-program? declared-program? located-program?"
     (list typed declared located)))
  (define layout-lookup (collect-struct-layouts declared))
  (define fl-by-name
    (for/hash ([lf (in-vector (located-program-functions located))])
      (define fn (located-function-function lf))
      (values (lir-function-name fn) (build-frame-layout fn))))

  (define functions
    (for*/vector ([dm (in-vector (declared-program-modules declared))]
                  [fd (in-vector (declared-module-functions dm))])
      (define link (function-decl-link-label fd))
      (define fl
        (hash-ref fl-by-name link
                  (lambda ()
                    (rt-error 'rt-interface
                              (format "missing lowered function/frame for ~a" link)
                              (function-decl-loc fd)))))
      (define decl-params (function-decl-params fd))
      (define fl-params (frame-layout-params fl))
      (define nsource (vector-length decl-params))
      (define base-params
        (for/vector ([pd (in-vector decl-params)]
                     [fp (in-vector fl-params)]
                     [i (in-naturals)])
          (define ty (param-decl-type pd))
          (define kind (if (rt-aggregate-type? ty) 'aggregate 'raw))
          (rt-interface-param
           i
           (as-symbol-name (param-decl-name pd))
           ty
           kind
           (frame-param-width fp)
           (frame-param-align fp)
           (frame-param-offset fp)
           (frame-param-width fp))))
      (define ret (function-decl-ret fd))
      (define params
        (if (rt-aggregate-type? ret)
            (let ([sret-off (frame-sret-offset fl)]
                  [sret-sid (frame-sret-slot-id fl)])
              (unless (and sret-off sret-sid)
                (rt-error 'rt-interface
                          (format "aggregate function ~a has no hidden sret slot"
                                  link)
                          (function-decl-loc fd)))
              (vector-append
               base-params
               (vector
                (rt-interface-param
                 nsource
                 'sret
                 (ptr-type ret)
                 'sret
                 8 8 sret-off 8))))
            base-params))
      (define-values (rw al)
        (rt-interface-type-width-align ret layout-lookup))
      (define ret-iface
        (cond
          [(eq? ret 'void) (rt-interface-return 'void 'void 0 1)]
          [(eq? ret 'never) (rt-interface-return 'never 'never 0 1)]
          [(rt-aggregate-type? ret)
           (rt-interface-return 'sret ret rw al)]
          [else (rt-interface-return 'raw ret rw al)]))
      (rt-interface-function
       (function-decl-binding-id fd)
       link
       params
       ret-iface
       (frame-layout-size fl)
       (frame-layout-align fl))))

  (define lir-globals
    (for/hash ([g (in-vector (located-program-globals located))])
      (values (as-symbol-name (lir-global-label g)) g)))
  (define globals
    (for*/vector ([dm (in-vector (declared-program-modules declared))]
                  [gd (in-vector (declared-module-globals dm))])
      (define link (as-symbol-name (global-decl-link-label gd)))
      (define lg
        (hash-ref lir-globals link
                  (lambda ()
                    (rt-error 'rt-interface
                              (format "missing global ~a" link)
                              (global-decl-loc gd)))))
      (rt-interface-global
       (global-decl-binding-id gd)
       (global-decl-link-label gd)
       (global-decl-type gd)
       (lir-global-size lg)
       (lir-global-align lg)
       (lir-global-section lg)
       #t)))

  (define modules
    (for/vector ([dm (in-vector (declared-program-modules declared))])
      (define exports
        (for/vector ([e (in-vector (declared-module-exports dm))])
          (define b (module-export-binding e))
          (define kind
            (case (module-export-space e)
              [(value)
               (if (binding-decl-function? (rt-binding-decl b))
                   'function
                   'global)]
              [(type) 'type]
              [else (rt-error 'rt-interface
                              (format "unsupported export space: ~a"
                                      (module-export-space e))
                              (module-export-loc e))]))
          (rt-interface-export
           (as-symbol-name (module-export-name e))
           (rt-binding-id b)
           kind)))
      (rt-interface-module
       (declared-module-path dm)
       (declared-module-init-label dm)
       (declared-module-dependencies dm)
       exports)))

  (rt-interface
   rt-interface-schema-version
   rt-raw-abi-version
   (rt-interface-platform 'rv64gc-raw
                         riscv64-word-bytes
                         abi-frame-header-bytes
                         abi-frame-alignment
                         riscv64-word-bytes)
   (declared-program-entry-function declared)
   modules
   functions
   globals))

;; ---------------------------------------------------------------------------
;; deterministic datum view

(define (binding-id->datum b)
  (list 'binding-id
        (module-path->datum (binding-id-path b))
        (binding-id-phase b)
        (binding-id-symbol b)))

(define (type->datum t)
  (cond
    [(symbol? t) t]
    [(ptr-type? t) (list 'ptr (type->datum (ptr-type-elem t)))]
    [(array-type? t)
     (list 'array (type->datum (array-type-elem t)) (array-type-count t))]
    [(lambda-ptr-type? t)
     (list 'lambda-ptr
           (for/list ([p (in-vector (lambda-ptr-type-params t))])
             (type->datum p))
           (type->datum (lambda-ptr-type-ret t)))]
    [(struct-type? t)
     (list 'struct (binding-id->datum (type-id-binding (struct-type-id t))))]
    [else t]))

(define (param->datum p)
  (list 'param
        (rt-interface-param-index p)
        (rt-interface-param-name p)
        (type->datum (rt-interface-param-type p))
        (rt-interface-param-kind p)
        (rt-interface-param-width p)
        (rt-interface-param-align p)
        (rt-interface-param-slot-offset p)
        (rt-interface-param-slot-width p)))

(define (return->datum r)
  (list 'return
        (rt-interface-return-class r)
        (type->datum (rt-interface-return-type r))
        (rt-interface-return-width r)
        (rt-interface-return-align r)))

(define (function->datum f)
  (list 'function
        (binding-id->datum (rt-interface-function-binding-id f))
        (rt-interface-function-link-label f)
        (for/list ([p (in-vector (rt-interface-function-params f))])
          (param->datum p))
        (return->datum (rt-interface-function-ret f))
        (rt-interface-function-frame-size f)
        (rt-interface-function-frame-align f)))

(define (global->datum g)
  (list 'global
        (binding-id->datum (rt-interface-global-binding-id g))
        (rt-interface-global-link-label g)
        (type->datum (rt-interface-global-type g))
        (rt-interface-global-size g)
        (rt-interface-global-align g)
        (rt-interface-global-section g)
        (rt-interface-global-mutable? g)))

(define (export->datum e)
  (list 'export
        (rt-interface-export-name e)
        (binding-id->datum (rt-interface-export-binding-id e))
        (rt-interface-export-kind e)))

(define (module->datum m)
  (list 'module
        (module-path->datum (rt-interface-module-path m))
        (rt-interface-module-init-label m)
        (for/list ([d (in-vector (rt-interface-module-dependencies m))])
          (module-path->datum d))
        (for/list ([e (in-vector (rt-interface-module-exports m))])
          (export->datum e))))

(define (platform->datum p)
  (list 'platform
        (rt-interface-platform-profile p)
        (rt-interface-platform-word-bytes p)
        (rt-interface-platform-frame-header-bytes p)
        (rt-interface-platform-frame-alignment p)
        (rt-interface-platform-param-slot-bytes p)))

(define (rt-interface->datum iface)
  (unless (rt-interface? iface)
    (raise-argument-error 'rt-interface->datum "rt-interface?" iface))
  (list 'rt-interface
        (list 'version (rt-interface-format-version iface))
        (list 'abi-version (rt-interface-abi-version iface))
        (platform->datum (rt-interface-target-profile iface))
        (list 'entry (binding-id->datum (rt-interface-entry iface)))
        (list 'modules
              (for/list ([m (in-vector (rt-interface-modules iface))])
                (module->datum m)))
        (list 'functions
              (for/list ([f (in-vector (rt-interface-functions iface))])
                (function->datum f)))
        (list 'globals
              (for/list ([g (in-vector (rt-interface-globals iface))])
                (global->datum g)))))
