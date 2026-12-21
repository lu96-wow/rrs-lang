#lang racket/base

;; Pure require/provide surface syntax model.
;;
;; Specs are variant structs, not tagged lists.  Parsing accepts syntax objects;
;; paths become `path-value` values.  This module only owns parsing and datum
;; views — macro projection lives in the macro layer.

(provide
 name-spec? name-spec name-spec-space name-spec-name name-spec->datum

 req-path? req-path req-path-path
 req-rename? req-rename req-rename-path req-rename-pairs
 req-prefix? req-prefix req-prefix-prefix req-prefix-inner
 req-only? req-only req-only-path req-only-names
 req-except? req-except req-except-path req-except-names
 req-for-phase? req-for-phase req-for-phase-phase req-for-phase-specs
 require-spec?
 parse-require-spec parse-require-form
 require-spec-paths require-spec-items
 require-spec-may-import-macro? require-spec->datum
 require-item? require-item require-item-phase require-item-spec

 provide-name? provide-name provide-name-space provide-name-id
 provide-all-defined? provide-all-defined
 provide-struct-out? provide-struct-out provide-struct-out-id
 provide-all-from? provide-all-from provide-all-from-paths
 provide-rename? provide-rename provide-rename-pairs
 provide-prefix? provide-prefix provide-prefix-prefix provide-prefix-specs
 provide-except? provide-except provide-except-inner provide-except-names
 provide-for-phase? provide-for-phase provide-for-phase-phase provide-for-phase-specs
 provide-spec? parse-provide-form parse-provide-spec provide-spec->datum)

(require racket/list
         racket/match
         "printable.rkt"
         "syntax.rkt"
         "path.rkt"
         "phase.rkt"
         "diagnostic.rkt"
         "error.rkt")

;; ---------------------------------------------------------------------------
;; name specs

(struct name-spec (space name)
  #:property prop:printable
  (lambda (self) (name-spec->datum self)))

