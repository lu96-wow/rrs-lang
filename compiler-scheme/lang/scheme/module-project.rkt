#lang racket/base

;; Scheme module require/provide projection over the shared protocol-spec model.
;;
;; Macro imports/exports are handled by compiler/macro; this pass projects the
;; runtime-value (global id) namespace for the scheme frontend.  Racket-style
;; spec operators are supported: only-in/except-in/prefix-in/rename-in/
;; combine-in/for-phase and all-defined-out/all-from-out/rename-out/prefix-out/
;; except-out/combine-out/for-phase.

(provide parse-scheme-require-form
         parse-scheme-provide-form
         builtin-scheme-module-path?
         require-spec-dependency-paths
         project-require-specs
         materialize-provide-specs)

(require racket/list
         "../../../compiler/common/api.rkt"
         "../../../compiler/common/phase.rkt"
         (prefix-in ms: "../../../compiler/common/module-spec.rkt"))

;; Built-in modules live in the language/runtime boundary rather than as
;; compiled user modules.  `(scheme base)` is the R7RS-small base library
;; facade; its core forms/primitives are recognized by the parser itself.
(define builtin-module-paths
  (list (datum->module-path '#%scheme-default-syntax)
        (datum->module-path '(scheme base))))

(define (builtin-scheme-module-path? p)
  (for/or ([b (in-list builtin-module-paths)])
    (module-path=? b p)))

(define (parse-scheme-require-form form)
  (ms:parse-require-form form))

(define (parse-scheme-provide-form form)
  (ms:parse-provide-form form))

(define (require-spec-dependency-paths spec)
  (filter (lambda (p) (not (builtin-scheme-module-path? p)))
          (ms:require-spec-paths spec)))

(define (name-spec-value-name ns)
  (define space (ms:name-spec-space ns))
  (and (or (not space) (eq? space 'value))
       (ms:name-spec-name ns)))

(define (merge-import-hashes a b)
  (for/fold ([out a]) ([(name entry) (in-hash b)])
    (define old (hash-ref out name #f))
    (when (and old (not (equal? (car old) (car entry))))
      (error 'scheme-require "conflicting imports for ~a" name))
    (hash-set out name entry)))

;; ---------------------------------------------------------------------------
;; require projection: returns hash local-name -> (cons gid source-path)

(define (project-require-spec spec exports-by-path)
  (cond
    [(ms:req-path? spec)
     (define dep (ms:req-path-path spec))
     (if (builtin-scheme-module-path? dep)
         (hash)
         (let ([exports (hash-ref exports-by-path dep (lambda () (hash)))])
           (for/hash ([(name gid) (in-hash exports)])
             (values name (cons gid dep)))))]
    [(ms:req-rename? spec)
     (define inner (project-require-spec (ms:req-rename-inner spec) exports-by-path))
     (for/fold ([out (hash)])
               ([pr (in-list (ms:req-rename-pairs spec))])
       (define old-name (name-spec-value-name (car pr)))
       (define new-name (cadr pr))
       (define entry (and old-name (hash-ref inner old-name #f)))
       (if entry
           (begin
             (when (and (hash-has-key? out new-name)
                        (not (equal? (hash-ref out new-name) entry)))
               (error 'scheme-require "conflicting import rename for ~a" new-name))
             (hash-set out new-name entry))
           out))]
    [(ms:req-only? spec)
     (define inner (project-require-spec (ms:req-only-inner spec) exports-by-path))
     (for/fold ([out (hash)])
               ([ns (in-list (ms:req-only-names spec))])
       (define name (name-spec-value-name ns))
       (define entry (and name (hash-ref inner name #f)))
       (if entry (hash-set out name entry) out))]
    [(ms:req-except? spec)
     (define inner (project-require-spec (ms:req-except-inner spec) exports-by-path))
     (for/fold ([out inner])
               ([ns (in-list (ms:req-except-names spec))])
       (define name (name-spec-value-name ns))
       (if name (hash-remove out name) out))]
    [(ms:req-prefix? spec)
     (define inner (project-require-spec (ms:req-prefix-inner spec) exports-by-path))
     (define prefix (symbol->string (ms:req-prefix-prefix spec)))
     (for/hash ([(name entry) (in-hash inner)])
       (values (string->symbol (string-append prefix (symbol->string name)))
               entry))]
    [(ms:req-combine? spec)
     (for/fold ([out (hash)])
               ([sub (in-list (ms:req-combine-specs spec))])
       (merge-import-hashes out (project-require-spec sub exports-by-path)))]
    [(ms:req-for-phase? spec)
     (if (phase=? (ms:req-for-phase-phase spec) phase-runtime)
         (for/fold ([out (hash)])
                   ([sub (in-list (ms:req-for-phase-specs spec))])
           (merge-import-hashes out (project-require-spec sub exports-by-path)))
         (hash))]
    [else (error 'scheme-require "bad require spec: ~s" spec)]))

(define (project-require-specs specs exports-by-path)
  (for/fold ([out (hash)])
            ([spec (in-list specs)])
    (merge-import-hashes out (project-require-spec spec exports-by-path))))

;; ---------------------------------------------------------------------------
;; provide projection: returns hash public-name -> gid

(define (merge-export-hashes a b)
  (for/fold ([out a]) ([(name gid) (in-hash b)])
    (define old (hash-ref out name #f))
    (when (and old (not (equal? old gid)))
      (error 'scheme-provide "conflicting provides for ~a" name))
    (hash-set out name gid)))

(define (materialize-provide-spec spec self-path local-defs env exports-by-path)
  (cond
    [(ms:provide-name? spec)
     (define space (ms:provide-name-space spec))
     (if (and space (not (eq? space 'value)))
         (hash)
         (let* ([name (ms:provide-name-id spec)]
                [entry (hash-ref env name #f)])
           (unless entry
             (error 'scheme-parse
                    "module ~a provides undefined binding ~a"
                    (module-path->datum self-path) name))
           (hash name (car entry))))]
    [(ms:provide-all-defined? spec)
     (for/hash ([(name gid) (in-hash local-defs)])
       (values name gid))]
    [(ms:provide-rename? spec)
     (for/fold ([out (hash)])
               ([pr (in-list (ms:provide-rename-pairs spec))])
       (define inner (materialize-provide-spec (car pr) self-path local-defs
                                               env exports-by-path))
       (define new-name (cadr pr))
       (cond
         [(zero? (hash-count inner)) out]
         [(= 1 (hash-count inner))
          (define gid (car (hash-values inner)))
          (merge-export-hashes out (hash new-name gid))]
         [else
          (error 'scheme-provide
                 "rename-out expects a single binding, got ~a" (hash-count inner))]))]
    [(ms:provide-prefix? spec)
     (define prefix (symbol->string (ms:provide-prefix-prefix spec)))
     (for/fold ([out (hash)])
               ([sub (in-list (ms:provide-prefix-specs spec))])
       (define inner (materialize-provide-spec sub self-path local-defs
                                               env exports-by-path))
       (define prefixed
         (for/hash ([(name gid) (in-hash inner)])
           (values (string->symbol (string-append prefix (symbol->string name)))
                   gid)))
       (merge-export-hashes out prefixed))]
    [(ms:provide-except? spec)
     (define inner (materialize-provide-spec (ms:provide-except-inner spec)
                                             self-path local-defs env exports-by-path))
     (for/fold ([out inner])
               ([ns (in-list (ms:provide-except-names spec))])
       (define name (name-spec-value-name ns))
       (if name (hash-remove out name) out))]
    [(ms:provide-combine? spec)
     (for/fold ([out (hash)])
               ([sub (in-list (ms:provide-combine-specs spec))])
       (merge-export-hashes
        out
        (materialize-provide-spec sub self-path local-defs env exports-by-path)))]
    [(ms:provide-all-from? spec)
     (define paths (ms:provide-all-from-paths spec))
     (if (null? paths)
         ;; No explicit source path: re-export imported runtime bindings under
         ;; their local names.
         (for/hash ([(name entry) (in-hash env)]
                    #:unless (module-path=? (cdr entry) self-path))
           (values name (car entry)))
         (for/fold ([out (hash)])
                   ([p (in-list paths)])
           (define dep-exports (hash-ref exports-by-path p (lambda () (hash))))
           (merge-export-hashes out dep-exports)))]
    [(ms:provide-for-phase? spec)
     (if (phase=? (ms:provide-for-phase-phase spec) phase-runtime)
         (for/fold ([out (hash)])
                   ([sub (in-list (ms:provide-for-phase-specs spec))])
           (merge-export-hashes
            out
            (materialize-provide-spec sub self-path local-defs env exports-by-path)))
         (hash))]
    [(ms:provide-struct-out? spec)
     (error 'scheme-provide "struct-out is not supported yet")]
    [else (error 'scheme-provide "bad provide spec: ~s" spec)]))

(define (materialize-provide-specs specs self-path local-defs env exports-by-path)
  (for/fold ([out (hash)])
            ([spec (in-list specs)])
    (merge-export-hashes
     out
     (materialize-provide-spec spec self-path local-defs env exports-by-path))))
