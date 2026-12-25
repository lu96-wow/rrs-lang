#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/set
         racket/port
         racket/string
         racket/vector
         "../../common/api.rkt"
         "../../driver.rkt"
         "../../backend/rv64/artifact.rkt"
         "../../backend/rv64/link.rkt"
         "../../backend/rv64/metadata.rkt"
         "../../lang/rt/interface.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(define src
  "(module (base) rt
     (struct Pair ((s64 a) (s64 b)))
     (define (s64 c) 5)
     (define (mk (s64 x)) Pair (make Pair (a x) (b (+ x 1))))
     (define (sum (Pair p)) s64 (+ (field-ref p a) (field-ref p b)))
     (provide Pair c mk sum))
   (module (app) rt
     (require (base))
     (define (recv (bool b)) s64 (if b 10 20))
     (lambda-ptr recvptr recv)
     (define (main) s64 (return (+ c (sum (mk 20)))))
     (entry main))")

(define-values (image iface artifact)
  (compile-rt-source/all src '<link-test>))
(check-true (bytes? image))
(check-true (> (bytes-length image) 0))
(check-true (rt-interface? iface))
(check-true (raw-artifact? artifact))
(check-equal? (rt-interface->datum iface)
              (rt-interface->datum (compile-rt-source/interface src '<link-test>)))
(check-equal? image (compile-rt-source src '<link-test>))

(check-equal? (raw-artifact-format-version artifact) 'rt-raw-artifact-v1)
(check-equal? (raw-artifact-target-profile artifact)
              (rt-interface-target-profile iface))
(define symbols (raw-artifact-symbols artifact))
(define (has-symbol-prefix? prefix)
  (for/or ([s (in-list symbols)])
    (define lbl (raw-symbol-label s))
    (define str (format "~a" (if (list? lbl) (if (pair? lbl) (car lbl) '()) lbl)))
    (and (>= (string-length str) (string-length prefix))
         (string=? (substring str 0 (string-length prefix)) prefix))))
(check-true (has-symbol-prefix? "rt_fn_"))
(check-true (has-symbol-prefix? "rt_global_"))
(check-true (has-symbol-prefix? "rt_call_desc_"))
(check-true (for/or ([s (in-list symbols)])
              (eq? (raw-symbol-kind s) 'function)))
(check-true (for/or ([s (in-list symbols)])
              (eq? (raw-symbol-kind s) 'descriptor)))
(define (has-symbol-name? name)
  (for/or ([s (in-list symbols)])
    (equal? (raw-symbol-label s) (list name))))
(for ([n (in-list '(rt_boot rt_halt rt_stack_overflow rt_stack_underflow))])
  (check-true (has-symbol-name? n)))

(define inits (raw-artifact-module-inits artifact))
(check-equal? (vector-length (rt-interface-modules iface))
              (length inits))
(check-true (for/or ([d (in-list inits)])
              (and (string? (raw-init-desc-init-label d))
                   (string-contains? (raw-init-desc-init-label d)
                                     "rt_module_init_"))))

(define relocs (raw-artifact-relocations artifact))
(check-true (pair? relocs))
(check-true (for/or ([r (in-list relocs)])
              (eq? (raw-relocation-kind r) 'data-address)))
(check-true (for/or ([r (in-list relocs)])
              (eq? (raw-relocation-kind r) 'code-target)))
;; Logical short branches/jumps and explicit long forms all contribute
;; code-target relocations.
(define branch-targets
  (for/list ([it (in-list (raw-artifact-code-items artifact))]
             #:when (and (pair? it) (control-form? it)))
    (normalize-path (control-target it))))
(define code-target-labels
  (for/set ([r (in-list relocs)]
            #:when (eq? (raw-relocation-kind r) 'code-target))
    (raw-relocation-target r)))
(check-true (pair? branch-targets))
(for ([t (in-list branch-targets)])
  (check-true (set-member? code-target-labels t)))
;; Emitters now produce short logical forms; relaxation happens at image time.
(check-true
 (for/or ([it (in-list (raw-artifact-code-items artifact))])
   (and (pair? it) (memq (car it) '(beq bne blt bge bltu bgeu)) #t)))
(check-true
 (for/or ([it (in-list (raw-artifact-code-items artifact))])
   (and (pair? it) (eq? (car it) 'jal) #t)))

;; artifact is deterministic and links to the same image
(define-values (_i2 _if2 artifact2)
  (compile-rt-source/all src '<link-test>))
(check-equal? artifact artifact2)
(check-equal? (link-raw-artifacts->image (list artifact)) image)
(check-equal? (link-raw-artifact->asm artifact)
              (link-raw-artifacts->asm (list artifact)))

;; resolved source map: every emitted code anchor resolves to an absolute
;; address in the flat image plus the source location/origin that caused it.
(define-values (image3 iface3 artifact3 source-map)
  (compile-rt-source/all+source-map src '<link-test>))
(check-equal? image3 image)
(check-true (vector? source-map))
(check-true (> (vector-length source-map) 0))
(for ([e (in-vector source-map)])
  (define addr (resolved-source-map-entry-address e))
  (check-true (exact-integer? addr))
  (check-true (>= addr #x80000000))
  (check-true (< addr (+ #x80000000 (bytes-length image))))
  (check-true (location? (resolved-source-map-entry-loc e))))
(define boot-entry
  (for/first ([e (in-vector source-map)]
              #:when (eq? (resolved-source-map-entry-function e) 'platform))
    e))
(check-true (and boot-entry #t))
(define boot-loc (resolved-source-map-entry-loc boot-entry))
(check-true (origin? boot-loc))
(check-equal? (origin-phase boot-loc) 'rt-platform)
(define main-entry
  (for/first ([e (in-vector source-map)]
              #:when (and (equal? (resolved-source-map-entry-function e)
                                  "rt_fn_rel_app__runtime__main")
                          (eq? (resolved-source-map-entry-block e) 'entry)
                          (= (resolved-source-map-entry-item e) 0)))
    e))
(check-true (and main-entry #t))
(check-true (srcloc? (resolved-source-map-entry-loc main-entry)))
(check-equal? (srcloc-source (resolved-source-map-entry-loc main-entry))
              '<link-test>)
;; artifact carries the unresolved anchor code map as well.
(check-true (> (vector-length (raw-artifact-source-map artifact)) 0))
(check-true
 (for/or ([s (in-list (raw-artifact-symbols artifact))])
   (eq? (raw-symbol-kind s) 'source-anchor)))

;; duplicate symbols across artifacts are rejected
(check-exn exn:fail?
           (lambda () (link-raw-artifacts (list artifact artifact))))

;; file driver: read-module-file + default syntax injection + compile
(define tmp (make-temporary-file "lang-rt-driver-~a.rt"))
(call-with-output-file tmp #:exists 'truncate/replace
  (lambda (o)
    (write-string
     "(module (app) rt (define (main) s64 42) (entry main))\n"
     o)))
(define-values (fimg fiface fart) (compile-rt-file/all tmp))
(check-true (bytes? fimg))
(check-equal? fimg (compile-rt-source "(module (app) rt (define (main) s64 42) (entry main))" '<file>))
(check-equal? (rt-interface-entry fiface)
              (rt-interface-entry iface))
(check-true (raw-artifact? fart))
(delete-file tmp)

(printf "tests/link/rt-link: ok\n")
