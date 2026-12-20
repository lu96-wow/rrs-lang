#lang racket/base

;; Compilation flow management layer: data slicing, stage ordering, output
;; validation, diagnostics short-circuit, and printable result/trace.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/common/diagnostic.rkt"
         "../../compiler/flow/api.rkt")

;; A stage sees only the keys it declares; options are separate.
(define seen-inputs '())
(define flow1
  (flow
   'demo
   (list
    (flow-stage
     'seed
     '()
     '(a b)
     (lambda (inputs options)
       (check-equal? inputs '())
       (values (list (cons 'a 1) (cons 'b 2)) '())))
    (flow-stage
     'consume-a
     '(a)
     '(c)
     (lambda (inputs options)
       (set! seen-inputs (map car inputs))
       (check-equal? (flow-option-ref options 'scale) 10)
       (values (list (cons 'c (* 10 (flow-data-ref inputs 'a)))) '())))
    (flow-stage
     'note
     '(b c)
     '()
     (lambda (inputs options)
       (check-true (= 2 (flow-data-ref inputs 'b)))
       (check-true (= 10 (flow-data-ref inputs 'c)))
       (values '() '()))))))

(define-values (r1 d1)
  (run-flow flow1
            '()
            #:options (list (cons 'scale 10))))
(check-equal? d1 '())
(check-true (flow-result? r1))
(check-equal? (flow-result-name r1) 'demo)
(check-equal? (flow-result-status r1) 'ok)
(check-equal? seen-inputs '(a))
(check-equal? (flow-result-ref r1 'a) 1)
(check-equal? (flow-result-ref r1 'b) 2)
(check-equal? (flow-result-ref r1 'c) 10)
(check-equal?
 (flow-result-trace r1)
 '((stage seed ok) (stage consume-a ok) (stage note ok)))

;; Diagnostics stop the flow and stay separate from the data/trace result.
(define failed-flow
  (flow
   'failed-demo
   (list
    (flow-stage
     'ok-stage
     '()
     '(a)
     (lambda (inputs options)
       (values (list (cons 'a 1)) '())))
    (flow-stage
     'bad-stage
     '(a)
     '(b)
     (lambda (inputs options)
       (values #f (list (make-diagnostic 'demo "bad input" 'x)))))
    (flow-stage
     'never
     '(b)
     '(c)
     (lambda (inputs options)
       (error 'flow-test "failed flow continued"))))))

(define-values (r2 d2) (run-flow failed-flow '()))
(check-equal? (flow-result-status r2) 'failed)
(check-equal? (flow-result-ref r2 'a) 1)
(check-false (flow-result-ref r2 'b #f))
(check-equal? (length d2) 1)
(check-equal? (diagnostic-msg (car d2)) "bad input")
(check-equal?
 (flow-result-trace r2)
 '((stage ok-stage ok) (stage bad-stage failed)))

;; Missing inputs and malformed outputs are flow-definition errors.
(define missing-flow
  (flow 'missing
        (list (flow-stage 'uses-x '(x) '(y)
                          (lambda (inputs options)
                            (values (list (cons 'y 1)) '()))))))
(check-exn #rx"missing data keys"
           (lambda () (run-flow missing-flow '())))

(define bad-output-flow
  (flow 'bad-output
        (list (flow-stage 'writes-wrong '() '(x)
                          (lambda (inputs options)
                            (values (list (cons 'z 1)) '()))))))
(check-exn #rx"do not match declared produces"
           (lambda () (run-flow bad-output-flow '())))

;; Duplicate production of an existing key is rejected.
(define duplicate-flow
  (flow 'duplicate
        (list (flow-stage 'a '() '(x)
                          (lambda (inputs options)
                            (values (list (cons 'x 1)) '())))
              (flow-stage 'b '() '(x)
                          (lambda (inputs options)
                            (values (list (cons 'x 2)) '()))))))
(check-exn #rx"redefines data key"
           (lambda () (run-flow duplicate-flow '())))

;; Stage names and flow data keys are explicit and validated.
(check-exn #rx"unique stage names"
           (lambda ()
             (flow 'dup-stages
                   (list (flow-stage 'a '() '()
                                     (lambda (i o) (values '() '())))
                         (flow-stage 'a '() '()
                                     (lambda (i o) (values '() '())))))))
(check-exn #rx"duplicate keys"
           (lambda ()
             (run-flow (flow 'dup-data '())
                       (list (cons 'a 1) (cons 'a 2)))))
(check-equal? (flow-output 'a 1) '((a . 1)))

(printf "tests/flow/flow: ok\n")
