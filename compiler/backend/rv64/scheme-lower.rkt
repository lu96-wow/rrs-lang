#lang racket/base

;; scheme resolved core AST -> explicit rv64 MIR.
;;
;; All scheme value slots have class 'value'.  Each lifted scheme function has
;; parameter slots 0 .. n-1, a hidden closure-self slot at index n, and free
;; variable slots starting at n+1.  The prologue copies free variables from the
;; closure object into the function's frame.

(provide lower-sc-program)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../lang/scheme/ast.rkt"
         "mir.rkt")

(define start-name '%rt-start)

(define (lower-sc-program prog)
  (define sc-fns (sc-program-functions prog))
  (define user-fns
    (for/list ([f (in-vector sc-fns)]) (lower-sc-function f)))
  (define modules (sc-program-modules prog))
  (define init-fns
    (for/list ([m (in-vector modules)]) (lower-module-init m)))
  (define init-names
    (for/list ([m (in-vector modules)]) (sc-module-init-name m)))
  (define start-fn (lower-start (sc-program-entry prog) init-names))
  (mir-program start-name
               (list->vector (append user-fns init-fns (list start-fn)))))

(define (lower-sc-function f)
  (define param-ids (sc-function-param-ids f))
  (define free-ids (sc-function-free-ids f))
  (define nuser (vector-length param-ids))
  (define nfree (vector-length free-ids))
  (define hidden-self-slot nuser)
  (define nparam-slots (add1 nuser))
  (define classes (make-hasheq))
  (for ([i (in-range (+ nparam-slots nfree))])
    (hash-set! classes i 'value))
  (define next-slot (+ nparam-slots nfree))
  (define binding->slot (make-hash))
  (for ([bid (in-vector param-ids)] [i (in-naturals)])
    (hash-set! binding->slot bid i))
  (for ([bid (in-vector free-ids)] [i (in-naturals)])
    (hash-set! binding->slot bid (+ nparam-slots i)))
  (define insts-rev '())
  (define label-counter 0)
  (define (emit! inst) (set! insts-rev (cons inst insts-rev)))
  (define (fresh-slot)
    (define id next-slot)
    (set! next-slot (add1 id))
    (hash-set! classes id 'value)
    id)
  (define (fresh-label tag)
    (define l (string->symbol (format "sc_~a_~a_~a"
                                     (sc-function-name f) tag label-counter)))
    (set! label-counter (add1 label-counter))
    l)
  (define (lookup binding-id)
    (hash-ref binding->slot binding-id
              (lambda ()
                (error 'scheme-lower "unbound binding id ~a in ~a"
                       binding-id (sc-function-name f)))))
  ;; prologue: load free variables from closure object stored in hidden slot
  (for ([i (in-range nfree)])
    (define free-slot (+ nparam-slots i))
    (emit! (mir-object-load free-slot hidden-self-slot
                            (+ abi-closure-free-offset
                               (* riscv64-word-bytes i)))))

  (define (lower-args args env)
    (for/vector ([a (in-vector args)])
      (define s (fresh-slot))
      (lower-expr a s env)
      s))

  (define (lower-expr e dst env)
    (cond
      [(sc-const? e)
       (emit! (mir-const dst (sc-const-value e)))]
      [(sc-var? e)
       (define src (lookup (sc-var-binding-id e)))
       (unless (= src dst) (emit! (mir-copy dst src)))]
      [(sc-global-ref? e)
       (emit! (mir-global-load dst (sc-global-ref-id e)))]
      [(sc-global-set!? e)
       (define tmp (fresh-slot))
       (lower-expr (sc-global-set!-value e) tmp env)
       (emit! (mir-global-store (sc-global-set!-id e) tmp))
       (emit! (mir-const dst abi-immediate-unspecified))]
      [(sc-set!? e)
       (define target (lookup (sc-set!-binding-id e)))
       (define tmp (fresh-slot))
       (lower-expr (sc-set!-value e) tmp env)
       (emit! (mir-copy target tmp))
       (emit! (mir-const dst abi-immediate-unspecified))]
      [(sc-if? e)
       (define test-slot (fresh-slot))
       (lower-expr (sc-if-test e) test-slot env)
       (define false-slot (fresh-slot))
       (emit! (mir-const false-slot abi-immediate-false))
       (define else-l (fresh-label 'else))
       (define end-l (fresh-label 'endif))
       (emit! (mir-branch 'beq test-slot false-slot else-l))
       (lower-expr (sc-if-then e) dst env)
       (emit! (mir-jump end-l))
       (emit! (mir-label else-l))
       (lower-expr (sc-if-alt e) dst env)
       (emit! (mir-label end-l))]
      [(sc-begin? e)
       (define exprs (sc-begin-exprs e))
       (define n (vector-length exprs))
       (cond
         [(zero? n) (emit! (mir-const dst abi-immediate-unspecified))]
         [(= n 1) (lower-expr (vector-ref exprs 0) dst env)]
         [else
          (for ([i (in-range (sub1 n))])
            (define tmp (fresh-slot))
            (lower-expr (vector-ref exprs i) tmp env))
          (lower-expr (vector-ref exprs (sub1 n)) dst env)])]
      [(sc-closure? e)
       (define free-slots
         (for/vector ([bid (in-vector (sc-closure-free-ids e))])
           (lookup bid)))
       (emit! (mir-closure-alloc dst (sc-closure-fn-id e) free-slots))]
      [(sc-prim? e)
       (define arg-slots (lower-args (sc-prim-args e) env))
       (emit! (mir-sc-prim (sc-prim-op e) dst arg-slots))]
      [(sc-app? e)
       (define callee-slot (fresh-slot))
       (lower-expr (sc-app-callee e) callee-slot env)
       (define arg-slots (lower-args (sc-app-args e) env))
       (emit! (mir-call-indirect dst callee-slot arg-slots))]
      [else
       (error 'scheme-lower "unsupported scheme AST expression ~s" e)]))

  (define empty-env (make-hash))
  (define result-slot (fresh-slot))
  (lower-expr (sc-function-body f) result-slot empty-env)
  (emit! (mir-return result-slot))
  (define vslot-classes
    (for/vector ([i (in-range next-slot)]) (hash-ref classes i 'value)))
  (mir-function (sc-function-name f) nparam-slots 'value
                vslot-classes (list->vector (reverse insts-rev))))

(define (lower-module-init module)
  (define classes (make-hasheq))
  (define next-slot 0)
  (define insts-rev '())
  (define (emit! inst) (set! insts-rev (cons inst insts-rev)))
  (define (fresh-slot)
    (define id next-slot)
    (set! next-slot (add1 id))
    (hash-set! classes id 'value)
    id)
  (define (lower-args args env)
    (for/vector ([a (in-vector args)])
      (define s (fresh-slot))
      (lower-expr a s env)
      s))
  (define (lower-expr e dst env)
    (cond
      [(sc-const? e) (emit! (mir-const dst (sc-const-value e)))]
      [(sc-var? e) (error 'scheme-lower "module init cannot reference local binding")]
      [(sc-global-ref? e) (emit! (mir-global-load dst (sc-global-ref-id e)))]
      [(sc-global-set!? e)
       (define tmp (fresh-slot))
       (lower-expr (sc-global-set!-value e) tmp env)
       (emit! (mir-global-store (sc-global-set!-id e) tmp))
       (emit! (mir-const dst abi-immediate-unspecified))]
      [(sc-set!? e) (error 'scheme-lower "module init cannot set local binding")]
      [(sc-if? e)
       (define test-slot (fresh-slot))
       (lower-expr (sc-if-test e) test-slot env)
       (define false-slot (fresh-slot))
       (emit! (mir-const false-slot abi-immediate-false))
       (define else-l (string->symbol (format "sc_init_else_~a" (length insts-rev))))
       (define end-l (string->symbol (format "sc_init_end_~a" (length insts-rev))))
       (emit! (mir-branch 'beq test-slot false-slot else-l))
       (lower-expr (sc-if-then e) dst env)
       (emit! (mir-jump end-l))
       (emit! (mir-label else-l))
       (lower-expr (sc-if-alt e) dst env)
       (emit! (mir-label end-l))]
      [(sc-begin? e)
       (define exprs (sc-begin-exprs e))
       (define n (vector-length exprs))
       (cond
         [(zero? n) (emit! (mir-const dst abi-immediate-unspecified))]
         [(= n 1) (lower-expr (vector-ref exprs 0) dst env)]
         [else
          (for ([i (in-range (sub1 n))])
            (define tmp (fresh-slot))
            (lower-expr (vector-ref exprs i) tmp env))
          (lower-expr (vector-ref exprs (sub1 n)) dst env)])]
      [(sc-closure? e)
       (unless (zero? (vector-length (sc-closure-free-ids e)))
         (error 'scheme-lower "top-level closure cannot capture lexical variables"))
       (emit! (mir-closure-alloc dst (sc-closure-fn-id e) #()))]
      [(sc-prim? e)
       (define arg-slots (lower-args (sc-prim-args e) env))
       (emit! (mir-sc-prim (sc-prim-op e) dst arg-slots))]
      [(sc-app? e)
       (define callee-slot (fresh-slot))
       (lower-expr (sc-app-callee e) callee-slot env)
       (define arg-slots (lower-args (sc-app-args e) env))
       (emit! (mir-call-indirect dst callee-slot arg-slots))]
      [else (error 'scheme-lower "unsupported scheme AST expr ~s" e)]))
  (define empty-env (make-hash))
  (for ([item (in-vector (sc-module-items module))])
    (define tmp (fresh-slot))
    (cond
      [(sc-define? item)
       (lower-expr (sc-define-expr item) tmp empty-env)
       (emit! (mir-global-store (sc-define-id item) tmp))]
      [else
       (lower-expr item tmp empty-env)]))
  (define ret-slot (fresh-slot))
  (emit! (mir-const ret-slot abi-immediate-unspecified))
  (emit! (mir-return ret-slot))
  (define vslot-classes
    (for/vector ([i (in-range next-slot)]) (hash-ref classes i 'value)))
  (mir-function (sc-module-init-name module) 0 'value
                vslot-classes (list->vector (reverse insts-rev))))

(define (lower-start entry-gid init-names)
  (define init-insts
    (for/list ([init-name (in-list init-names)])
      (mir-call 0 init-name #())))
  (mir-function start-name 0 'value #(value value value)
                (list->vector
                 (append init-insts
                         (list (mir-global-load 1 entry-gid)
                               (mir-call-indirect 2 1 #())
                               (mir-return 2))))))
