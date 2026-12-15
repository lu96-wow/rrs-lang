#lang racket/base

;; Compilation flow management layer.
;;
;; A flow is an ordered list of stages.  Each stage declares:
;;
;;   - the data keys it requires;
;;   - the data keys it produces;
;;   - a pure step function `(inputs options -> (values outputs diagnostics))`.
;;
;; The flow manager owns the data alist and passes a stage only the slice it
;; requested.  Passes never receive the flow context and never forward data
;; they do not use.  Stage results are printable tagged-list data; diagnostics
;; are returned separately as data.

(provide flow-stage?
         make-flow-stage flow-stage
         flow-stage-name flow-stage-requires flow-stage-produces flow-stage-run
         flow?
         make-flow flow
         flow-name flow-stages
         run-flow
         flow-result?
         flow-result
         flow-result-name flow-result-status flow-result-data flow-result-trace
         flow-data-ref flow-option-ref flow-result-ref
         flow-output)

(require racket/list)

(define (tagged? x tag) (and (pair? x) (eq? (car x) tag)))
(define (field x key) (cadr (assq key (cdr x))))

;; ---------------------------------------------------------------------------
;; flow descriptions

(define (key-list? x)
  (and (list? x)
       (andmap symbol? x)
       (= (length x) (length (remove-duplicates x)))))

(define (flow-stage? x) (tagged? x 'flow-stage))
(define (make-flow-stage name requires produces run)
  (unless (symbol? name)
    (raise-argument-error 'make-flow-stage "symbol?" name))
  (unless (key-list? requires)
    (raise-argument-error 'make-flow-stage "(listof symbol?)" requires))
  (unless (key-list? produces)
    (raise-argument-error 'make-flow-stage "(listof symbol?)" produces))
  (unless (procedure? run)
    (raise-argument-error 'make-flow-stage "procedure?" run))
  (list 'flow-stage
        (list 'name name)
        (list 'requires requires)
        (list 'produces produces)
        (list 'run run)))
(define flow-stage make-flow-stage)
(define (flow-stage-name s) (field s 'name))
(define (flow-stage-requires s) (field s 'requires))
(define (flow-stage-produces s) (field s 'produces))
(define (flow-stage-run s) (field s 'run))

(define (flow? x) (tagged? x 'flow))
(define (make-flow name stages)
  (unless (symbol? name)
    (raise-argument-error 'make-flow "symbol?" name))
  (unless (and (list? stages) (andmap flow-stage? stages))
    (raise-argument-error 'make-flow "(listof flow-stage?)" stages))
  (define names (map flow-stage-name stages))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-argument-error 'make-flow "unique stage names" names))
  (list 'flow
        (list 'name name)
        (list 'stages stages)))
(define flow make-flow)
(define (flow-name f) (field f 'name))
(define (flow-stages f) (field f 'stages))

;; ---------------------------------------------------------------------------
;; data and result

(define (data-alist? x)
  (and (list? x)
       (andmap (lambda (e)
                 (and (pair? e) (symbol? (car e))))
               x)))

(define (alist-ref alist key default)
  (define hit (assq key alist))
  (if hit (cdr hit) default))

(define (flow-data-ref data key [default #f])
  (alist-ref data key default))

(define (flow-option-ref options key [default #f])
  (alist-ref options key default))

(define (flow-output key value)
  (unless (symbol? key)
    (raise-argument-error 'flow-output "symbol?" key))
  (list (cons key value)))

(define (flow-result? x) (tagged? x 'flow-result))
(define (flow-result name status data trace)
  (list 'flow-result
        (list 'name name)
        (list 'status status)
        (list 'data data)
        (list 'trace trace)))
(define (flow-result-name r) (field r 'name))
(define (flow-result-status r) (field r 'status))
(define (flow-result-data r) (field r 'data))
(define (flow-result-trace r) (field r 'trace))

(define (flow-result-ref result key [default #f])
  (flow-data-ref (flow-result-data result) key default))

(define (check-alist who x)
  (unless (data-alist? x)
    (raise-argument-error 'run-flow "keyed alist with symbol keys" x))
  (define keys (map car x))
  (unless (= (length keys) (length (remove-duplicates keys)))
    (error 'flow "~a has duplicate keys: ~s" who keys)))

;; ---------------------------------------------------------------------------
;; runner

(define (sort-keys ks) (sort ks symbol<?))

(define (normalize-outputs stage outputs)
  (define name (flow-stage-name stage))
  (define produces (flow-stage-produces stage))
  (cond
    [(null? produces)
     (unless (and (list? outputs) (null? outputs))
       (error 'flow
              "stage ~a declares no outputs but returned ~s"
              name outputs))
     '()]
    [else
     (unless (data-alist? outputs)
       (error 'flow
              "stage ~a outputs must be a data alist, got ~s"
              name outputs))
     (define keys (map car outputs))
     (unless (and (= (length keys) (length produces))
                  (equal? (sort-keys keys) (sort-keys produces)))
       (error 'flow
              "stage ~a output keys ~s do not match declared produces ~s"
              name keys produces))
     (for/list ([k (in-list produces)])
       (cons k (flow-data-ref outputs k)))]))

(define (run-flow fl initial-data #:options [options '()])
  (unless (flow? fl)
    (raise-argument-error 'run-flow "flow?" fl))
  (check-alist 'initial-data initial-data)
  (check-alist 'options options)
  (define name (flow-name fl))
  (let loop ([remaining (flow-stages fl)]
             [data initial-data]
             [trace-rev '()])
    (cond
      [(null? remaining)
       (values (flow-result name 'ok data (reverse trace-rev)) '())]
      [else
       (define stage (car remaining))
       (define stage-name (flow-stage-name stage))
       (define requires (flow-stage-requires stage))
       (define missing
         (for/list ([k (in-list requires)]
                    #:unless (assq k data))
           k))
       (unless (null? missing)
         (error 'flow
                "stage ~a requires missing data keys: ~s"
                stage-name missing))
       (define inputs
         (for/list ([k (in-list requires)])
           (assq k data)))
       (define-values (outputs diags)
         ((flow-stage-run stage) inputs options))
       (unless (list? diags)
         (error 'flow
                "stage ~a returned malformed diagnostics: ~s"
                stage-name diags))
       (cond
         [(pair? diags)
          (values
           (flow-result name 'failed data
                        (reverse
                         (cons (list 'stage stage-name 'failed) trace-rev)))
           diags)]
         [else
          (define outputs* (normalize-outputs stage outputs))
          (for ([k (in-list (flow-stage-produces stage))])
            (when (assq k data)
              (error 'flow
                     "stage ~a redefines data key ~a"
                     stage-name k)))
          (loop (cdr remaining)
                (append data outputs*)
                (cons (list 'stage stage-name 'ok) trace-rev))])])))
