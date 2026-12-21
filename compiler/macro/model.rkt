#lang racket/base

;; Macro-frontend data model as structs with explicit printable views.

(provide
 macro-program? macro-program make-macro-program
 macro-program-source-order macro-program-expansion-order
 macro-program-module-table macro-program-modules macro-program-module
 macro-program-module-graph macro-program-macro-graph macro-program-phase-store
 macro-program->datum

 macro-module? macro-module make-macro-module
 macro-module-path macro-module-lang macro-module-scope macro-module-syntax
 macro-module-definitions macro-module-bindings macro-module-protocol
 macro-module-interface macro-module-source-form
 macro-module->datum

 macro-def? macro-def make-macro-def
 macro-def-kind macro-def-phase macro-def-hname macro-def-name
 macro-def-scope-ids macro-def-form-index macro-def-origin macro-def->datum

 macro-binding? macro-binding make-macro-binding
 macro-binding-kind macro-binding-phase macro-binding-hname macro-binding-name
 macro-binding-scope-ids macro-binding-form-index macro-binding-origin
 macro-binding-source-path macro-binding->datum

 macro-import? macro-import make-macro-import macro-import-name
 macro-import-kind macro-import-hname macro-import-phase
 macro-import-source-path macro-import->datum
 macro-export? macro-export make-macro-export macro-export-name
 macro-export-kind macro-export-hname macro-export-phase
 macro-export-origin macro-export->datum

 macro-require? macro-require make-macro-require macro-require-form
 macro-require-paths macro-require-origin macro-require-replace?
 macro-require-imports macro-require->datum
 macro-provide? macro-provide make-macro-provide macro-provide-form
 macro-provide-origin macro-provide-replace? macro-provide-exports
 macro-provide->datum
 macro-protocol? macro-protocol make-macro-protocol
 macro-protocol-requires macro-protocol-provides macro-protocol->datum

 macro-interface? macro-interface make-macro-interface
 macro-interface-path macro-interface-lang macro-interface-exports
 macro-interface-imports macro-interface->datum)

(require racket/list
         racket/vector
         "../common/api.rkt"
         "phase-store.rkt")

