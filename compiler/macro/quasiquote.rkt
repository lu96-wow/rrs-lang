#lang racket/base

;; Phase quasiquote.
;;
;; Scheme-style datum construction:
;;
;;   (quasiquote (a (unquote x) (unquote-splicing xs)))
;;
;; The transformer returns ordinary phase code.  Unquoted expressions are
;; evaluated at phase 1; the result is a datum (it may contain syntax objects),
;; just like Scheme's quasiquote.

(provide transformer-quasiquote)

(require racket/list
         "../common/api.rkt"
         "context.rkt"
         "../common/error.rkt"
         "syntax-pattern.rkt")

(define (form head args loc)
  (make-form-syntax (make-introduced-id head loc) loc empty-scope-set args))

(define (quote-form d loc)
  (form 'quote (list d) loc))

(define (list-form args loc)
  (form 'list args loc))

(define (append-form args loc)
  (form 'append args loc))

(define (symbol-id sym loc)
  (datum->syntax #f sym))

(define (head-symbol s)
  (define e (syntax-list-elements s))
  (and e (identifier? (car e)) (stx-e (car e))))

(define (qq-error msg form)
  (raise-syntax-error 'quasiquote msg form))

;; qq-expand : stx × level × loc × mode -> phase expression
;; mode : 'value | 'list | 'vector
(define (qq-expand tmpl level loc mode)
  (cond
    [(pair? (stx-e tmpl))
     (define-values (e tail) (split-syntax-list tmpl))
     (define proper? (syntax-end? tail))
     (define head (and (pair? e) (identifier? (car e)) (stx-e (car e))))
     (cond
       [(and proper? (eq? head 'unquote))
        (unless (= (length e) 2)
          (qq-error "expected (unquote expr)" tmpl))
        (cond
          [(= level 1) (cadr e)]
          [else
           (list-form (list (quote-form (symbol-id 'unquote loc) loc)
                            (qq-expand (cadr e) (sub1 level) loc 'value))
                      loc)])]
       [(and proper? (eq? head 'unquote-splicing))
        (unless (= (length e) 2)
          (qq-error "expected (unquote-splicing expr)" tmpl))
        (cond
          [(= level 1)
           (if (eq? mode 'list)
               (cadr e)
               (qq-error "unquote-splicing is only valid in a list or vector" tmpl))]
          [else
           (list-form (list (quote-form (symbol-id 'unquote-splicing loc) loc)
                            (qq-expand (cadr e) (sub1 level) loc 'value))
                      loc)])]
       [(and proper? (eq? head 'quasiquote))
        (unless (= (length e) 2)
          (qq-error "expected (quasiquote template)" tmpl))
        (list-form (list (quote-form (symbol-id 'quasiquote loc) loc)
                         (qq-expand (cadr e) (add1 level) loc 'value))
                   loc)]
       [else (qq-list e (if proper? #f tail) level loc)])]
    [(vector? (stx-e tmpl))
     (define elems (vector->list (stx-e tmpl)))
     (form 'list->vector
           (list (qq-list elems #f level loc))
           loc)]
    [else (quote-form tmpl loc)]))

;; qq-list : (listof stx) × tail-stx-or-#f × level × loc
;; Generates an expression that builds a list, handling level-1 splices.
(define (qq-list elems tail level loc)
  (define parts
    (for/list ([el (in-list elems)])
      (define e (syntax-list-elements el))
      (define head (and e (identifier? (car e)) (stx-e (car e))))
      (cond
        [(and (= level 1) (eq? head 'unquote-splicing))
         (unless (and e (= (length e) 2))
           (qq-error "expected (unquote-splicing expr)" el))
         (list 'splice (cadr e))]
        [else
         (list 'item (qq-expand el level loc 'value))])))
  (define (part-expr p)
    (case (car p)
      [(splice) (cadr p)]
      [else (list-form (list (cadr p)) loc)]))
  (cond
    [(null? parts)
     (if tail
         (qq-expand tail level loc 'value)
         (quote-form (datum->syntax #f '()) loc))]
    [(and (null? (cdr parts)) (not tail))
     (define p (car parts))
     (if (eq? (car p) 'splice)
         (append-form (list (cadr p) (quote-form (datum->syntax #f '()) loc)) loc)
         (part-expr p))]
    [else
     (define args
       (append (map part-expr parts)
               (if tail (list (qq-expand tail level loc 'value)) '())))
     (append-form args loc)]))

(define (transformer-quasiquote stx)
  (define e (syntax-list-elements stx))
  (unless (and e (= (length e) 2))
    (raise-syntax-error 'quasiquote "expected (quasiquote template)" stx))
  (qq-expand (cadr e) 1 (stx-srcloc stx) 'value))
