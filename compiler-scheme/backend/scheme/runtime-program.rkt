#lang racket/base

;; Built-in scheme-runtime source loader (design/scheme-runtime.md §4.1).
;;
;; Runtime modules live in lang-lib/scheme-runtime/*.sr and are parsed directly
;; with the scheme-runtime reader/parser (no user macro expansion).

(provide load-builtin-scheme-runtime-program
         combine-scheme-runtime-programs)

(require racket/file
         racket/list
         racket/path
         racket/runtime-path
         racket/vector
         "../../../compiler/common/api.rkt"
         "../../reader/scheme-runtime.rkt"
         "../../lang/scheme-runtime/ast.rkt"
         "../../lang/scheme-runtime/frontend.rkt")

(define-runtime-path runtime-dir "../../lang-lib/scheme-runtime")

(define cached (box #f))

(define (runtime-source-files)
  (define files
    (sort
     (for/list ([p (in-list (directory-list runtime-dir))]
                #:when (and (file-exists? (build-path runtime-dir p))
                            (regexp-match? #rx"\\.sr$" (path->string p))))
       (build-path runtime-dir p))
     path<?))
  (unless (pair? files)
    (error 'scheme-runtime "no scheme-runtime source files in ~a" runtime-dir))
  files)

(define (read-runtime-module-forms file)
  (define name (path->string file))
  (define forms (read-program-string (file->string file) name))
  (filter (lambda (f)
            (define els (syntax-list-elements f))
            (and els (>= (length els) 4)
                 (identifier? (car els))
                 (eq? (stx-e (car els)) 'module)))
          forms))

(define (load-builtin-scheme-runtime-program)
  (or (unbox cached)
      (let* ([forms (append* (for/list ([f (in-list (runtime-source-files))])
                               (read-runtime-module-forms f)))]
             [prog (parse-scheme-runtime-program forms)])
        (set-box! cached prog)
        prog)))

(define (combine-scheme-runtime-programs a b)
  (if (not b)
      a
      (let ()
        (define labels (make-hash))
        (define (add! l who)
          (when (hash-has-key? labels l)
            (error 'scheme-runtime "duplicate runtime label ~a (~a)" l who))
          (hash-set! labels l who))
        (for ([f (in-vector (sr-program-functions a))])
          (add! (sr-function-id f) 'builtin))
        (for ([g (in-vector (sr-program-raw-globals a))])
          (add! g 'builtin))
        (for ([f (in-vector (sr-program-functions b))])
          (add! (sr-function-id f) 'extra))
        (for ([g (in-vector (sr-program-raw-globals b))])
          (add! g 'extra))
        (sr-program
         (vector-append (sr-program-modules a) (sr-program-modules b))
         (vector-append (sr-program-functions a) (sr-program-functions b))
         (vector-append (sr-program-raw-globals a) (sr-program-raw-globals b))
         (vector-append (sr-program-exports a) (sr-program-exports b))))))