(define (->vector xs)
  (cond
    [(vector? xs) xs]
    [(list? xs) (list->vector xs)]
    [else (raise-argument-error '->vector "list or vector" xs)]))

(define (->path p)
  (cond
    [(not p) #f]
    [(module-path? p) p]
    [else (datum->module-path p)]))

;; ---------------------------------------------------------------------------
;; records

(struct macro-def (kind phase hname name scope-ids form-index origin)
  #:property prop:printable
  (lambda (self) (macro-def->datum self)))

(struct macro-binding
  (kind phase hname name scope-ids form-index origin source-path)
  #:property prop:printable
  (lambda (self) (macro-binding->datum self)))

(struct macro-import (name kind hname phase source-path)
  #:property prop:printable
  (lambda (self) (macro-import->datum self)))

(struct macro-export (name kind hname phase origin)
  #:property prop:printable
  (lambda (self) (macro-export->datum self)))

(struct macro-require (form paths origin replace? imports)
  #:property prop:printable
  (lambda (self) (macro-require->datum self)))

(struct macro-provide (form origin replace? exports)
  #:property prop:printable
  (lambda (self) (macro-provide->datum self)))

(struct macro-protocol (requires provides)
  #:property prop:printable
  (lambda (self) (macro-protocol->datum self)))

(struct macro-interface (path lang exports imports)
  #:property prop:printable
  (lambda (self) (macro-interface->datum self)))

(struct macro-module
  (path lang scope syntax definitions bindings protocol interface source-form)
  #:property prop:printable
  (lambda (self) (macro-module->datum self)))

(struct macro-program
  (source-order expansion-order module-table module-graph macro-graph phase-store)
  #:property prop:printable
  (lambda (self) (macro-program->datum self)))

;; ---------------------------------------------------------------------------
;; constructors

(define (make-macro-def kind phase hname name scope-ids form-index origin)
  (macro-def kind phase hname name (->vector scope-ids) form-index origin))

(define (make-macro-binding kind phase hname name scope-ids form-index origin
                            source-path)
  (macro-binding kind phase hname name (->vector scope-ids) form-index origin
                 (->path source-path)))

(define (make-macro-import name kind hname phase source-path)
  (macro-import name kind hname phase (->path source-path)))

(define (make-macro-export name kind hname phase origin)
  (macro-export name kind hname phase origin))

(define (make-macro-require form paths origin replace? imports)
  (macro-require form (->vector paths) origin replace? (->vector imports)))

(define (make-macro-provide form origin replace? exports)
  (macro-provide form origin replace? (->vector exports)))

(define (make-macro-protocol requires provides)
  (macro-protocol (->vector requires) (->vector provides)))

(define (make-macro-interface path lang exports imports)
  (macro-interface (->path path) lang (->vector exports) (->vector imports)))

(define (make-macro-module path lang scope syntax definitions bindings
                           protocol interface source-form)
  (macro-module (->path path) lang scope
                (->vector syntax)
                (->vector definitions)
                (->vector bindings)
                protocol interface source-form))

(define (make-macro-program source-order expansion-order modules
                            module-graph macro-graph phase-store)
  (define order (->vector source-order))
  (define exp-order (->vector expansion-order))
  (define table
    (for/hash ([m (in-list modules)])
      (cond
        [(and (list? m) (= (length m) 2) (macro-module? (cadr m)))
         (values (module-path-key (datum->module-path (car m))) (cadr m))]
        [(macro-module? m)
         (values (module-path-key (macro-module-path m)) m)]
        [else (raise-argument-error 'make-macro-program "module or (path module)" m)])))
  (macro-program order exp-order table module-graph macro-graph phase-store))

(define (macro-program-modules p)
  (for/list ([path (in-vector (macro-program-source-order p))])
    (macro-program-module p path)))

(define (macro-program-module p path)
  (hash-ref (macro-program-module-table p)
            (module-path-key (datum->module-path path))
            #f))

;; ---------------------------------------------------------------------------
;; printable datum views

(define (hname-datum h) (if (hname? h) (hname->datum h) h))
(define (path-datum p) (if (module-path? p) (module-path->datum p) p))

(define (macro-def->datum d)
  (list 'macro-def (macro-def-kind d) (macro-def-phase d)
        (hname-datum (macro-def-hname d)) (macro-def-name d)
        (vector->list (macro-def-scope-ids d)) (macro-def-form-index d)
        (macro-def-origin d)))

(define (macro-binding->datum b)
  (list 'macro-binding (macro-binding-kind b) (macro-binding-phase b)
        (hname-datum (macro-binding-hname b)) (macro-binding-name b)
        (vector->list (macro-binding-scope-ids b))
        (macro-binding-form-index b) (macro-binding-origin b)
        (path-datum (macro-binding-source-path b))))

(define (macro-import->datum i)
  (list 'macro-import (macro-import-name i) (macro-import-kind i)
        (hname-datum (macro-import-hname i)) (macro-import-phase i)
        (path-datum (macro-import-source-path i))))

(define (macro-export->datum e)
  (list 'macro-export (macro-export-name e) (macro-export-kind e)
        (hname-datum (macro-export-hname e)) (macro-export-phase e)
        (macro-export-origin e)))

(define (macro-require->datum r)
  (list 'macro-require
        (stx->datum (macro-require-form r))
        (for/list ([p (in-vector (macro-require-paths r))]) (path-datum p))
        (macro-require-origin r)
        (macro-require-replace? r)
        (for/list ([i (in-vector (macro-require-imports r))])
          (macro-import->datum i))))

(define (macro-provide->datum p)
  (list 'macro-provide
        (stx->datum (macro-provide-form p))
        (macro-provide-origin p)
        (macro-provide-replace? p)
        (for/list ([e (in-vector (macro-provide-exports p))])
          (macro-export->datum e))))

(define (macro-protocol->datum p)
  (list 'macro-protocol
        (for/list ([r (in-vector (macro-protocol-requires p))])
          (macro-require->datum r))
        (for/list ([r (in-vector (macro-protocol-provides p))])
          (macro-provide->datum r))))

(define (macro-interface->datum i)
  (list 'macro-interface
        (path-datum (macro-interface-path i))
        (macro-interface-lang i)
        (for/list ([e (in-vector (macro-interface-exports i))])
          (macro-export->datum e))
        (for/list ([e (in-vector (macro-interface-imports i))])
          (macro-import->datum e))))

(define (macro-module->datum m)
  (list 'macro-module
        (path-datum (macro-module-path m))
        (macro-module-lang m)
        (printable->datum (macro-module-scope m))
        (for/list ([s (in-vector (macro-module-syntax m))]) (stx->datum s))
        (for/list ([d (in-vector (macro-module-definitions m))])
          (macro-def->datum d))
        (for/list ([b (in-vector (macro-module-bindings m))])
          (macro-binding->datum b))
        (macro-protocol->datum (macro-module-protocol m))
        (macro-interface->datum (macro-module-interface m))
        (stx->datum (macro-module-source-form m))))

(define (macro-program->datum p)
  (list 'macro-program
        (for/list ([x (in-vector (macro-program-source-order p))]) (path-datum x))
        (for/list ([x (in-vector (macro-program-expansion-order p))]) (path-datum x))
        (for/list ([path (in-vector (macro-program-source-order p))])
          (list (path-datum path)
                (macro-module->datum (macro-program-module p path))))
        (and (macro-program-module-graph p)
             (printable->datum (macro-program-module-graph p)))
        (and (macro-program-macro-graph p)
             (printable->datum (macro-program-macro-graph p)))
        (phase-store->datum (macro-program-phase-store p))))
