#lang racket/base

;; scheme-runtime parser: raw module syntax -> sr AST.
;;
;; No macro expansion and no default-syntax module injection; only the fixed
;; core forms of design/scheme-runtime.md are accepted.

(provide parse-scheme-runtime-module
         parse-scheme-runtime-program)

(require racket/list
         racket/set
         racket/vector
         "../../../compiler/common/api.rkt"
         "../../abi/api.rkt"
         "ast.rkt")

(define parse-error raise-syntax-error)

(define (stx-list who x)
  (define els (syntax-list-elements x))
  (unless els (parse-error who "expected proper syntax list" x))
  els)

(define (expect-id who x what)
  (unless (identifier? x)
    (parse-error who (format "expected identifier for ~a" what) x))
  (stx-e x))

(define u64-mask #xffffffffffffffff)
(define (normalize-u64 n)
  (modulo n (expt 2 64)))

;; ABI constants available to scheme-runtime source as compile-time constants.
;; Values are taken directly from abi/scheme.rkt (single source of truth).
(define abi-constants
  (hash
   'abi-scheme-frame-header-bytes abi-scheme-frame-header-bytes
   'abi-scheme-frame-return-offset abi-scheme-frame-return-offset
   'abi-scheme-frame-parent-offset abi-scheme-frame-parent-offset
   'abi-scheme-frame-return-gc-info-offset abi-scheme-frame-return-gc-info-offset
   'abi-scheme-frame-slot0-offset (abi-scheme-frame-slot-offset 0)
   'abi-scheme-frame-slot1-offset (abi-scheme-frame-slot-offset 1)
   'abi-scheme-metadata-version abi-scheme-metadata-version
   'abi-ctx-from-start-offset abi-ctx-from-start-offset
   'abi-ctx-from-end-offset abi-ctx-from-end-offset
   'abi-ctx-to-start-offset abi-ctx-to-start-offset
   'abi-ctx-to-end-offset abi-ctx-to-end-offset
   'abi-ctx-globals-start-offset abi-ctx-globals-start-offset
   'abi-ctx-globals-end-offset abi-ctx-globals-end-offset
   'abi-ctx-constants-start-offset abi-ctx-constants-start-offset
   'abi-ctx-constants-end-offset abi-ctx-constants-end-offset
   'abi-ctx-extra-roots-start-offset abi-ctx-extra-roots-start-offset
   'abi-ctx-extra-roots-end-offset abi-ctx-extra-roots-end-offset
   'abi-ctx-symbol-table-offset abi-ctx-symbol-table-offset
   'abi-ctx-current-exception-offset abi-ctx-current-exception-offset
   'abi-ctx-current-parameters-offset abi-ctx-current-parameters-offset
   'abi-ctx-gc-count-offset abi-ctx-gc-count-offset
   'abi-ctx-type-desc-table-offset abi-ctx-type-desc-table-offset
   'abi-ctx-metadata-version-offset abi-ctx-metadata-version-offset
   'abi-gc-info-live-mask-ptr-offset abi-gc-info-live-mask-ptr-offset
   'abi-gc-info-frame-layout-ptr-offset abi-gc-info-frame-layout-ptr-offset
   'abi-frame-layout-class-bitmap-ptr-offset abi-frame-layout-class-bitmap-ptr-offset
   'abi-frame-layout-value-base-offset abi-frame-layout-value-base-offset
   'abi-frame-layout-value-count-offset abi-frame-layout-value-count-offset
   'abi-frame-layout-ptr-base-offset abi-frame-layout-ptr-base-offset
   'abi-frame-layout-ptr-count-offset abi-frame-layout-ptr-count-offset
   'abi-segment-link-offset abi-segment-link-offset
   'abi-segment-flags-offset abi-segment-flags-offset
   'abi-segment-flag-bottom abi-segment-flag-bottom
   'abi-segment-ur-ret-addr-offset abi-segment-ur-ret-addr-offset
   'abi-segment-ur-parent-sfp-offset abi-segment-ur-parent-sfp-offset
   'abi-type-desc-ptr-off-offset abi-type-desc-ptr-off-offset
   'abi-type-desc-n-ptr-offset abi-type-desc-n-ptr-offset
   'abi-type-desc-layout-ptr-offset abi-type-desc-layout-ptr-offset
   'abi-type-desc-nptr-explicit abi-type-desc-nptr-explicit
   'abi-type-desc-ptr-explicit abi-type-desc-ptr-explicit
   'abi-object-layout-field-count-offset abi-object-layout-field-count-offset
   'abi-object-layout-bitmap-ptr-offset abi-object-layout-bitmap-ptr-offset
   'abi-object-payload-offset abi-object-payload-offset
   'abi-object-header-size-shift abi-object-header-size-shift
   'abi-object-header-type-shift abi-object-header-type-shift
   'abi-object-header-type-mask abi-object-header-type-mask
   'abi-tag-mask abi-tag-mask
   'abi-tag-reserved-min abi-tag-reserved-min
   'abi-tag-heap-pointer abi-tag-heap-pointer))

(define (abi-constant name)
  (hash-ref abi-constants name #f))

;; primitive name -> (cons lir-op arity)
(define raw-binary-ops
  '((raw-add . add) (raw-sub . sub) (raw-mul . mul)
    (raw-and . band) (raw-or . bor) (raw-xor . bxor)
    (raw-shl . shl) (raw-shr . shr) (raw-sar . sar)
    (raw-eq . eq) (raw-ne . ne)
    (raw-ult . ult) (raw-ule . ule) (raw-ugt . ugt) (raw-uge . uge)
    (raw-slt . slt) (raw-sle . sle) (raw-sgt . sgt) (raw-sge . sge)))

(define raw-unary-ops
  '((raw-not . bnot)))

(define fixed-register-roles
  '(ctx seg slim lim ap sfp rv))

(define (parse-expr who stx)
  (cond
    [(exact-integer? (stx-e stx))
     (sr-const (normalize-u64 (stx-e stx)))]
    [(boolean? (stx-e stx))
     (sr-const (if (stx-e stx) 1 0))]
    [(identifier? stx)
     (define name (stx-e stx))
     (define c (abi-constant name))
     (if c
         (sr-const (normalize-u64 c))
         (sr-var name))]
    [(syntax-pair? stx)
     (define els (stx-list who stx))
     (unless (pair? els)
       (parse-error who "empty expression form" stx))
     (define head-stx (car els))
     (define head (and (identifier? head-stx) (stx-e head-stx)))
     (cond
       [(eq? head 'let)
        (unless (>= (length els) 3)
          (parse-error who "let requires bindings and body" stx))
        (define bstx (cadr els))
        (define bels (stx-list who bstx))
        (define bindings
          (for/vector ([b (in-list bels)])
            (define be (stx-list who b))
            (unless (= (length be) 2)
              (parse-error who "let binding must be (name expr)" b))
            (cons (expect-id who (car be) "let binding")
                  (parse-expr who (cadr be)))))
        (sr-let bindings (parse-body who (cddr els) stx))]
       [(eq? head 'set!)
        (unless (= (length els) 3)
          (parse-error who "set! requires variable and value" stx))
        (sr-set! (expect-id who (cadr els) "set! variable")
                 (parse-expr who (caddr els)))]
       [(eq? head 'begin)
        (parse-body who (cdr els) stx)]
       [(eq? head 'if)
        (unless (= (length els) 4)
          (parse-error who "if requires test, then, else" stx))
        (sr-if (parse-expr who (cadr els))
               (parse-expr who (caddr els))
               (parse-expr who (cadddr els)))]
       [(eq? head 'while)
        (unless (>= (length els) 3)
          (parse-error who "while requires test and body" stx))
        (sr-while (parse-expr who (cadr els))
                  (parse-body who (cddr els) stx))]
       [(eq? head 'return)
        (unless (<= (length els) 2)
          (parse-error who "return takes zero or one expression" stx))
        (sr-return (if (= (length els) 1)
                       (sr-const 0)
                       (parse-expr who (cadr els))))]
       [(eq? head 'raw-label)
        (unless (= (length els) 2)
          (parse-error who "raw-label takes one label datum" stx))
        (sr-label (stx->datum (cadr els)))]
       [(eq? head 'raw-trap)
        (unless (= (length els) 2)
          (parse-error who "raw-trap takes one label" stx))
        (sr-trap (stx->datum (cadr els)))]
       [(eq? head 'raw-reg)
        (unless (= (length els) 2)
          (parse-error who "raw-reg takes one register role" stx))
        (define role (stx->datum (cadr els)))
        (unless (and (symbol? role) (memq role fixed-register-roles))
          (parse-error who (format "unknown fixed register role: ~s" role) stx))
        (sr-reg role)]
       [(eq? head 'raw-set-reg!)
        (unless (= (length els) 3)
          (parse-error who "raw-set-reg! requires role and value" stx))
        (define role (stx->datum (cadr els)))
        (unless (and (symbol? role) (memq role fixed-register-roles))
          (parse-error who (format "unknown fixed register role: ~s" role) stx))
        (sr-set-reg! role (parse-expr who (caddr els)))]
       [(eq? head 'raw-load64)
        (unless (= (length els) 3)
          (parse-error who "raw-load64 requires address and offset" stx))
        (sr-load64 (parse-expr who (cadr els))
                   (parse-offset who (caddr els) "raw-load64"))]
       [(eq? head 'raw-store64!)
        (unless (= (length els) 4)
          (parse-error who "raw-store64! requires address, offset, value" stx))
        (sr-store64! (parse-expr who (cadr els))
                     (parse-offset who (caddr els) "raw-store64!")
                     (parse-expr who (cadddr els)))]
       [(assq head raw-binary-ops)
        => (lambda (hit)
             (unless (= (length els) 3)
               (parse-error who (format "~a expects 2 args" head) stx))
             (sr-prim (cdr hit)
                      (vector (parse-expr who (cadr els))
                              (parse-expr who (caddr els)))))]
       [(assq head raw-unary-ops)
        => (lambda (hit)
             (unless (= (length els) 2)
               (parse-error who (format "~a expects 1 arg" head) stx))
             (sr-prim (cdr hit)
                      (vector (parse-expr who (cadr els)))))]
       [(and head (not (memq head '(let set! begin if while return))))
        ;; direct runtime function call
        (define args
          (for/vector ([a (in-list (cdr els))])
            (parse-expr who a)))
        (sr-call head args)]
       [else
        (parse-error who (format "unsupported scheme-runtime form: ~s"
                                 (stx->datum stx)) stx)])]
    [else
     (parse-error who (format "unsupported scheme-runtime expression: ~s"
                              (stx->datum stx)) stx)]))

(define (parse-offset who stx what)
  (define d (stx->datum stx))
  (define n
    (cond
      [(exact-integer? d) d]
      [(and (symbol? d) (abi-constant d)) (abi-constant d)]
      [else (parse-error who (format "~a offset must be an ABI constant or integer" what)
                         stx)]))
  (unless (zero? (modulo n 8))
    (parse-error who (format "~a offset must be 8-byte aligned" what) stx))
  n)

(define (parse-body who forms module-stx)
  (cond
    [(null? forms)
     ;; A body must produce a value in the runtime language; empty body is 0.
     (sr-const 0)]
    [(null? (cdr forms))
     (parse-expr who (car forms))]
    [else
     (sr-begin (list->vector (for/list ([f (in-list forms)])
                               (parse-expr who f))))]))

(define (module-part-head f)
  (and (syntax-pair? f)
       (let ([els (syntax-list-elements f)])
         (and els (pair? els) (identifier? (car els))
              (stx-e (car els))))))

(define (parse-module-form stx)
  (define who 'scheme-runtime-parse)
  (define els (stx-list who stx))
  (unless (and (>= (length els) 4)
               (identifier? (car els))
               (eq? (stx-e (car els)) 'module))
    (parse-error who "expected (module path scheme-runtime ...)" stx))
  (define path-stx (cadr els))
  (define path (datum->module-path (stx->datum path-stx)))
  (define lang-stx (caddr els))
  (unless (and (identifier? lang-stx)
               (eq? (stx-e lang-stx) 'scheme-runtime))
    (parse-error who "scheme-runtime parser requires module language scheme-runtime"
                 stx))
  (define requires-rev '())
  (define provides-rev '())
  (define globals-rev '())
  (define functions-rev '())
  (define defined (make-hash))
  (define (note-def! name form)
    (when (hash-has-key? defined name)
      (parse-error who (format "duplicate scheme-runtime definition: ~a" name)
                   form))
    (hash-set! defined name #t))
  (for ([f (in-list (drop els 3))])
    (case (module-part-head f)
      [(require)
       (define rels (stx-list who f))
       (for ([spec (in-list (cdr rels))])
         (define d (stx->datum spec))
         (define p
           (cond
             [(or (symbol? d) (list? d)) (datum->module-path d)]
             [else (parse-error who (format "bad scheme-runtime require: ~s" d)
                                spec)]))
         (set! requires-rev (cons p requires-rev)))]
      [(provide)
       (define pels (stx-list who f))
       (for ([spec (in-list (cdr pels))])
         (set! provides-rev
               (cons (expect-id who spec "provide name") provides-rev)))]
      [(define-raw-global)
       (define gels (stx-list who f))
       (unless (= (length gels) 2)
         (parse-error who "define-raw-global takes one name" f))
       (define name (expect-id who (cadr gels) "raw global name"))
       (note-def! name f)
       (set! globals-rev (cons name globals-rev))]
      [(define)
       (define dels (stx-list who f))
       (unless (>= (length dels) 3)
         (parse-error who "define requires (name params...) and body" f))
       (define head-stx (cadr dels))
       (define hels (syntax-list-elements head-stx))
       (unless (and hels (>= (length hels) 1) (identifier? (car hels)))
         (parse-error who "define must use function form (name param ...)" f))
       (define name (stx-e (car hels)))
       (note-def! name f)
       (define params
         (for/vector ([p (in-list (cdr hels))])
           (expect-id who p "function parameter")))
       (define body (parse-body who (cddr dels) f))
       (set! functions-rev
             (cons (sr-function name params body) functions-rev))]
      [else
       (parse-error who "unsupported scheme-runtime module-level form" f)]))
  (sr-module path
             (list->vector (remove-duplicates (reverse requires-rev)))
             (list->vector (remove-duplicates (reverse provides-rev)))
             (list->vector (reverse globals-rev))
             (list->vector (reverse functions-rev))))

(define (parse-scheme-runtime-module stx)
  (parse-module-form stx))

(define (parse-scheme-runtime-program module-stxs)
  (define mods (map parse-module-form module-stxs))
  ;; module paths are unique
  (define by-key (make-hash))
  (for ([m (in-list mods)])
    (define key (module-path-key (sr-module-path m)))
    (when (hash-has-key? by-key key)
      (error 'scheme-runtime-parse "duplicate runtime module path: ~a"
             (module-path->datum (sr-module-path m))))
    (hash-set! by-key key m))
  ;; require targets must be known runtime modules; detect cycles.
  (for ([m (in-list mods)])
    (for ([r (in-vector (sr-module-requires m))])
      (unless (hash-has-key? by-key (module-path-key r))
        (error 'scheme-runtime-parse "runtime module ~a requires unknown module ~a"
               (module-path->datum (sr-module-path m))
               (module-path->datum r)))))
  (define visiting (make-hash))
  (define visited (make-hash))
  (define (visit m)
    (define key (module-path-key (sr-module-path m)))
    (cond
      [(hash-has-key? visited key) (void)]
      [(hash-has-key? visiting key)
       (error 'scheme-runtime-parse "runtime module require cycle involving ~a"
              (module-path->datum (sr-module-path m)))]
      [else
       (hash-set! visiting key #t)
       (for ([r (in-vector (sr-module-requires m))])
         (visit (hash-ref by-key (module-path-key r))))
       (hash-remove! visiting key)
       (hash-set! visited key #t)
       (void)]))
  (for ([m (in-list mods)]) (visit m))
  ;; provided names must be defined by that module
  (for ([m (in-list mods)])
    (define local-labels
      (for/set ([f (in-vector (sr-module-functions m))]) (sr-function-id f)))
    (define all-local
      (for/fold ([s local-labels])
                ([g (in-vector (sr-module-raw-globals m))])
        (set-add s g)))
    (for ([p (in-vector (sr-module-provides m))])
      (unless (set-member? all-local p)
        (error 'scheme-runtime-parse
               "runtime module ~a provides undefined label ~a"
               (module-path->datum (sr-module-path m)) p))))
  (define all-fns (append* (for/list ([m (in-list mods)])
                             (vector->list (sr-module-functions m)))))
  (define all-globals (append* (for/list ([m (in-list mods)])
                                 (vector->list (sr-module-raw-globals m)))))
  (define all-exports (append* (for/list ([m (in-list mods)])
                                 (vector->list (sr-module-provides m)))))
  ;; function and raw-global names live in one link-label namespace
  (define seen (make-hash))
  (for ([f (in-list all-fns)])
    (define id (sr-function-id f))
    (when (hash-has-key? seen id)
      (error 'scheme-runtime-parse "duplicate runtime label: ~a" id))
    (hash-set! seen id #t))
  (for ([g (in-list all-globals)])
    (when (hash-has-key? seen g)
      (error 'scheme-runtime-parse "duplicate runtime label: ~a" g))
    (hash-set! seen g #t))
  (sr-program (list->vector mods)
              (list->vector all-fns)
              (list->vector all-globals)
              (list->vector (remove-duplicates all-exports))))
