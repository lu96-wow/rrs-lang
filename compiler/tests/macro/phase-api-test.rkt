#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../common/api.rkt"
         "../../frontend/reader.rkt"
         "../../macro/api.rkt")

(define (expand-last body)
  (define src (format "(module (app) rt ~a)" body))
  (define forms (read-program-string src #:default-paths '()))
  (define prog (expand-program forms))
  (define mod (macro-program-module prog '(app)))
  (last (map stx->datum (vector->list (macro-module-syntax mod)))))

;; generate-temporaries: ordinary list + syntax list + unique same-name temps
(check-equal? (expand-last
               "(define-syntax m (lambda (stx)
                  (let ([ts (generate-temporaries (list (syntax x) (syntax x)))])
                    (if (or (bound-identifier=? (car ts) (cadr ts))
                            (not (identifier? (car ts))))
                        (raise-syntax-error (quote m) \"bad temporaries\" stx)
                        (syntax (quote ok))))))
                (m)")
              '(quote ok))
(check-equal? (expand-last
               "(define-syntax m (lambda (stx)
                  (let ([ts (generate-temporaries (syntax (x y)))])
                    (if (and (= (length ts) 2) (not (bound-identifier=? (car ts) (cadr ts))))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"bad syntax list\" stx)))))
                (m)")
              '(quote ok))

;; common phase 1 primitives
(check-equal? (expand-last
               "(define-syntax m (lambda (stx)
                  (let* ([xs (cdr (syntax->list stx))]
                         [ys (filter (lambda (v) (not (even? v)))
                                     (map add1 (list 1 2 3 4)))]
                         [z (cadr (list 10 20))])
                    (if (and (= z 20)
                             (= (apply + ys) 8)
                             (eq? (cdr (assq (quote b) (quote ((a . 1) (b . 2))))) 2)
                             (memq (quote c) (quote (a b c)))
                             (= (caddr (list 1 2 3)) 3)
                             (equal? (list* 1 (list 2 3)) (list 1 2 3))
                             (equal? (append* (list (list 1) (list 2 3))) (list 1 2 3)))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"bad primitives\" stx)))))
                (m)")
              '(quote ok))

;; cond test-only evaluates once; => supported
(check-equal? (expand-last
               "(begin-for-syntax (define calls (box 0)))
                (define-syntax m (lambda (stx)
                  (let ([v (cond ((begin (set-box! calls (add1 (unbox calls))) 7)))] )
                    (if (and (= v 7) (= (unbox calls) 1))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"cond duplicate eval\" stx)))))
                (m)")
              '(quote ok))
(check-equal? (expand-last
               "(define-syntax m (lambda (stx)
                  (let ([v (cond ((assq (quote a) (quote ((a . 1)))) => cdr) (else 0))])
                    (if (= v 1) (syntax (quote ok)) (raise-syntax-error (quote m) \"cond =>\" stx)))))
                (m)")
              '(quote ok))

;; local-expand expands nested runtime macros
(check-equal? (expand-last
               "(define-syntax inner (syntax-rules () [(_ x) (list x x)]))
                (define-syntax m (lambda (stx)
                  (let ([out (local-expand (syntax (inner 1)) (syntax-local-context) (quote ()))])
                    (if (eq? (syntax-e (car (syntax->list out))) (quote list))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"local-expand failed\" stx)))))
                (m)")
              '(quote ok))

;; local-expand stop-ids leaves the stopped head unexpanded
(check-equal? (expand-last
               "(define-syntax inner (syntax-rules () [(_ x) (list x)]))
                (define-syntax m (lambda (stx)
                  (let ([out (local-expand (syntax (inner 1)) (syntax-local-context) (list (syntax inner)))])
                    (if (eq? (syntax-e (car (syntax->list out))) (quote inner))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"local-expand stop\" stx)))))
                (m)")
              '(quote ok))

;; syntax-local-value success / failure thunk / phase level
(check-equal? (expand-last
               "(define-syntax m (lambda (stx)
                  (let ([t (syntax-local-value (syntax define-syntax))]
                        [f (syntax-local-value (syntax missing-xyz) (lambda () (quote fallback)))]
                        [ph (syntax-local-phase-level)])
                    (if (and (procedure? t) (eq? f (quote fallback)) (= ph 0))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"syntax-local-value\" stx)))))
                (m)")
              '(quote ok))

;; syntax-track-origin merges properties and builds an origin chain
(check-equal? (expand-last
               "(define-syntax m (lambda (stx)
                  (let* ([old (syntax-property-set stx (quote foo) 1)]
                         [new (syntax (bar))]
                         [res (syntax-track-origin new old (quote tag))])
                    (if (and (= (syntax-property res (quote foo)) 1)
                             (eq? (car (syntax-property res (quote origin))) (quote tag)))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"syntax-track-origin\" stx)))))
                (m)")
              '(quote ok))


;; phase prelude: for/list (single + nested clauses), for, andmap/ormap
(check-equal? (expand-last
               "(define-syntax m (lambda (stx)
                  (let ([a (for/list ([x (list 1 2 3)]) (* x 2))]
                        [b (for/list ([x (list 1 2)] [y (list 10 20)]) (list x y))])
                    (if (and (equal? a (list 2 4 6))
                             (equal? b (list (list 1 10) (list 1 20) (list 2 10) (list 2 20))))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"for/list\" stx)))))
                (m)")
              '(quote ok))
(check-equal? (expand-last
               "(define-syntax m (lambda (stx)
                  (let ([b (box 0)]
                        [c (box 0)])
                    (for ([x (list 1 2 3)]) (set-box! b (+ (unbox b) x)))
                    (for ([x (list 1 2)] [y (list 10 20)])
                      (set-box! c (+ (unbox c) x y)))
                    (if (and (= (unbox b) 6)
                             (= (unbox c) 66)
                             (andmap even? (list 2 4))
                             (not (andmap even? (list 2 3)))
                             (eq? (ormap (lambda (x) (if (even? x) x #f)) (list 1 3 4)) 4)
                             (not (ormap even? (list 1 3))))
                        (syntax (quote ok))
                        (raise-syntax-error (quote m) \"for/andmap/ormap\" stx)))))
                (m)")
              '(quote ok))

;; local-expand + syntax-local-introduce keeps pattern-variable syntax intact
(check-equal? (expand-last
               "(define-syntax inner (syntax-rules () [(_ x) (list x)]))
                (define-syntax m (lambda (stx)
                  (syntax-case stx ()
                    [(_ x)
                     (let ([out (local-expand
                                 (syntax-local-introduce (syntax (inner x)))
                                 (syntax-local-context)
                                 (list))])
                       (if (equal? (syntax->datum out) (quote (list 9)))
                           (syntax (quote ok))
                           (raise-syntax-error (quote m) \"local-expand intro\" stx)))])))
                (m 9)")
              '(quote ok))

(printf "tests/macro/phase-api: ok\n")
