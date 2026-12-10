#lang racket/base

;; provide/require 的 rename/prefix/only/except（12 §5.1–§5.3）

(require rackunit
         racket/list
         racket/match
         "../../driver/api.rkt"
         "../../bir/api.rkt"
         "../../modules/api.rkt"
         "../../rt/api.rkt")

(define lib
  '(module lib rt
     (provide inc put-byte)
     (layout-struct Uart (size 4) (align 4) ((thr b8 0)))
     (define-fun inc ((s64 x)) s64 (return (+ x 1)))
     (define-fun put-byte ((s64 v)) void
       (set! (field-ref (b64->ptr #x10000000) Uart thr) (truncate b8 v))
       (return))))

(define (main-calls pc)
  (define c (findf (lambda (c) (equal? (bir-code-label c) '(app main)))
                   (bir-module-codes (program-compilation-bir pc))))
  (for/list ([i (in-list (bir-code-instrs c))] #:when (i-call? i))
    (i-call-sym i)))

;; 某个模块里某个函数的 key（用来证明导入是别名，指向提供者）
(define (key-of pc path name)
  (define m (findf (lambda (m) (equal? (rt-module-path m) (list path)))
                   (program-compilation-checked pc)))
  (define d (findf (lambda (d) (and (define-fun-expr? d)
                                    (eq? (key-name (define-fun-expr-key d)) name)))
                   (rt-module-defs m)))
  (define-fun-expr-key d))


(define standard-layout
  '(module boot-map layout
     (region text   (base #x80000000) (size #x10000) (align 16) (flags r x))
     (region rodata (after text)      (size #x1000)  (align 16) (flags r))
     (region data   (after rodata)    (size #x20000) (align 16) (flags r w))
     (region bss    (after data)      (size #x10000) (align 16) (flags r w))
     (place rt.boot text text)
     (entry (rt.boot start))))

(define (with-main-entry form)
  (match form
    [(list 'module path lang body ...)
     (list* 'module path lang (cons '(bind-rt-entry main) body))]
    [_ form]))

(define (compile-app app-form)
  (compile-program (list lib (with-main-entry app-form) standard-layout) 'main))

(define (call-names pc) (map key-name (main-calls pc)))

;; 原名导入
(define pc0 (compile-app '(module app rt (require lib)
                            (define-fun main () void (put-byte (inc 1)) (return)))))
(check-equal? (call-names pc0) '(inc put-byte))   ; 实参先求值
(check-eq? (car (main-calls pc0)) (key-of pc0 'lib 'inc))

;; rename-in：本地名变，module symbol 不变（MO4）
(define pc1 (compile-app '(module app rt (require (rename-in lib [inc plus1] [put-byte out]))
                            (define-fun main () void (out (plus1 1)) (return)))))
(check-equal? (call-names pc1) '(inc put-byte))
(check-eq? (car (main-calls pc1)) (key-of pc1 'lib 'inc))

;; 未列出的名字保持原名
(define pc2 (compile-app '(module app rt (require (rename-in lib [inc plus1]))
                            (define-fun main () void (put-byte (plus1 1)) (return)))))
(check-equal? (call-names pc2) '(inc put-byte))

;; prefix-in
(define pc3 (compile-app '(module app rt (require (prefix-in lib: lib))
                            (define-fun main () void (lib:put-byte (lib:inc 1)) (return)))))
(check-equal? (call-names pc3) '(inc put-byte))

;; only-in：没导入的名字不可用
(define pc4 (compile-app '(module app rt (require (only-in lib inc))
                            (define-fun main () void (inc 1) (return)))))
(check-equal? (call-names pc4) '(inc))
(check-exn exn:fail?
           (lambda ()
             (compile-app '(module app rt (require (only-in lib inc))
                            (define-fun main () void (put-byte (inc 1)) (return))))))

;; except-in
(define pc5 (compile-app '(module app rt (require (except-in lib put-byte))
                            (define-fun main () void (inc 1) (return)))))
(check-equal? (call-names pc5) '(inc))
(check-exn exn:fail?
           (lambda ()
             (compile-app '(module app rt (require (except-in lib put-byte))
                            (define-fun main () void (put-byte (inc 1)) (return))))))

;; only-in / except-in / rename-in 里未导出的名字 ⇒ 错误
(for ([app (list '(module app rt (require (only-in lib nope)) (define-fun main () void (return)))
                 '(module app rt (require (except-in lib nope)) (define-fun main () void (return)))
                 '(module app rt (require (rename-in lib [nope x])) (define-fun main () void (return))))])
  (check-exn exn:fail? (lambda () (compile-app app))))

;; 两个模块导入同名不同绑定 ⇒ 错误（MO6）
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module a rt (provide f) (define-fun f () void (return)))
                    '(module b rt (provide f) (define-fun f () void (return)))
                    '(module app rt (require a b) (define-fun main () void (f) (return)))))))

;; provide：rename-out / prefix-out / except-out / all-from-out
(define mid
  '(module mid rt
     (require lib)
     (provide (rename-out [inc bump])
              (prefix-out m: (all-from-out lib))
              (except-out (all-defined-out) helper)
              (all-from-out lib))
     (define-fun helper ((s64 x)) s64 (return x))))

(define pc6 (compile-program (list lib mid
                                   (with-main-entry
                                    '(module app rt (require mid)
                                       (define-fun main () void (m:put-byte (bump 1)) (return))))
                                   standard-layout)
                             'main))
(check-equal? (call-names pc6) '(inc put-byte))
(check-eq? (car (main-calls pc6)) (key-of pc6 'lib 'inc))

;; except-out 真的去掉了 helper
(check-exn exn:fail?
           (lambda ()
             (compile-program (list lib mid
                                    '(module app rt (require mid)
                                      (define-fun main () void (helper 1) (return))))
                              'main)))

;; all-from-out 的 re-export（app 通过 mid 用 lib 的 put-byte）
(check-equal? (call-names (compile-program (list lib mid
                                                (with-main-entry
                                                 '(module app rt (require (only-in mid put-byte))
                                                    (define-fun main () void (put-byte 1) (return))))
                                                standard-layout)
                                          'main))
              '(put-byte))

;; provide 未定义的名字 ⇒ 错误
(check-exn exn:fail?
           (lambda ()
             (compile-program (list '(module a rt (provide nope)
                                      (define-fun f () void (return)))))))

;; 同一导出名指向两个不同绑定 ⇒ 错误
(check-exn exn:fail?
           (lambda ()
             (compile-program (list '(module a rt
                                      (provide x (rename-out [y x]))
                                      (define-var (s64 x) 1)
                                      (define-var (s64 y) 2)
                                      (define-fun main () void (return)))))))

;; 导入与本地定义同名同空间 ⇒ 错误（MO6）
(check-exn exn:fail?
           (lambda ()
             (compile-program (list lib
                                    '(module app rt (require lib)
                                      (define-fun inc ((s64 x)) s64 (return x))
                                      (define-fun main () void (return)))))))

(printf "imports-test: ok\n")
