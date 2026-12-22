#lang racket/base

;; rt compiler -> scheme compiler raw interface artifact.
;;
;; The interface is deliberately language-neutral: it describes raw exported
;; function/global identities, raw parameter/return ABI, frame sizes and module
;; init dependencies.  It contains no scheme value conversion, GC or boundary
;; semantics; those belong entirely to the scheme compiler/FFI layer.

(provide (struct-out rt-interface)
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
         "ast.rkt"
         "types.rkt")
(require (only-in "../../backend/rv64/layout.rkt" entry-label))

(define rt-interface-schema-version 'rt-interface-v1)
(define rt-raw-abi-version raw-abi-version)

(struct rt-interface-platform
  (profile word-bytes frame-header-bytes frame-alignment param-slot-bytes)
  #:transparent)

(struct rt-interface-param
  (index name type width align slot-offset slot-width)
  #:transparent)

;; class is 'void or 'raw.  For 'void, type is 'void and width is 0.
;; Hidden-sret returns will be represented by a future additional class rather
;; than by changing the meaning of raw params.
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

(define (align-up n align)
  (define a (max 1 align))
  (define r (modulo n a))
  (if (zero? r) n (+ n (- a r))))

;; Return (values size align), or (values #f #f) for an aggregate whose layout
;; is not known yet by the current frontend.  This is metadata only; codegen
;; owns storage placement.
(define (rt-interface-type-width-align t)
  (cond
    [(memq t '(b8 s8 bool)) (values 1 1)]
    [(memq t '(b16 s16)) (values 2 2)]
    [(memq t '(b32 s32 char)) (values 4 4)]
    [(memq t '(b64 s64 addr val string bytes)) (values 8 8)]
    [(ptr-type? t) (values 8 8)]
    [(lambda-ptr-type? t) (values 8 8)]
    [(array-type? t)
     (define-values (es ea)
       (rt-interface-type-width-align (array-type-elem t)))
     (if es
         (let* ([stride (align-up es ea)])
           (values (* stride (array-type-count t)) ea))
         (values #f #f))]
    [(struct-type? t) (values #f #f)]
    [else (values #f #f)]))

(define (build-rt-interface program frame-sizes global-sections)
  (unless (rt-program? program)
    (raise-argument-error 'build-rt-interface "rt-program?" program))
  ;; functions
  (define typed-functions (rt-program-functions program))
  (define iface-functions
    (for/vector ([f (in-vector typed-functions)])
      (define name (rt-function-name f))
      (define fsize
        (hash-ref frame-sizes name
                  (lambda ()
                    (error 'build-rt-interface
                           "missing frame size for function ~a" name))))
      (define params
        (for/vector ([p (in-vector (rt-function-params f))]
                     [i (in-naturals)])
          (define t (rt-param-type p))
          (define-values (w a) (rt-interface-type-width-align t))
          (rt-interface-param i
                              (rt-param-name p)
                              t
                              w
                              a
                              (+ abi-frame-header-bytes
                                 (* riscv64-word-bytes i))
                              riscv64-word-bytes)))
      (define ret-type (rt-function-ret f))
      (define ret
        (if (eq? ret-type 'void)
            (rt-interface-return 'void 'void 0 1)
            (let-values ([(w a) (rt-interface-type-width-align ret-type)])
              (rt-interface-return 'raw ret-type w a))))
      (rt-interface-function name
                             (entry-label name)
                             params
                             ret
                             fsize
                             abi-frame-alignment)))
  ;; globals
  (define typed-globals (rt-program-globals program))
  (define iface-globals
    (for/vector ([g (in-vector typed-globals)])
      (define name (rt-global-name g))
      (define section
        (hash-ref global-sections name
                  (lambda ()
                    (error 'build-rt-interface
                           "missing section for global ~a" name))))
      (rt-interface-global name
                           (list 'rt_global name)
                           (rt-global-type g)
                           riscv64-word-bytes
                           riscv64-word-bytes
                           section
                           #t)))
  ;; modules
  (define iface-modules
    (for/vector ([m (in-vector (rt-program-modules program))])
      (rt-interface-module
       (rt-module-path m)
       (entry-label (rt-module-init-name m))
       (rt-module-dependencies m)
       (for/vector ([e (in-vector (rt-module-exports m))])
         (rt-interface-export (rt-module-export-name e)
                              (rt-module-export-id e)
                              (rt-module-export-kind e))))))
  (rt-interface rt-interface-schema-version
                rt-raw-abi-version
                (rt-interface-platform 'rv64gc-raw
                                     riscv64-word-bytes
                                     abi-frame-header-bytes
                                     abi-frame-alignment
                                     riscv64-word-bytes)
                (rt-program-entry program)
                iface-modules
                iface-functions
                iface-globals))

;; Deterministic printable/serializable view.  Only dump/artifact I/O uses
;; this; core passes consume the structs above.
(define (rt-interface-param->datum p)
  (list 'param
        (rt-interface-param-index p)
        (rt-interface-param-name p)
        (rt-type->datum (rt-interface-param-type p))
        (rt-interface-param-width p)
        (rt-interface-param-align p)
        (rt-interface-param-slot-offset p)
        (rt-interface-param-slot-width p)))

(define (rt-interface-return->datum r)
  (list 'return
        (rt-interface-return-class r)
        (rt-type->datum (rt-interface-return-type r))
        (rt-interface-return-width r)
        (rt-interface-return-align r)))

(define (rt-interface-function->datum f)
  (list 'function
        (rt-interface-function-binding-id f)
        (rt-interface-function-link-label f)
        (for/list ([p (in-vector (rt-interface-function-params f))])
          (rt-interface-param->datum p))
        (rt-interface-return->datum (rt-interface-function-ret f))
        (rt-interface-function-frame-size f)
        (rt-interface-function-frame-align f)))

(define (rt-interface-global->datum g)
  (list 'global
        (rt-interface-global-binding-id g)
        (rt-interface-global-link-label g)
        (rt-type->datum (rt-interface-global-type g))
        (rt-interface-global-size g)
        (rt-interface-global-align g)
        (rt-interface-global-section g)
        (rt-interface-global-mutable? g)))

(define (rt-interface-export->datum e)
  (list 'export
        (rt-interface-export-name e)
        (rt-interface-export-binding-id e)
        (rt-interface-export-kind e)))

(define (rt-interface-module->datum m)
  (list 'module
        (module-path->datum (rt-interface-module-path m))
        (rt-interface-module-init-label m)
        (for/list ([d (in-vector (rt-interface-module-dependencies m))])
          (module-path->datum d))
        (for/list ([e (in-vector (rt-interface-module-exports m))])
          (rt-interface-export->datum e))))

(define (rt-interface-platform->datum t)
  (list 'platform
        (rt-interface-platform-profile t)
        (rt-interface-platform-word-bytes t)
        (rt-interface-platform-frame-header-bytes t)
        (rt-interface-platform-frame-alignment t)
        (rt-interface-platform-param-slot-bytes t)))

(define (rt-interface->datum iface)
  (unless (rt-interface? iface)
    (raise-argument-error 'rt-interface->datum "rt-interface?" iface))
  (list 'rt-interface
        (list 'version (rt-interface-format-version iface))
        (list 'abi-version (rt-interface-abi-version iface))
        (rt-interface-platform->datum (rt-interface-target-profile iface))
        (list 'entry (rt-interface-entry iface))
        (list 'modules
              (for/list ([m (in-vector (rt-interface-modules iface))])
                (rt-interface-module->datum m)))
        (list 'functions
              (for/list ([f (in-vector (rt-interface-functions iface))])
                (rt-interface-function->datum f)))
        (list 'globals
              (for/list ([g (in-vector (rt-interface-globals iface))])
                (rt-interface-global->datum g)))))
