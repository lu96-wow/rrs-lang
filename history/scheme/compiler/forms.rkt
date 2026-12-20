#lang racket/base

;; Scheme top-level effective form scanning.
;;
;; Flattens module-level `begin`, unwraps `(replace form)` while remembering
;; the replace flag, and applies replace semantics to local `#%define-values`
;; definitions (same name).  Protocol forms (`require` / `provide`) are kept in
;; source order with their replace flag so the import/provide projections can
;; apply their own replace rules.  Output is printable data:
;;
;;   (list (list form replace?) ...)
;;
;; `form` is still a syntax object; later passes extract data/diagnostics.

(provide effective-scheme-forms
         define-values-name)

(require racket/list
         "../../rt/compiler/common/api.rkt")

(define (syntax-head f)
  (define els (and (stx? f) (syntax-list-elements f)))
  (and els (pair? els) (identifier? (car els)) (stx-e (car els))))

(define (define-values-name f)
  (define els (and (stx? f) (syntax-list-elements f)))
  (and els
       (pair? els)
       (eq? (stx-e (car els)) '#%define-values)
       (= 3 (length els))
       (let ([ids (syntax-list-elements (cadr els))])
         (and ids (= 1 (length ids)) (identifier? (car ids))
              (stx-e (car ids))))))

(define (effective-scheme-forms raw-forms)
  (define entries-rev '()) ; (form replace? key-or-#f)

  (define (walk f replace?)
    (define head (syntax-head f))
    (case head
      [(begin)
       (define es (syntax-list-elements f))
       (for ([x (in-list (cdr es))]) (walk x replace?))]
      [(replace)
       (define es (syntax-list-elements f))
       (when (= 2 (length es))
         (walk (cadr es) #t))]
      [(#%define-values)
       (define key (define-values-name f))
       (when (and replace? key)
         (set! entries-rev
               (filter (lambda (ent)
                         (not (equal? (caddr ent) (list 'value key))))
                       entries-rev)))
       (set! entries-rev
             (cons (list f replace? (and key (list 'value key)))
                   entries-rev))]
      [(require provide)
       (set! entries-rev (cons (list f replace? #f) entries-rev))]
      [else
       (set! entries-rev (cons (list f replace? #f) entries-rev))]))

  (for ([f (in-list raw-forms)]) (walk f #f))
  (map (lambda (ent) (list (car ent) (cadr ent)))
       (reverse entries-rev)))
