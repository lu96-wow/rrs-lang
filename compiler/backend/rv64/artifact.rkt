#lang racket/base

;; Raw link artifact for the RV64 rt backend.
;;
;; v1 builds one whole-program artifact from emitted asm items plus the raw
;; interface summary.  The artifact records section items, deterministic
;; symbols, lightweight relocation references and module init metadata so a
;; generic linker can merge artifacts later without re-understanding rt
;; language types/macros.

(provide
 (struct-out raw-symbol)
 (struct-out raw-relocation)
 (struct-out raw-init-desc)
 (struct-out raw-artifact)
 artifact-format-version
 build-raw-artifact
 raw-artifact-label-set)

(require racket/list
         racket/vector
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt"
         "asm.rkt"
         "../../lang/rt/interface.rkt")

(define artifact-format-version 'rt-raw-artifact-v1)

;; kind = function | global | module-init | helper | descriptor | label
(struct raw-symbol (label kind section) #:transparent)
;; kind = data-address | code-target
(struct raw-relocation (section kind target) #:transparent)
(struct raw-init-desc (module-path init-label dependencies) #:transparent)

(struct raw-artifact
  (format-version
   target-profile
   entry
   code-items
   defined-code-labels
   rodata-rich-data
   rodata-labels
   data-rich-data
   data-labels
   bss-items
   bss-labels
   symbols
   relocations
   module-inits
   source-map)
  #:transparent)

(define (label-chain->key chain)
  (if (list? chain) chain (list chain)))

(define (chain-string chain)
  (define c (label-chain->key chain))
  (cond
    [(and (pair? c) (null? (cdr c))) (format "~a" (car c))]
    [else (format "~a" c)]))

(define (chain-prefix? chain prefix)
  (define s (chain-string chain))
  (and (>= (string-length s) (string-length prefix))
       (string=? (substring s 0 (string-length prefix)) prefix)))

(define (classify-label section chain)
  (define s (chain-string chain))
  (cond
    [(chain-prefix? chain "rt_call_desc_") 'descriptor]
    [(chain-prefix? chain "rt_fn_") (if (eq? section 'code) 'function 'global)]
    [(chain-prefix? chain "rt_module_init_") 'module-init]
    [(chain-prefix? chain "rt_global_") 'global]
    [(chain-prefix? chain "rt_src_") 'source-anchor]
    [(member s '("rt_boot" "rt_halt" "rt_stack_overflow" "rt_stack_underflow"))
     'helper]
    [else 'label]))

(define (address-expr? x)
  (cond
    [(exact-integer? x) #f]
    [(and (pair? x) (memq (car x) '(+ -)) (>= (length x) 3))
     (ormap address-expr? (cdr x))]
    [(and (list? x) (pair? x) (andmap (lambda (n) (or (symbol? n) (string? n)))
                                      x))
     #t]
    [else #f]))

(define (address-chains x)
  (cond
    [(exact-integer? x) '()]
    [(and (pair? x) (memq (car x) '(+ -)) (>= (length x) 3))
     (append* (for/list ([a (in-list (cdr x))]) (address-chains a)))]
    [(and (list? x) (pair? x)) (list x)]
    [else '()]))

(define (collect-rich-relocs items section)
  (define out '())
  (for ([it (in-list items)])
    (when (and (pair? it) (eq? (car it) 'b64) (= (length it) 2)
               (address-expr? (cadr it)))
      (for ([chain (in-list (address-chains (cadr it)))])
        (set! out (cons (raw-relocation section 'data-address chain) out)))))
  (reverse out))

(define (collect-code-relocs items)
  (define out '())
  (define (add target)
    (when (and (pair? target) (andmap (lambda (n) (or (symbol? n) (string? n)))
                                      target))
      (set! out (cons (raw-relocation 'code 'code-target target) out))))
  (for ([it (in-list items)])
    (when (pair? it)
      (cond
        ;; Logical short branches/jumps and explicit long forms all share the
        ;; external control-form target classification.
        [(control-form? it)
         (define t (normalize-path (control-target it)))
         (when t (add t))]
        [(eq? (car it) 'la-pcrel)
         (when (>= (length it) 3) (add (normalize-target (caddr it))))]
        [(eq? (car it) 'la-pcrel-li-add)
         (when (>= (length it) 5) (add (normalize-target (list-ref it 4))))]
        [else (void)])))
  (reverse out))

(define (normalize-target t)
  (cond
    [(and (list? t) (pair? t)) t]
    [(or (symbol? t) (string? t)) (list t)]
    [else '()]))

(define (build-raw-artifact asm iface)
  (unless (asm-program? asm)
    (raise-argument-error 'build-raw-artifact "asm-program?" asm))
  (unless (rt-interface? iface)
    (raise-argument-error 'build-raw-artifact "rt-interface?" iface))
  (define code-items (asm-program-program-items asm))
  (define code-labels (asm-program-defined-labels asm))
  (define rodata-labels (asm-program-rodata-labels asm))
  (define data-labels (asm-program-data-labels asm))
  (define bss-labels (asm-program-bss-labels asm))
  (define (mk-symbols section labels)
    (for/list ([l (in-list labels)])
      (define chain (label-chain->key l))
      (raw-symbol chain (classify-label section chain) section)))
  (define symbols
    (append
     (mk-symbols 'code code-labels)
     (mk-symbols 'rodata rodata-labels)
     (mk-symbols 'data data-labels)
     (mk-symbols 'bss bss-labels)))
  (define relocations
    (append
     (collect-code-relocs code-items)
     (collect-relocs/expanded (asm-program-rich-data asm) 'rodata)
     (collect-relocs/expanded (asm-program-data-rich-data asm) 'data)))
  (define module-inits
    (for/list ([m (in-vector (rt-interface-modules iface))])
      (raw-init-desc (rt-interface-module-path m)
                     (rt-interface-module-init-label m)
                     (rt-interface-module-dependencies m))))
  (raw-artifact
   artifact-format-version
   (rt-interface-target-profile iface)
   "%rt-start"
   code-items
   code-labels
   (asm-program-rich-data asm)
   rodata-labels
   (asm-program-data-rich-data asm)
   data-labels
   (asm-program-bss-items asm)
   bss-labels
   symbols
   relocations
   module-inits
   (asm-program-source-map asm)))

;; rich-data may already use b8/b16/b32/b64 rich forms; collect b64 address
;; expressions without expanding the data itself.
(define (collect-relocs/expanded items section)
  (collect-rich-relocs items section))

(define (raw-artifact-label-set artifact)
  (unless (raw-artifact? artifact)
    (raise-argument-error 'raw-artifact-label-set "raw-artifact?" artifact))
  (define keys (make-hash))
  (for ([s (in-list (raw-artifact-symbols artifact))])
    (hash-set! keys (raw-symbol-label s) #t))
  keys)
