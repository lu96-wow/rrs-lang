#lang racket/base
(require "../common/api.rkt" "../core/api.rkt")
(require "../types/api.rkt")

;; Test manifest.
;;
;; Every entry is one file and therefore one independent OS process when run
;; through run.rkt.  Tests are grouped by the compiler layer they exercise so
;; that a focused run can select a category with `-c`.
;;
;; Layer order is also the execution order inside run.rkt.  Cheap front-end
;; tests come first; the end-to-end program test (which reads examples/) comes
;; last.

(provide (struct-out test)
         categories
         tests
         default-timeout-seconds)

(struct test (name category file) #:transparent)

;; Per-test wall-clock limit.  run.rkt kills the process group when it expires.
(define default-timeout-seconds 30)

;; (category . description)
(define categories
  '((syntax    . "language-neutral reader / macro expansion / module graph")
    (rt        . "rt front end: declare / scope / parse / typecheck")
    (ir        . "analysis / BIR lowering / control flow")
    (backend   . "vasm / liveness / graph colouring / byte image")
    (program   . "end-to-end program compilation + runtime auto-linking")))

(define tests
  (list
   ;; -- syntax: common expander and module expansion graph ------------------
   (test 'generic-expand         'syntax  "generic-expand-test.rkt")
   (test 'expand-program         'syntax  "expand-program-test.rkt")
   (test 'hygiene                'syntax  "hygiene-test.rkt")

   ;; -- rt front end --------------------------------------------------------
   (test 'rt-declare             'rt      "rt-declare-test.rkt")
   (test 'rt-scope               'rt      "rt-scope-test.rkt")
   (test 'rt-parse               'rt      "rt-parse-test.rkt")
   (test 'rt-typecheck           'rt      "rt-typecheck-test.rkt")
   (test 'rt-aggregate-syntax    'rt      "rt-aggregate-syntax-test.rkt")

   ;; -- analysis / BIR / lowering ------------------------------------------
   (test 'analyze-program        'ir      "analyze-program-test.rkt")
   (test 'rt-forms               'ir      "rt-forms-test.rkt")
   (test 'rt-cond                'ir      "rt-cond-test.rkt")
   (test 'rt-lower               'ir      "rt-lower-test.rkt")
   (test 'rt-aggregate-lower     'ir      "rt-aggregate-lower-test.rkt")

   ;; -- backend -------------------------------------------------------------
   (test 'rt-vasm               'backend  "rt-vasm-test.rkt")
   (test 'liveness              'backend  "liveness-test.rkt")
   (test 'regalloc              'backend  "regalloc-test.rkt")
   (test 'local-spill           'backend  "local-spill-test.rkt")
   (test 'machine               'backend  "machine-test.rkt")
   (test 'prologue              'backend  "prologue-test.rkt")
   (test 'srcloc                'backend  "srcloc-test.rkt")
   (test 'rt-asm-ext            'backend  "rt-asm-ext-test.rkt")
   (test 'asm-region            'backend  "asm-region-test.rkt")
   (test 'asm-unified           'backend  "asm-unified-test.rkt")
   (test 'image                 'backend  "image-test.rkt")

   ;; -- end-to-end ----------------------------------------------------------
   (test 'runtime-base          'program  "runtime-base-test.rkt")
   (test 'program               'program  "program-test.rkt")))
