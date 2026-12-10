#lang racket/base

(require rackunit
         "../../common/module-symbol.rkt")

;; label chains are interned by label list.
(check-eq? (make-label-chain '(m x)) (make-label-chain '(m x)))
(check-false (eq? (make-label-chain '(m x)) (make-label-chain '(n x))))
(check-equal? (label-chain-labels (make-label-chain '(m x))) '(m x))

;; module symbols carry labels, space, kind, and a type struct.
(define ms (make-module-symbol (make-label-chain '(m answer))
                               'value
                               'variable
                               value-type))
(check-true (module-symbol? ms))
(check-equal? (module-symbol-path ms) '(m))
(check-equal? (module-symbol-name ms) 'answer)
(check-equal? (module-symbol-space ms) 'value)
(check-equal? (module-symbol-kind ms) 'variable)
(check-eq? (module-symbol-type ms) value-type)

;; Serialization round-trips.
(define d (module-symbol->datum ms))
(check-equal? (module-symbol->datum (datum->module-symbol d)) d)
(check-equal? (type->datum (datum->type (type->datum value-type)))
              (type->datum value-type))

;; space/kind consistency is checked.
(check-exn exn:fail?
           (lambda ()
             (make-module-symbol (make-label-chain '(m bad))
                                 'value
                                 'macro
                                 macro-type)))
(check-exn exn:fail?
           (lambda ()
             (make-module-symbol (make-label-chain '(m bad))
                                 'type
                                 'variable
                                 s64-type)))

;; Macro type is label-less and records phase 1.
(check-equal? (label-chain-labels (type-labels macro-type)) '())
(check-equal? (type-kind macro-type) 'macro)
(check-equal? (type-info macro-type) '(macro 1))
