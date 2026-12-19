#lang racket/base

;; rt frontend flow definition.
;;
;;   macro-module
;;     -> declare   declarations
;;     -> parse     raw-module
;;     -> check     checked-module
;;     -> optimize  typed-module
;;     -> storage   storage-plan
;;     -> lower     core-module
;;
;; The flow manager supplies each stage only the keys it requests.  Passes are
;; unchanged pure functions; no pass sees the flow context or forwards data it
;; does not use.

(provide rt-frontend-flow
         run-rt-frontend-flow)

(require racket/list
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../flow/api.rkt"
         "declare.rkt"
         "parse.rkt"
         "check.rkt"
         "optimize.rkt"
         "storage.rkt"
         "lower.rkt")

(define (ok-output key value diags)
  (if (pair? diags)
      (values #f diags)
      (values (flow-output key value) '())))

(define rt-frontend-flow
  (flow
   'rt-frontend
   (list
    (flow-stage
     'declare
     '(macro-module imports entry-module)
     '(declarations entry-function)
     (lambda (inputs options)
       (define-values (decls diags)
         (declare-rt-module (flow-data-ref inputs 'macro-module)
                            #:imports (flow-data-ref inputs 'imports '())
                            #:scope-world
                            (flow-option-ref options 'scope-world)))
       (if (pair? diags)
           (values #f diags)
           (values
            (append
             (flow-output 'declarations decls)
             (flow-output 'entry-function
                          (module-entry-function
                           decls
                           (flow-data-ref inputs 'entry-module #f))))
            '()))))

    (flow-stage
     'parse
     '(macro-module declarations)
     '(raw-module)
     (lambda (inputs options)
       (define-values (raw diags)
         (parse-rt-module (flow-data-ref inputs 'macro-module)
                          (flow-data-ref inputs 'declarations)
                          #:scope-world
                          (flow-option-ref options 'scope-world)))
       (ok-output 'raw-module raw diags)))

    (flow-stage
     'check
     '(raw-module declarations)
     '(checked-module)
     (lambda (inputs options)
       (define-values (typed diags)
         (check-rt-module (flow-data-ref inputs 'raw-module)
                          (flow-data-ref inputs 'declarations)))
       (ok-output 'checked-module typed diags)))

    (flow-stage
     'optimize
     '(checked-module declarations)
     '(typed-module)
     (lambda (inputs options)
       (define-values (typed diags)
         (optimize-rt-module
          (flow-data-ref inputs 'checked-module)
          (flow-data-ref inputs 'declarations)
          #:const-funs
          (flow-option-ref options 'const-funs #f)
          #:const-values
          (flow-option-ref options 'const-values #f)))
       (ok-output 'typed-module typed diags)))

    (flow-stage
     'storage
     '(typed-module)
     '(storage-plan)
     (lambda (inputs options)
       (define-values (plan diags)
         (plan-rt-module (flow-data-ref inputs 'typed-module)))
       (ok-output 'storage-plan plan diags)))

    (flow-stage
     'lower
     '(typed-module declarations storage-plan entry-function)
     '(core-module)
     (lambda (inputs options)
       (define image-init? (flow-option-ref options 'image-init? #t))
       (define-values (core diags)
         (lower-typed-module (flow-data-ref inputs 'typed-module)
                             (flow-data-ref inputs 'declarations)
                             (flow-data-ref inputs 'storage-plan)
                             #:entry-function
                             (flow-data-ref inputs 'entry-function #f)
                             #:image-init? image-init?))
       (ok-output 'core-module core diags))))))

(define (run-rt-frontend-flow mm
                              #:imports [imports '()]
                              #:entry-module [entry-module #f]
                              #:image-init? [image-init? #t]
                              #:const-funs [const-funs #f]
                              #:const-values [const-values #f]
                              #:scope-world [scope-world (make-scope-world)])
  (run-flow rt-frontend-flow
            (list (cons 'macro-module mm)
                  (cons 'imports imports)
                  (cons 'entry-module entry-module))
            #:options
            (list (cons 'image-init? image-init?)
                  (cons 'const-funs const-funs)
                  (cons 'const-values const-values)
                  (cons 'scope-world scope-world))))
