#lang racket/base

;; bind-rt-entry 的模块侧解析（12 模块协议扩展）
;;
;;   (bind-rt-entry <name>)
;;
;; 语义：在当前 rt module 中显式声明唯一的 rt 入口函数。
;; 这里只做“形式解析 + 本模块唯一性”；目标必须是本模块 define-fun、
;; 无参数，且全程序唯一，由 driver 检查。
;;
;; 不依赖 asm 的跳转目标来推断 rt entry。

(provide (struct-out raw-rt-entry)
         parse-bind-rt-entries)

(require racket/match)

(struct raw-rt-entry (name) #:transparent)

(define (err fmt . args)
  (apply error 'modules (string-append "modules: " fmt) args))

(define (parse-bind-rt-entries forms)
  (define seen (make-hash))
  (for/list ([d (in-list forms)])
    (match d
      [(list 'bind-rt-entry name)
       (unless (symbol? name)
         (err "bind-rt-entry: name must be a symbol: ~a" name))
       (when (hash-has-key? seen name)
         (err "duplicate bind-rt-entry for ~a" name))
       (hash-set! seen name #t)
       (raw-rt-entry name)]
      [_ (err "bad bind-rt-entry form: ~a" d)])))
