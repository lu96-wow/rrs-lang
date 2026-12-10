#lang racket/base

(require rackunit
         racket/list
         "../../asm/api.rkt")

(define (parse path body [provides '()] [imports (hash)])
  (parse-asm-module path body provides imports))

(define am
  (parse 'boot
         '((label start)
           (la s7 arena)
           (addi s11 s7 64)
           (j start))
         '(start)
         (hash 'arena '(d arena))))

(check-equal? (asm-module-path am) '(boot))
(check-equal? (hash-ref (asm-module-exports am) 'start) '(boot start))
(define blocks (asm-module-blocks am))
(check-equal? (map asm-block-label blocks) '((boot start)))
(check-equal? (asm-block-instrs (car blocks))
              '((la-pcrel s7 (d arena))
                (addi s11 s7 64)
                (j (boot start))))

;; add 也是第一版指令
(check-equal? (asm-block-instrs
               (car (asm-module-blocks
                     (parse 'm '((label start) (add s8 s7 t0))))))
              '((add s8 s7 t0)))

;; 本地 label 遮蔽导入 label
(define shadow
  (parse 'm
         '((label x)
           (j x))
         '()
         (hash 'x '(rt x))))
(check-equal? (asm-block-instrs (car (asm-module-blocks shadow)))
              '((j (m x))))

;; 显式 label chain 直接当目标
(define explicit
  (parse 'm
         '((label start)
           (j (rt boot)))))
(check-equal? (asm-block-instrs (car (asm-module-blocks explicit)))
              '((j (rt boot))))

;; provide 必须是本地 label
(check-exn exn:fail?
           (lambda ()
             (parse 'm '((label start) (j start)) '(nope))))

;; 重复 label
(check-exn exn:fail?
           (lambda ()
             (parse 'm '((label start) (label start)))))

;; 指令必须在 label 之后
(check-exn exn:fail?
           (lambda ()
             (parse 'm '((j start) (label start)))))

;; 未绑定 label
(check-exn exn:fail?
           (lambda ()
             (parse 'm '((label start) (j nope)))))

;; 不支持的指令
(check-exn exn:fail?
           (lambda ()
             (parse 'm '((label start) (add s7 s7 1)))))

;; text 是 section head，不能当本地 label
(check-exn exn:fail?
           (lambda ()
             (parse 'm '((label text) (j text)))))

(printf "asm-parse-test: ok\n")
