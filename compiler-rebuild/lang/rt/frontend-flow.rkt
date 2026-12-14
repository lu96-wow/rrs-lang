#lang racket/base

;; rt frontend flow definition.
;;
;;   macro-module
;;     -> declare   declarations
;;     -> parse     raw-module
;;     -> check     typed-module
;;     -> storage   storage-plan
;;     -> lower     core-module
;;
;; The flow manager supplies each stage only the keys it requests.  Passes are
;; unchanged pure functions; no pass sees the flow context or forwards data it
;; does not use.

(provide rt-frontend-flow
         run-rt-frontend-flow)

(require racket/list
         "../../common/diagnostic.rkt"
         "../../flow/api.rkt"
         "declare.rkt"
         "parse.rkt"
         "check.rkt"
         "storage.rkt"
         "lower.rkt")

(define (single-output key value)
  (list (cons key value)))

(define (ok-outputs key value diags)
  (if (pair? diags)
      (values #f diags)
      (values (single-output key value) '())))

(define rt-frontend-flow
  (flow
   'rt-frontend
   (list
    (flow-stage
     'declare
     '(macro-module imports)
     '(declarations)
     (lambda (inputs options)
       (define-values (decls diags)
         (declare-rt-module (flow-data-ref inputs 'macro-module)
                            #:imports (flow-data-ref inputs 'imports '())))
       (ok-outputs 'declarations decls diags)))

    (flow-stage
     'parse
     '(macro-module declarations)
     '(raw-module)
     (lambda (inputs options)
       (define-values (raw diags)
         (parse-rt-module (flow-data-ref inputs 'macro-module)
                          (flow-data-ref inputs 'declarations)))
       (ok-outputs 'raw-module raw diags)))

    (flow-stage
     'check
     '(raw-module declarations)
     '(typed-module)
     (lambda (inputs options)
       (define-values (typed diags)
         (check-rt-module (flow-data-ref inputs 'raw-module)
                          (flow-data-ref inputs 'declarations)))
       (ok-outputs 'typed-module typed diags)))

    (flow-stage
     'storage
     '(typed-module)
     '(storage-plan)
     (lambda (inputs options)
       (define-values (plan diags)
         (plan-rt-module (flow-data-ref inputs 'typed-module)))
       (ok-outputs 'storage-plan plan diags)))

    (flow-stage
     'lower
     '(typed-module declarations storage-plan)
     '(core-module)
     (lambda (inputs options)
       (define entry (flow-data-ref options 'entry 'main))
       (define image-init? (flow-data-ref options 'image-init? #t))
       (define-values (core diags)
         (lower-typed-module (flow-data-ref inputs 'typed-module)
                             (flow-data-ref inputs 'declarations)
                             (flow-data-ref inputs 'storage-plan)
                             #:entry entry
                             #:image-init? image-init?))
       (ok-outputs 'core-module core diags))))))

(define (run-rt-frontend-flow mm
                              #:imports [imports '()]
                              #:entry [entry 'main]
                              #:image-init? [image-init? #t])
  (run-flow rt-frontend-flow
            (list (cons 'macro-module mm)
                  (cons 'imports imports))
            #:options
            (list (cons 'entry entry)
                  (cons 'image-init? image-init?))))
