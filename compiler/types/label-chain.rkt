#lang racket/base

;; 12 §3.1：label chain 是绑定/类型身份；rename/prefix 不改它。
;;
;; 纯数据：不依赖 syntax/expander。id 仅用于 interning，不参与序列化。

(provide (struct-out label-chain)
         make-label-chain
         label-chain->datum
         datum->label-chain)

(require racket/list)

(struct label-chain (labels id) #:transparent
  #:property prop:custom-write
  (lambda (lc port mode)
    (if (label-chain? lc)
        (fprintf port "#<label-chain:~s>" (label-chain-labels lc))
        (display lc port))))

(define label-chain-counter 0)
(define label-chain-table (make-hash))

;; Labels are symbols from root to leaf.  The id is interning-only and is not
;; serialized; reading a datum re-interns the chain.
(define (make-label-chain labels)
  (unless (and (list? labels) (andmap symbol? labels))
    (raise-argument-error 'make-label-chain "(listof symbol?)" labels))
  (hash-ref! label-chain-table
             labels
             (lambda ()
               (begin0 (label-chain labels label-chain-counter)
                       (set! label-chain-counter (add1 label-chain-counter))))))

(define (label-chain->datum lc)
  (unless (label-chain? lc)
    (raise-argument-error 'label-chain->datum "label-chain?" lc))
  (label-chain-labels lc))

(define (datum->label-chain d)
  (make-label-chain d))
