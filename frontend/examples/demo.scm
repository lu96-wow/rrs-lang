(module demo scheme
  (define x 10)

  (define (fact n)
    (if (< n 2)
        1
        (* n (fact (- n 1)))))

  (define (classify n)
    (let ((v (fact n)))
      (cond ((> v 100) (quote big))
            ((> v 10) (quote medium))
            (else (quote small)))))

  (define (make-adder n)
    (lambda (m) (+ n m)))

  (define answer (classify 5)))
