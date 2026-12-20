#lang racket/base

;; Declarative layout tables for the scheme/state ABI.
;;
;; Each layout fact is written exactly once; the macros below expand one
;; declaration into:
;;   - ordinary Racket constant bindings (used by the compiler/lowering),
;;   - the offset alist + lookup procedure consumed by emitters,
;;   - the printable registry entry list consumed by golden tests and the
;;     runtime ABI generator.
;;
;; This module is deliberately layer-local (state/compiler) and depends only
;; on racket/base.

(provide define-layout-scalars
         define-layout-block)

(require (for-syntax racket/base
                     racket/list))

(define-syntax (define-layout-scalars stx)
  (syntax-case stx ()
    [(_ table-name (id expr) ...)
     (let* ([id-stxs (syntax->list #'(id ...))]
            [names (map syntax->datum id-stxs)]
            [dup (check-duplicates names)])
       (when dup
         (raise-syntax-error 'define-layout-scalars
                             "duplicate layout scalar name"
                             stx
                             dup))
       (with-syntax ([(id ...) id-stxs]
                     [(expr ...) #'(expr ...)])
         #'(begin
             (define id expr) ...
             (define table-name
               (list (cons 'id id) ...)))))]))

(define-syntax (define-layout-block stx)
  (syntax-case stx ()
    [(_ block-name offsets-name lookup-name size-expr
        (size-alias ...)
        ((field-id field-off) ...)
        ((alias-id alias-target) ...))
     (let* ([block-datum (syntax->datum #'block-name)]
            [size-id (datum->syntax #'block-name
                                    (string->symbol
                                     (format "~a-size" block-datum)))]
            [entries-id (datum->syntax #'block-name
                                       (string->symbol
                                        (format "~a-layout-entries"
                                                block-datum)))]
            [error-msg (format "unknown ~a field" block-datum)]
            [field-names (map syntax->datum (syntax->list #'(field-id ...)))]
            [alias-names (map syntax->datum (syntax->list #'(alias-id ...)))]
            [all-names (append field-names alias-names)]
            [dup (check-duplicates all-names)])
       (when dup
         (raise-syntax-error 'define-layout-block
                             "duplicate layout field name"
                             stx
                             dup))
       (with-syntax ([size-id size-id]
                     [entries-id entries-id]
                     [error-msg error-msg]
                     [(size-alias ...) #'(size-alias ...)]
                     [(field-id ...) #'(field-id ...)]
                     [(field-off ...) #'(field-off ...)]
                     [(alias-id ...) #'(alias-id ...)]
                     [(alias-target ...) #'(alias-target ...)])
         #'(begin
             (define size-id size-expr)
             (define size-alias size-id) ...
             (define field-id field-off) ...
             (define alias-id alias-target) ...
             (define offsets-name
               (list (cons 'field-id field-id) ...
                     (cons 'alias-id alias-id) ...))
             (define (lookup-name key)
               (let ([p (assq key offsets-name)])
                 (unless p
                   (raise-arguments-error 'state-layout error-msg
                                          "key" key))
                 (cdr p)))
             (define entries-id
               (list (cons 'size-id size-id)
                     (cons 'size-alias size-alias) ...
                     (cons 'field-id field-id) ...
                     (cons 'alias-id alias-id) ...)))))]))
