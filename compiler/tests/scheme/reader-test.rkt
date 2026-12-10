#lang racket/base

(require rackunit
         "../../syntax/reader.rkt"
         "../../common/syntax.rkt"
         "../../common/scope.rkt")

(define (read1 s [name '<string>])
  (car (read-syntax-string s name)))

(define (d s) (stx->datum (read1 s)))

(check-equal? (d "(a b . c)") '(a b . c))
(check-equal? (d "#(1 two #\\space)") (vector 1 'two #\space))
(check-equal? (d "#u8(1 2 255)") (bytes 1 2 255))
(check-equal? (d "#vu8(3 4)") (bytes 3 4))
(check-equal? (d "#| outer #| inner |# |# 42") 42)
(check-equal? (d "; line\n #;ignored 7") 7)
(check-equal? (d "'x") '(quote x))
(check-equal? (d "`(a ,b ,@c)") '(quasiquote (a (unquote b) (unquote-splicing c))))
(check-equal? (d "#t") #t)
(check-equal? (d "#false") #f)
(check-equal? (d "#\\newline") #\newline)
(check-equal? (d "#\\(") #\()
(check-equal? (d "\"a\\n\\\"b\\\"\"") "a\n\"b\"")
(check-equal? (d "|a b|") '|a b|)
(check-equal? (d "-12") -12)
(check-equal? (d "#x10") 16)

;; Every car/cdr/vector position is a syntax object (S1).
(define p (read1 "(x . y)"))
(check-true (stx? (car (stx-e p))))
(check-true (stx? (cdr (stx-e p))))

(define v (read1 "#(a b)"))
(check-true (for/and ([x (in-vector (stx-e v))]) (stx? x)))

;; Reader srcloc is exact and contains the source name.
(define loc (stx-srcloc (read1 "(a)" 'demo.scm)))
(check-true (srcloc? loc))
(check-equal? (srcloc-source loc) 'demo.scm)
(check-equal? (srcloc-start loc) 0)
(check-equal? (srcloc-end loc) 3)

(check-exn exn:fail? (lambda () (read1 "1.5")))
(check-exn exn:fail? (lambda () (read1 "(a . b c)")))
(check-exn exn:fail? (lambda () (read1 "(a")))

;; 括号类型必须匹配："count 一样多" 不够。(a] 在读入阶段就必须报错。
(check-equal? (d "[a b]") '(a b))
(check-equal? (d "{a b}") '(a b))
(check-exn exn:fail? (lambda () (read1 "(a]")))
(check-exn exn:fail? (lambda () (read1 "[a)")))
(check-exn exn:fail? (lambda () (read1 "(a . b]")))
(check-exn exn:fail? (lambda () (read1 "(a))))")))

;; Fresh reader values have no scopes.
(check-true (scope-set-empty? (stx-scopes (read1 "x"))))
