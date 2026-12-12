#lang racket/base

;; Full-program entry for the 0019 front end.
;;
;; The runtime is a fixed list of ordinary source files (runtime-files.rkt).
;; They are prepended to every full-program compilation and go through the same
;; reader / expander / module graph / parse / typecheck / lower / backend
;; pipeline as user modules.  There is no separate built-in runtime library and
;; no per-module auto-linking policy here.
;;
;; bind-rt-entry is a compile-time marker, not runtime code: it may be generated
;; by a macro.  The marker only provides the program-wide `rt-entry` alias; the
;; boot asm module itself is always part of the runtime file list.  Duplicate
;; entries are rejected by analyze-program.

(provide (struct-out program-compilation)
         compile-program
         compile-program-files
         compile-program-mir
         compile-program-files-mir
         read-program-files)

(require racket/list
         racket/port
         "../frontend/api.rkt"
         "../lang/rt/api.rkt"
         "../backend/api.rkt"
         "runtime-files.rkt"
         "analyze-program.rkt"
         "compile-image.rkt")

(struct program-compilation (result modules) #:transparent)

(define (read-syntax-file path)
  (define text (call-with-input-file path port->string))
  (read-syntax-string text))

(define (read-program-files paths)
  (append* (for/list ([p (in-list paths)]) (read-syntax-file p))))

(define (program-has-bind-rt-entry? pe)
  (for/or ([e (in-list (link-protocol-entries
                        (program-expansion-protocol pe)))])
    (eq? (protocol-entry-kind e) 'bind-rt-entry)))

(define (compile-program-common forms0 params backend)
  (define runtime-forms
    (append* (for/list ([p (in-list runtime-source-files)])
               (read-syntax-file p))))
  (define forms (append runtime-forms forms0))
  (define pe (expand-rt-program forms))
  (unless (program-has-bind-rt-entry? pe)
    (error 'modules "full image requires exactly one bind-rt-entry"))
  (define pa (analyze-program pe))
  (define r (compile-image pa params))
  (program-compilation r forms))

(define (compile-program forms0 [params (default-image-params)])
  (compile-program-common forms0 params 'mir))

(define (compile-program-files paths [params (default-image-params)])
  (compile-program (read-program-files (if (path? paths) (list paths) paths)) params))

(define (compile-program-mir forms0 [params (default-image-params)])
  (compile-program-common forms0 params 'mir))

(define (compile-program-files-mir paths [params (default-image-params)])
  (compile-program-mir (read-program-files (if (path? paths) (list paths) paths)) params))
