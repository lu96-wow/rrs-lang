#lang racket/base

;; source provenance（design/notes/srcloc-mapping.md）
;;
;; 一个 `source` 是不可变值：`loc` 是真实源码位置（仅 direct 有），
;; `origin` 说明它与源码的关系，`parent` 指回产生它的上游来源。
;;
;;   origin    loc        parent      用途
;;   direct    非 #f      可 #f       逐字对应一个语法节点
;;   derived   可 #f       非 #f      由某个表达式展开 / 搬运 / 合流
;;   synthetic #f         可 #f       纯编译器生成（prologue / label / spill）
;;
;; `#f` 表示 none，是合法值。synthetic / derived 不伪造 srcloc。

(provide (struct-out source)
         direct-source
         derived-source
         synthetic-source
         source-resolve-loc
         source->datum
         sources->datum)

(require racket/list
         "syntax.rkt")

(struct source (loc origin parent) #:transparent)

(define (direct-source loc [parent #f])
  (unless (srcloc? loc)
    (raise-argument-error 'direct-source "srcloc?" loc))
  (source loc 'direct parent))

(define (derived-source parent)
  (unless (or (not parent) (source? parent))
    (raise-argument-error 'derived-source "(or/c source? #f)" parent))
  (source #f 'derived parent))

(define (synthetic-source [parent #f])
  (unless (or (not parent) (source? parent))
    (raise-argument-error 'synthetic-source "(or/c source? #f)" parent))
  (source #f 'synthetic parent))

;; 沿 parent 链解析出最近的真实 srcloc；没有就是 #f。
(define (source-resolve-loc s)
  (cond
    [(not s) #f]
    [(source-loc s) => values]
    [else (source-resolve-loc (source-parent s))]))

;; ---------------------------------------------------------------------------
;; 序列化

(define (srcloc->datum loc)
  (and loc
       (list (srcloc-source loc) (srcloc-start loc) (srcloc-end loc))))

(define (source->datum s)
  (and s
       (list (srcloc->datum (source-loc s))
             (source-origin s)
             (source->datum (source-parent s)))))

;; 把一组 source 按给定顺序去重成索引表（0 = none）。
;; 返回 (values entries indices)，indices : source -> index。
;; 顺序由调用方给出的序列决定，不依赖 hash 遍历（SRC8）。
(define (sources->datum sources)
  (define table (make-hash))
  (define rev '())
  (define next 0)
  (hash-set! table #f 0)
  (set! rev (cons #f rev))
  ;; parent 先于 child 编号，保证索引表可以从前到后解析。
  (define (intern! s)
    (cond
      [(not s) 0]
      [(hash-ref table s #f)]
      [else
       (define p (intern! (source-parent s)))
       (define idx (add1 next))
       (set! next idx)
       (hash-set! table s idx)
       (set! rev (cons s rev))
       idx]))
  (for ([s (in-list sources)]) (intern! s))
  (values
   (for/list ([s (in-list (reverse rev))] [idx (in-naturals)])
     (cond
       [(not s) (list idx #f)]
       [else
        (list idx
              (srcloc->datum (source-loc s))
              (source-origin s)
              (hash-ref table (source-parent s) 0))]))
   table))