(define (parse-name-spec stx)
  (define d (stx->datum stx))
  (cond
    [(symbol? d) (name-spec #f d)]
    [(and (pair? d)
          (= (length d) 2)
          (memq (car d) '(value type macro label))
          (symbol? (cadr d)))
     (name-spec (car d) (cadr d))]
    [else
     (raise-syntax-error 'module-spec "bad name spec" stx)]))

(define (name-spec->datum n)
  (if (name-spec-space n)
      (list (name-spec-space n) (name-spec-name n))
      (name-spec-name n)))

;; ---------------------------------------------------------------------------
;; require specs

(struct req-path (path)
  #:property prop:printable
  (lambda (self)
    (list 'req-path (module-path->datum (req-path-path self)))))

(struct req-rename (path pairs)
  #:property prop:printable
  (lambda (self) (require-spec->datum self)))

(struct req-prefix (prefix inner)
  #:property prop:printable
  (lambda (self) (require-spec->datum self)))

(struct req-only (path names)
  #:property prop:printable
  (lambda (self) (require-spec->datum self)))

(struct req-except (path names)
  #:property prop:printable
  (lambda (self) (require-spec->datum self)))

(struct req-for-phase (phase specs)
  #:property prop:printable
  (lambda (self) (require-spec->datum self)))

(define (require-spec? x)
  (or (req-path? x) (req-rename? x) (req-prefix? x)
      (req-only? x) (req-except? x) (req-for-phase? x)))

(define (parse-path-stx stx)
  (datum->module-path (stx->datum stx)))

(define require-operators
  '(rename-in prefix-in only-in except-in for-phase for-syntax))

(define (proper-elements stx who)
  (define els (syntax-list-elements stx))
  (unless els
    (raise-syntax-error who "expected a proper list" stx))
  els)

(define (parse-require-spec spec)
  (define head (and (stx? spec) (syntax-head-symbol spec)))
  (cond
    [(and head (memq head require-operators))
     (define els (proper-elements spec 'module-spec))
     (case head
       [(rename-in)
        (unless (>= (length els) 2)
          (raise-syntax-error 'module-spec "bad rename-in" spec))
        (req-rename
         (parse-path-stx (cadr els))
         (for/list ([pr (in-list (cddr els))])
           (define pe (proper-elements pr 'module-spec))
           (unless (and (= (length pe) 2)
                        (identifier? (cadr pe)))
             (raise-syntax-error 'module-spec "bad rename-in pair" pr))
           (list (parse-name-spec (car pe)) (stx-e (cadr pe)))))]
       [(prefix-in)
        (unless (= (length els) 3)
          (raise-syntax-error 'module-spec "bad prefix-in" spec))
        (define prefix (cadr els))
        (unless (identifier? prefix)
          (raise-syntax-error 'module-spec "prefix must be an identifier" prefix))
        (req-prefix (stx-e prefix) (parse-require-spec (caddr els)))]
       [(only-in)
        (unless (>= (length els) 2)
          (raise-syntax-error 'module-spec "bad only-in" spec))
        (req-only (parse-path-stx (cadr els))
                  (map parse-name-spec (cddr els)))]
       [(except-in)
        (unless (>= (length els) 2)
          (raise-syntax-error 'module-spec "bad except-in" spec))
        (req-except (parse-path-stx (cadr els))
                    (map parse-name-spec (cddr els)))]
       [(for-phase)
        (unless (>= (length els) 3)
          (raise-syntax-error 'module-spec "bad for-phase require" spec))
        (define ph-stx (cadr els))
        (define phase (and (identifier? ph-stx) (stx-e ph-stx)))
        (unless (phase-name? phase)
          (raise-syntax-error 'module-spec "unknown phase" ph-stx))
        (req-for-phase phase (map parse-require-spec (cddr els)))]
       [(for-syntax)
        (unless (>= (length els) 2)
          (raise-syntax-error 'module-spec "bad for-syntax require" spec))
        (req-for-phase phase-syntax (map parse-require-spec (cdr els)))])]
    [(or (identifier? spec) (syntax-list? spec))
     (req-path (parse-path-stx spec))]
    [else
     (raise-syntax-error 'module-spec "bad require spec" spec)]))

(define (parse-require-form form)
  (define els (proper-elements form 'require))
  (unless (and (pair? els) (eq? (stx->datum (car els)) 'require))
    (raise-syntax-error 'require "expected a require form" form))
  (map parse-require-spec (cdr els)))

(struct require-item (phase spec)
  #:property prop:printable
  (lambda (self)
    (list 'require-item (require-item-phase self)
          (require-spec->datum (require-item-spec self)))))

(define (require-spec-paths spec)
  (define s (if (require-spec? spec) spec (parse-require-spec spec)))
  (cond
    [(req-path? s) (list (req-path-path s))]
    [(req-rename? s) (list (req-rename-path s))]
    [(req-prefix? s) (require-spec-paths (req-prefix-inner s))]
    [(req-only? s) (list (req-only-path s))]
    [(req-except? s) (list (req-except-path s))]
    [(req-for-phase? s)
     (append* (map require-spec-paths (req-for-phase-specs s)))]))

(define (require-spec-items spec [base-phase phase-runtime])
  (let loop ([s (if (require-spec? spec) spec (parse-require-spec spec))]
             [phase base-phase])
    (cond
      [(req-for-phase? s)
       (append*
        (for/list ([inner (in-list (req-for-phase-specs s))])
          (loop inner (req-for-phase-phase s))))]
      [else (list (require-item phase s))])))

(define (name-spec-may-be-macro? n)
  (let ([sp (name-spec-space n)])
    (or (not sp) (eq? sp 'macro))))

(define (require-spec-may-import-macro? spec)
  (define s (if (require-spec? spec) spec (parse-require-spec spec)))
  (cond
    [(req-path? s) #t]
    [(req-rename? s)
     (for/or ([pr (in-list (req-rename-pairs s))])
       (name-spec-may-be-macro? (car pr)))]
    [(req-prefix? s) (require-spec-may-import-macro? (req-prefix-inner s))]
    [(req-only? s)
     (for/or ([n (in-list (req-only-names s))])
       (name-spec-may-be-macro? n))]
    [(req-except? s) #t]
    [(req-for-phase? s)
     (for/or ([inner (in-list (req-for-phase-specs s))])
       (require-spec-may-import-macro? inner))]))

(define (require-spec->datum spec)
  (cond
    [(req-path? spec)
     (module-path->datum (req-path-path spec))]
    [(req-rename? spec)
     (list 'rename-in
           (module-path->datum (req-rename-path spec))
           (for/list ([pr (in-list (req-rename-pairs spec))])
             (list (name-spec->datum (car pr)) (cadr pr))))]
    [(req-prefix? spec)
     (list 'prefix-in (req-prefix-prefix spec)
           (require-spec->datum (req-prefix-inner spec)))]
    [(req-only? spec)
     (cons 'only-in
           (cons (module-path->datum (req-only-path spec))
                 (map name-spec->datum (req-only-names spec))))]
    [(req-except? spec)
     (cons 'except-in
           (cons (module-path->datum (req-except-path spec))
                 (map name-spec->datum (req-except-names spec))))]
    [(req-for-phase? spec)
     (cons 'for-phase
           (cons (req-for-phase-phase spec)
                 (map require-spec->datum (req-for-phase-specs spec))))]
    [else spec]))

;; ---------------------------------------------------------------------------
;; provide specs

(struct provide-name (space id)
  #:property prop:printable
  (lambda (self) (provide-spec->datum self)))

(struct provide-all-defined ()
  #:property prop:printable
  (lambda (self) '(all-defined-out)))

(struct provide-struct-out (id)
  #:property prop:printable
  (lambda (self) (provide-spec->datum self)))

(struct provide-all-from (paths)
  #:property prop:printable
  (lambda (self) (provide-spec->datum self)))

(struct provide-rename (pairs)
  #:property prop:printable
  (lambda (self) (provide-spec->datum self)))

(struct provide-prefix (prefix specs)
  #:property prop:printable
  (lambda (self) (provide-spec->datum self)))

(struct provide-except (inner names)
  #:property prop:printable
  (lambda (self) (provide-spec->datum self)))

(struct provide-for-phase (phase specs)
  #:property prop:printable
  (lambda (self) (provide-spec->datum self)))

(define (provide-spec? x)
  (or (provide-name? x) (provide-all-defined? x) (provide-struct-out? x)
      (provide-all-from? x) (provide-rename? x) (provide-prefix? x)
      (provide-except? x) (provide-for-phase? x)))

(define (provide-form-specs form)
  (define els (proper-elements form 'provide))
  (define head (and (pair? els) (stx->datum (car els))))
  (cond
    [(eq? head 'replace)
     (unless (= (length els) 2)
       (raise-syntax-error 'replace "expected (replace form)" form))
     (provide-form-specs (cadr els))]
    [(eq? head 'provide) (cdr els)]
    [else (raise-syntax-error 'provide "expected a provide form" form)]))

(define (parse-provide-form form)
  (map parse-provide-spec (provide-form-specs form)))

(define (provide-id-sym id)
  (unless (identifier? id)
    (raise-syntax-error 'provide "expected identifier" id))
  (stx-e id))

(define (parse-provide-spec spec)
  (cond
    [(identifier? spec) (provide-name #f (stx-e spec))]
    [else
     (define els (proper-elements spec 'provide))
     (unless (pair? els)
       (raise-syntax-error 'provide "bad provide spec" spec))
     (define head (and (identifier? (car els)) (stx-e (car els))))
     (case head
       [(value type macro label)
        (unless (and (= (length els) 2) (identifier? (cadr els)))
          (raise-syntax-error 'provide "bad provide name spec" spec))
        (provide-name head (stx-e (cadr els)))]
       [(all-defined-out)
        (unless (= (length els) 1)
          (raise-syntax-error 'provide "bad all-defined-out" spec))
        (provide-all-defined)]
       [(struct-out)
        (unless (and (= (length els) 2) (identifier? (cadr els)))
          (raise-syntax-error 'provide "bad struct-out" spec))
        (provide-struct-out (stx-e (cadr els)))]
       [(all-from-out)
        (provide-all-from (map parse-path-stx (cdr els)))]
       [(rename-out)
        (provide-rename
         (for/list ([pr (in-list (cdr els))])
           (define pe (proper-elements pr 'provide))
           (unless (and (= (length pe) 2) (identifier? (cadr pe)))
             (raise-syntax-error 'provide "bad rename-out pair" pr))
           (list (parse-provide-spec (car pe)) (stx-e (cadr pe)))))]
       [(prefix-out)
        (unless (>= (length els) 3)
          (raise-syntax-error 'provide "bad prefix-out" spec))
        (define prefix (cadr els))
        (unless (identifier? prefix)
          (raise-syntax-error 'provide "prefix must be an identifier" prefix))
        (provide-prefix (stx-e prefix) (map parse-provide-spec (cddr els)))]
       [(except-out)
        (unless (>= (length els) 2)
          (raise-syntax-error 'provide "bad except-out" spec))
        (provide-except (parse-provide-spec (cadr els))
                        (map parse-name-spec (cddr els)))]
       [(for-phase)
        (unless (>= (length els) 3)
          (raise-syntax-error 'provide "bad for-phase provide" spec))
        (define ph-stx (cadr els))
        (define phase (and (identifier? ph-stx) (stx-e ph-stx)))
        (unless (phase-name? phase)
          (raise-syntax-error 'provide "unknown phase" ph-stx))
        (provide-for-phase phase (map parse-provide-spec (cddr els)))]
       [(for-syntax)
        (unless (>= (length els) 2)
          (raise-syntax-error 'provide "bad for-syntax provide" spec))
        (provide-for-phase phase-syntax (map parse-provide-spec (cdr els)))]
       [else
        (raise-syntax-error 'provide "bad provide spec" spec)])]))

(define (provide-spec->datum spec)
  (cond
    [(provide-name? spec)
     (if (provide-name-space spec)
         (list (provide-name-space spec) (provide-name-id spec))
         (provide-name-id spec))]
    [(provide-all-defined? spec) '(all-defined-out)]
    [(provide-struct-out? spec)
     (list 'struct-out (provide-struct-out-id spec))]
    [(provide-all-from? spec)
     (cons 'all-from-out
           (map module-path->datum (provide-all-from-paths spec)))]
    [(provide-rename? spec)
     (cons 'rename-out
           (for/list ([pr (in-list (provide-rename-pairs spec))])
             (list (provide-spec->datum (car pr)) (cadr pr))))]
    [(provide-prefix? spec)
     (cons 'prefix-out
           (cons (provide-prefix-prefix spec)
                 (map provide-spec->datum (provide-prefix-specs spec))))]
    [(provide-except? spec)
     (cons 'except-out
           (cons (provide-spec->datum (provide-except-inner spec))
                 (map name-spec->datum (provide-except-names spec))))]
    [(provide-for-phase? spec)
     (cons 'for-phase
           (cons (provide-for-phase-phase spec)
                 (map provide-spec->datum (provide-for-phase-specs spec))))]
    [else spec]))
