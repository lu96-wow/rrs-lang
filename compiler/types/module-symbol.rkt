#lang racket/base

;; 12 §3：module symbol 是模块级身份。
;;
;; module-symbol 只负责把 label chain + space/kind + type 组合起来；
;; label-chain 与 type 分别定义在 label-chain.rkt / type.rkt。

(provide (struct-out module-symbol)
         make-module-symbol
         module-symbol-name
         module-symbol-path
         module-symbol->datum
         datum->module-symbol)

(require racket/list
         racket/match
         "label-chain.rkt"
         "type.rkt")

(struct module-symbol (labels space kind type) #:transparent
  #:property prop:custom-write
  (lambda (ms port mode)
    (if (module-symbol? ms)
        (fprintf port "#<module-symbol:~s:~s:~s>"
                 (label-chain-labels (module-symbol-labels ms))
                 (module-symbol-space ms)
                 (module-symbol-kind ms))
        (display ms port))))

(define (check-space/kind! who space kind)
  (case space
    [(value)
     (unless (memq kind '(variable procedure))
       (raise-argument-error who "(or/c 'variable 'procedure) for value space" kind))]
    [(type)
     (unless (eq? kind 'type)
       (raise-argument-error who "'type for type space" kind))]
    [(macro)
     (unless (eq? kind 'macro)
       (raise-argument-error who "'macro for macro space" kind))]
    [else
     (raise-argument-error who "(or/c 'value 'type 'macro)" space)]))

(define (make-module-symbol labels space kind type)
  (unless (label-chain? labels)
    (raise-argument-error 'make-module-symbol "label-chain?" labels))
  (unless (type? type)
    (raise-argument-error 'make-module-symbol "type?" type))
  (check-space/kind! 'make-module-symbol space kind)
  (module-symbol labels space kind type))

(define (module-symbol-path ms)
  (unless (module-symbol? ms)
    (raise-argument-error 'module-symbol-path "module-symbol?" ms))
  (drop-right (label-chain-labels (module-symbol-labels ms)) 1))

(define (module-symbol-name ms)
  (unless (module-symbol? ms)
    (raise-argument-error 'module-symbol-name "module-symbol?" ms))
  (define labels (label-chain-labels (module-symbol-labels ms)))
  (and (pair? labels) (last labels)))

(define (module-symbol->datum ms)
  (unless (module-symbol? ms)
    (raise-argument-error 'module-symbol->datum "module-symbol?" ms))
  (list 'module-symbol
        (label-chain->datum (module-symbol-labels ms))
        (module-symbol-space ms)
        (module-symbol-kind ms)
        (type->datum (module-symbol-type ms))))

(define (datum->module-symbol d)
  (match d
    [(list 'module-symbol labels space kind type-datum)
     (make-module-symbol (datum->label-chain labels)
                         space
                         kind
                         (datum->type type-datum))]
    [_ (raise-argument-error 'datum->module-symbol "module-symbol datum" d)]))
