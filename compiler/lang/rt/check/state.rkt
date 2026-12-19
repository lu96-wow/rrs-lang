#lang racket/base

;; Checker state: type variables, checker context, and declaration indexes.

(provide (struct-out tc)
         make-tc
         fresh-ivar!
         ivar?
         ivar-id
         deref
         bind-ivar!
         (struct-out cctx)
         build-cctx
         env-lookup-type
         env-add!
         expr-type
         expr-src)

(require racket/list
         "../../../common/api.rkt"
         "../datum.rkt")

(define (expr-type e) (ast-type e))
(define (expr-src e) (ast-src e))

;; ---------------------------------------------------------------------------
;; checker state

(struct tc (ivars env next-id) #:transparent #:mutable)
;; ivars : hash[fixnum -> type | #f]
;; env   : hash[key -> type]

(define (make-tc)
  (tc (make-hash) (make-hash) 0))

(define (fresh-ivar! st)
  (define id (tc-next-id st))
  (set-tc-next-id! st (add1 id))
  (hash-set! (tc-ivars st) id #f)
  (list 'ivar id))

(define (ivar? t) (and (pair? t) (eq? (car t) 'ivar)))
(define (ivar-id t) (cadr t))

(define (deref t st)
  (if (ivar? t)
      (let ([v (hash-ref (tc-ivars st) (ivar-id t) #f)])
        (if v (deref v st) t))
      t))

(define (bind-ivar! id t st)
  (hash-set! (tc-ivars st) id t))

;; ---------------------------------------------------------------------------
;; declarations helpers

(struct cctx (decls funs-by-key funs-by-label globals-by-key consts-by-key
                   structs-by-key types-by-key st ret-type)
  #:transparent)

(define (build-cctx decls st [ret-type #f])
  (define funs-by-key (make-hash))
  (define funs-by-label (make-hash))
  (for ([fd (in-list (rt-declarations-funs decls))])
    (hash-set! funs-by-key (fun-decl-key fd) fd)
    (hash-set! funs-by-label (fun-decl-label fd) fd))
  (define globals-by-key (make-hash))
  (for ([gd (in-list (rt-declarations-globals decls))])
    (hash-set! globals-by-key (global-decl-key gd) gd))
  (define consts-by-key (make-hash))
  (for ([cd (in-list (rt-declarations-consts decls))])
    (hash-set! consts-by-key (const-decl-key cd) cd))
  (define structs-by-key (make-hash))
  (for ([sd (in-list (rt-declarations-structs decls))])
    (hash-set! structs-by-key (struct-decl-key sd) sd))
  (define types-by-key (make-hash))
  (for ([td (in-list (rt-declarations-types decls))])
    (hash-set! types-by-key (type-decl-key td) (type-decl-type td)))
  (cctx decls funs-by-key funs-by-label globals-by-key consts-by-key
        structs-by-key types-by-key st ret-type))

(define (env-lookup-type c key)
  (define st (cctx-st c))
  (or (hash-ref (tc-env st) key #f)
      (let ([gd (hash-ref (cctx-globals-by-key c) key #f)])
        (and gd (global-decl-type gd)))
      (let ([cd (hash-ref (cctx-consts-by-key c) key #f)])
        (and cd (const-decl-type cd)))
      (let ([td (hash-ref (cctx-types-by-key c) key #f)])
        td)))

(define (env-add! c key type)
  (hash-set! (tc-env (cctx-st c)) key type))
