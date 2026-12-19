#lang racket/base

;; Module-level compile-time constant resolution, inlining, and cross-module
;; value collection.
;;
;; Local `rt-const` entries are resolved in dependency order using the existing
;; typed-AST optimizer/folder seeded with already-known constant values (from
;; imported providers or earlier local constants).  A constant initializer must
;; reduce to a scalar literal of its declared type.  After resolution, constant
;; references are inlined at use sites; no runtime storage is generated.

(provide collect-constant-values
         merge-constant-values!
         resolve-constant-values
         constant-values-env)

(require racket/list
         "../../../common/api.rkt"
         "../../../common/diagnostic.rkt"
         "../datum.rkt"
         "const-fun.rkt"
         "expr.rkt")

;; key -> datum
(define (collect-constant-values m)
  (define table (make-hash))
  (for ([c (in-list (rt-module-consts m))])
    (define init (rt-const-init c))
    (when (and (ast? init)
               (eq? (ast-tag init) 'literal)
               (constant-datum? (ast-ref init 0)))
      (hash-set! table (rt-const-key c) (ast-ref init 0))))
  table)

(define (merge-constant-values! dst src)
  (when src
    (for ([(k v) (in-hash src)])
      (unless (hash-has-key? dst k)
        (hash-set! dst k v))))
  dst)

(define (constant-values-env values)
  (for/list ([(k v) (in-hash (or values (hash)))])
    (cons k v)))

(define (literal-for-const? e type)
  (and (ast? e)
       (eq? (ast-tag e) 'literal)
       (let ([d (ast-ref e 0)])
         (and (constant-datum? d)
              (equal? (ast-type e) type)
              d))))

(define (pending-const-refs e pending-keys)
  (define out '())
  (define (walk-place p)
    (when (place? p)
      (when (place-base-place p) (walk-place (place-base-place p)))
      (for ([x (in-list (place-child-exprs p))]) (walk x))))
  (define (walk x)
    (when (ast? x)
      (when (and (eq? (ast-tag x) 'var)
                 (hash-has-key? pending-keys (ast-ref x 0)))
        (set! out (cons (ast-ref x 0) out)))
      (for ([p (in-list (ast-child-places x))]) (walk-place p))
      (for ([c (in-list (ast-child-exprs x))]) (walk c))))
  (walk e)
  (remove-duplicates out))

(define (const-diag c msg)
  (make-diagnostic 'rt-optimize msg
                   (list 'rt-const (rt-const-name c) (rt-const-type c))
                   #:srcloc (src->srcloc (ast-src (rt-const-init c)))))

;; Returns (values values-hash resolved-const-entries diags).
;; `values-hash` is a fresh table merging external imported values and local
;; resolved values keyed by constant key -> datum.
(define (resolve-constant-values m structs external-values)
  (define value-table (make-hash))
  (merge-constant-values! value-table external-values)
  (define all-consts (rt-module-consts m))
  (define resolved-by-key (make-hash))

  (define (try-resolve c env)
    (define init* (optimize-expr (rt-const-init c) structs env #f #f))
    (define datum (literal-for-const? init* (rt-const-type c)))
    (values init* datum))

  (let loop ([pending all-consts])
    (cond
      [(null? pending)
       (define resolved
         (for/list ([c (in-list all-consts)])
           (hash-ref resolved-by-key (rt-const-key c))))
       (values value-table resolved '())]
      [else
       (define env (constant-values-env value-table))
       (define newly-rev '())
       (define rest-rev '())
       (for ([c (in-list pending)])
         (define-values (init* datum) (try-resolve c env))
         (cond
           [datum
            (hash-set! value-table (rt-const-key c) datum)
            (hash-set! resolved-by-key (rt-const-key c)
                       (make-rt-const (rt-const-key c) (rt-const-name c)
                                      (rt-const-type c)
                                      (ast-literal (ast-src (rt-const-init c))
                                                   (rt-const-type c)
                                                   datum)))
            (set! newly-rev (cons c newly-rev))]
           [else
            (set! rest-rev (cons c rest-rev))]))
       (cond
         [(null? rest-rev)
          (loop '())]
         [(pair? newly-rev)
          (loop (reverse rest-rev))]
         [else
          ;; No progress: report cycles/unfoldable initializers in source order.
          (define pending-keys (make-hash))
          (for ([c (in-list rest-rev)])
            (hash-set! pending-keys (rt-const-key c) #t))
          (define env* (constant-values-env value-table))
          (define diags
            (for/list ([c (in-list (reverse rest-rev))])
              (define-values (init* _datum) (try-resolve c env*))
              (define refs (pending-const-refs init* pending-keys))
              (if (pair? refs)
                  (const-diag c
                              (format "cyclic constant dependency: ~a (~a)"
                                      (rt-const-name c)
                                      (map (lambda (k)
                                             (define p
                                               (findf (lambda (x)
                                                        (equal? (rt-const-key x) k))
                                                      all-consts))
                                             (if p (rt-const-name p) k))
                                           refs)))
                  (const-diag c
                              (format "constant initializer is not a compile-time constant: ~a"
                                      (rt-const-name c))))))
          (values value-table '() diags)])])))
