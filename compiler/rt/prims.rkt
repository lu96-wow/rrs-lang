#lang racket/base

;; rt 原语目录（06 §1.2）
;;
;; parse 只需要知道“哪些名字是原语”，类型检查（typecheck.rkt）给签名。
;; 取类型实参的形式（`field-ref` / `index-ref` / `sizeof` / …）在 parse 里特判。

(provide prim-names
         prim-name?
         prim-arity
         prim-allocating?)

(define prim-names
  '(
    ;; 算术（τ, τ → τ）
    + - * / rem neg
    band bor bxor bnot
    shl shr sar
    ;; 比较
    = != < <= > >=
    ;; 布尔
    land lor lnot
    ;; 内存
    load store memset memcpy
    ptr-add ptr-sub ptr-diff ptr-null ptr-null?
    ;; struct / array / 地址
    field-ref field-addr index-ref index-addr
    sizeof alignof offsetof array-bytes
    & ;; 在 parse 里特判为 (& x)
    ;; 转换
    truncate zext sext bitcast ptr->b64 b64->ptr
    ;; 跨界
    make-foreign foreign? foreign-ptr value-tag
    unsafe-borrow object-as-layout layout-as-object
    ;; 控制
    trap))

(define (prim-name? n) (and (memq n prim-names) #t))

;; 每个原语接受的实参个数（不含 parse 里特判的那些）
(define arity-table
  (hash '+ '(2 . 2) '- '(2 . 2) '* '(2 . 2) '/ '(2 . 2) 'rem '(2 . 2) 'neg '(1 . 1)
        'band '(2 . 2) 'bor '(2 . 2) 'bxor '(2 . 2) 'bnot '(1 . 1)
        'shl '(2 . 2) 'shr '(2 . 2) 'sar '(2 . 2)
        '= '(2 . 2) '!= '(2 . 2) '< '(2 . 2) '<= '(2 . 2) '> '(2 . 2) '>= '(2 . 2)
        'land '(2 . 2) 'lor '(2 . 2) 'lnot '(1 . 1)
        'load '(3 . 3) 'store '(4 . 4) 'memset '(3 . 3) 'memcpy '(3 . 3)
        'ptr-add '(2 . 2) 'ptr-sub '(2 . 2) 'ptr-diff '(2 . 2)
        'ptr-null '(0 . 0) 'ptr-null? '(1 . 1)
        'truncate '(2 . 2) 'zext '(2 . 2) 'sext '(2 . 2) 'bitcast '(2 . 2)
        'ptr->b64 '(1 . 1) 'b64->ptr '(1 . 1)
        'make-foreign '(1 . 1) 'foreign? '(1 . 1) 'foreign-ptr '(1 . 1) 'value-tag '(1 . 1)
        'unsafe-borrow '(1 . 1) 'object-as-layout '(2 . 2) 'layout-as-object '(2 . 2)
        'trap '(1 . 1)))

(define (prim-arity n) (hash-ref arity-table n #f))

;; 分配类原语（safepoint）；boot 层用 with-no-alloc 的检查在 lower 里做
(define (prim-allocating? n) #f)
