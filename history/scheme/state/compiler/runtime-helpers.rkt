#lang racket/base

;; Scheme state runtime helper manifest and lowering call emitter.
;;
;; Control/snapshot helper calls live in scheme/state/compiler and therefore
;; cannot depend on scheme/compiler.  This module owns their printable
;; `boundary-entry` manifest rows (same L2 shape as the general runtime helper
;; table) plus the state-side boundary-call emitter.  The scheme driver
;; validates these rows together with the general helper manifest against the
;; compiled rt world exports.

(provide state-runtime-helper-entries
         state-runtime-helper-find
         emit-state-runtime-helper-call!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "layout.rkt"
         "lowering-state.rkt")

(define (entry-field e key)
  (define p (assq key (cdr e)))
  (and p (cadr p)))

(define (state-helper symbol args ret state-param)
  (list 'boundary-entry
        (list 'symbol symbol)
        (list 'args args)
        (list 'ret ret)
        (list 'state-param state-param)
        (list 'flags '(leaf))))

;; `args` are the Scheme-visible raw arguments in order.  `state-param` is the
;; explicit rt parameter index receiving the per-process ctx handle, or #f.
;; All state runtime helpers are leaf: they never allocate or trigger GC.
(define state-helper-list
  (list
   (state-helper '(scheme.control find-prompt) '(raw raw) 'raw #f)
   (state-helper '(scheme.control find-prompt-by-tag-off)
                 '(raw raw raw) 'raw #f)
   (state-helper '(scheme.control winder-depth) '(raw) 'raw #f)
   (state-helper '(scheme.snapshot snapshot-capture)
                 '(raw raw raw) 'raw 3)
   (state-helper '(scheme.snapshot restore-continuation)
                 '(raw raw raw raw raw) 'raw 5)
   (state-helper '(scheme.snapshot abort-to-prompt)
                 '(raw raw raw raw raw) 'raw 5)))

(define (state-runtime-helper-entries) state-helper-list)

(define (state-helper-label name)
  (cond
    [(list? name) name]
    [(symbol? name)
     (define s (symbol->string name))
     (define slash
       (for/fold ([idx #f]) ([i (in-naturals)] [ch (in-string s)])
         (if (char=? ch #\/) i idx)))
     (if slash
         (list (string->symbol (substring s 0 slash))
               (string->symbol (substring s (add1 slash))))
         (list name))]
    [else name]))

(define (state-runtime-helper-find name)
  (define label (state-helper-label name))
  (findf (lambda (e)
           (equal? (entry-field e 'symbol) label))
         state-helper-list))

;; Emit a leaf boundary call to a state runtime helper.  Raw arguments are
;; passed unchanged; result conversion is raw or void.
(define (emit-state-runtime-helper-call! st entry-symbol arg-ops
                                        [dst-slot #f])
  (define e (state-runtime-helper-find entry-symbol))
  (unless e
    (raise-arguments-error 'scheme-state-lower
                           "unknown state runtime helper"
                           "symbol" entry-symbol))
  (define args (entry-field e 'args))
  (unless (= (length arg-ops) (length args))
    (raise-arguments-error 'scheme-state-lower
                           "state runtime helper arity mismatch"
                           "symbol" entry-symbol
                           "expected" (length args)
                           "got" (length arg-ops)))
  (for ([a (in-list args)])
    (unless (memq a '(raw addr))
      (raise-arguments-error 'scheme-state-lower
                             "state runtime helper args must be raw"
                             "symbol" entry-symbol
                             "args" args)))
  (define ret-ty (entry-field e 'ret))
  (define state-param (entry-field e 'state-param))
  (define state-slot (ensure-alloc-boundary-state-slot! st))
  (define ret-label (fresh-ret! st))
  (define sig (for/list ([_ (in-list arg-ops)]) '(raw 8)))
  (define (call! dst)
    (apply emit! st 'boundary-call #f dst
           (core-c (entry-field e 'symbol))
           sig '(leaf) (core-i state-param)
           (core-s state-slot)
           (append arg-ops (list ret-label))))
  (case ret-ty
    [(void)
     (call! #f)
     (core-i scheme-imm-unspecified)]
    [(raw addr)
     (define result-slot (or dst-slot (new-temp-slot! st 'state-rt-result)))
     (call! (core-s result-slot))
     (core-s result-slot)]
    [else
     (raise-arguments-error 'scheme-state-lower
                            "unsupported state helper return conversion"
                            "symbol" entry-symbol
                            "ret" ret-ty)]))
