#lang racket/base

;; 纯 hash/set 小工具（无阶段表示，无其他层依赖）。
;;
;; 这些操作在 CFG 数据流、liveness、干涉图里反复出现。
;; 统一放在这里，避免每个 pass 各写一份，也避免“mutable/immutable”语义漂移：
;;   - hash-union!/hash-union : 右侧覆盖左侧
;;   - hash-minus             : 保留左侧且不在右侧的键
;;   - set->hash              : list -> hash<value, #t>
;;   - hash-copy*             : 复制成 mutable hash

(provide hash-copy*
         hash-union!
         hash-union
         hash-minus
         hash-keep-keys
         set->hash
         dedupe-eq)

;; 按身份（eq?）去重，保持首次出现顺序。
;; 用于 vreg / alloc-node 这类“一个对象代表一个身份”的列表：`remove-duplicates`
;; 默认用 equal?，而这些都是透明 struct，哈希要遍历全部字段——大函数上很贵。
(define (dedupe-eq xs)
  (define seen (make-hasheq))
  (reverse
   (for/fold ([out '()]) ([x (in-list xs)] #:unless (hash-has-key? seen x))
     (hash-set! seen x #t)
     (cons x out))))

(define (hash-copy* h)
  (for/fold ([m (make-hash)]) ([(k v) (in-hash h)])
    (hash-set! m k v)
    m))

(define (hash-union! a b)
  (for ([(k v) (in-hash b)])
    (hash-set! a k v))
  a)

(define (hash-union a b)
  (hash-union! (hash-copy* a) b))

(define (hash-minus a b)
  (for/hash ([(k v) (in-hash a)] #:unless (hash-has-key? b k))
    (values k v)))

(define (hash-keep-keys h keep)
  (for/hash ([(k v) (in-hash h)] #:when (hash-has-key? keep k))
    (values k v)))

(define (set->hash xs)
  (for/hash ([x (in-list xs)])
    (values x #t)))
