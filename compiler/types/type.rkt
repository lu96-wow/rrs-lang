#lang racket/base

;; 核心类型（07 §2、12 §3.2）
;;
;; `type` struct 是前端身份：nominal label chain + kind + size/align/gc + info。
;; 内置整数族、struct/array/lambda-ptr 构造、datum 往返与类型环境都在这里。
;; 检查投影在 check-core.rkt；unify/join 在 typecheck/engine.rkt。

(provide
 (struct-out type)
 align-up
 int-type-names
 int-type?
 type-bnum?
 (struct-out bnum-attr)
 type-bnum-attr
 bnum-width
 bnum-signed?
 signed-type?
 type-equal?
 type->string
 type-value?
 type-raw?
 type-void?
 type-never?
 type-bool?
 type-addr?
 type-ptr?
 type-typed-ptr?
 type-pointer?
 type-lambda-ptr?
 type-scalar?
 type-struct?
 type-array?
 struct-fields
 struct-field
 array-elem
 array-len
 make-struct-type
 make-array-type
 lambda-ptr-type
 lambda-ptr-target
 ptr-to-type
 typed-ptr-target
 mk-int-type
 ptr-type bool-type val-type void-type never-type
 int-type-by-name
 addr-type
 (struct-out type-env)
 make-type-env
 type-env-add!
 type-env-lookup
 type-env-has?
 builtin-type
 s64-type
 macro-type
 type->datum
 datum->type)

(require racket/list
         racket/match
         racket/string
         "../common/api.rkt"
         "ivar.rkt"
         "label-chain.rkt")

(define (align-up n a) (* a (quotient (+ n (sub1 a)) a)))

;; ---------------------------------------------------------------------------
;; type struct + datum round-trip

(struct type (labels kind size align gc info) #:transparent
  #:property prop:custom-write
  (lambda (t port mode)
    (if (type? t)
        (fprintf port "#<type:~s:~s>" (label-chain-labels (type-labels t)) (type-kind t))
        (display t port))))

(define (builtin-type name kind size align gc info)
  (type (make-label-chain (list 'builtin name)) kind size align gc info))

;; Macro types are label-less (12 §3.2) and carry only the phase in `info`.
(define macro-type
  (type (make-label-chain '()) 'macro #f #f #f '(macro 1)))

(define (type-info->datum info)
  (match info
    ;; field : (name type offset) in memory; the pure datum is
    ;; (name offset type-datum), matching 12 §3.2.
    [(list 'struct fields)
     (list 'struct
           (for/list ([f (in-list fields)])
             (match f
               [(list name t offset)
                (list (hname-display name) offset (type->datum t))]
               [_ (raise-argument-error 'type->datum "struct field datum" f)])))]
    [(list 'array elem n)
     (list 'array (type->datum elem) n)]
    [(list 'lambda-ptr target)
     (list 'lambda-ptr (label-chain->datum target))]
    [(list 'ptr target)
     (list 'ptr (type->datum target))]
    [_ info]))

(define (type-info<-datum info)
  (match info
    [(list 'struct fields)
     (list 'struct
           (for/list ([f (in-list fields)])
             (match f
               [(list name offset t)
                (list (make-hname 'field (list 'field name '()) name)
                      (datum->type t) offset)]
               [_ (raise-argument-error 'datum->type "struct field datum" f)])))]
    [(list 'array elem n)
     (list 'array (datum->type elem) n)]
    [(list 'lambda-ptr target)
     (list 'lambda-ptr (datum->label-chain target))]
    [(list 'ptr target)
     (list 'ptr (datum->type target))]
    [_ info]))

(define (type->datum t)
  (unless (type? t)
    (raise-argument-error 'type->datum "type?" t))
  (list 'type
        (label-chain->datum (type-labels t))
        (type-kind t)
        (type-size t)
        (type-align t)
        (type-gc t)
        (type-info->datum (type-info t))))

(define (datum->type d)
  (match d
    [(list 'type labels kind size align gc info)
     (type (datum->label-chain labels) kind size align gc
           (type-info<-datum info))]
    [_ (raise-argument-error 'datum->type "type datum" d)]))

;; ---------------------------------------------------------------------------
;; integer attribute family

;; bnum 是整数属性族：width + signed? 是唯一身份。
;; 表面类型 b8/s8/... 只是它的规范实例；`bnum` 不是可写的表面类型。
(struct bnum-attr (width signed?) #:transparent)

(define (mk-int-type name width signed?)
  (define bytes (quotient width 8))
  (builtin-type name 'scalar bytes bytes 'raw (list 'bnum width signed?)))

(define b8-type  (mk-int-type 'b8 8 #f))
(define b16-type (mk-int-type 'b16 16 #f))
(define b32-type (mk-int-type 'b32 32 #f))
(define b64-type (mk-int-type 'b64 64 #f))
(define s8-type  (mk-int-type 's8 8 #t))
(define s16-type (mk-int-type 's16 16 #t))
(define s32-type (mk-int-type 's32 32 #t))
(define s64-type (mk-int-type 's64 64 #t))

;; `addr` is an independent front-end type.  It carries address identity
;; (labels/info) that b64 does not, but the type checker projects it to the
;; same bnum(64,#f) core as b64.  `ptr` remains as a source-compatibility name
;; for the same front-end type, not as a second address type.
(define addr-type  (builtin-type 'addr 'scalar 8 8 'raw '(addr)))
(define ptr-type   addr-type)
(define bool-type  (builtin-type 'bool 'scalar 1 1 'raw '(scalar bool)))
(define val-type   (builtin-type 'val 'value 8 8 'value '(value)))
(define void-type  (builtin-type 'void 'void #f #f 'raw '(void)))
(define never-type (builtin-type 'never 'never #f #f 'raw '(never)))

(define int-type-names '(b8 b16 b32 b64 s8 s16 s32 s64))

(define (int-type-by-name n)
  (case n
    [(b8) b8-type] [(b16) b16-type] [(b32) b32-type] [(b64) b64-type]
    [(s8) s8-type] [(s16) s16-type] [(s32) s32-type] [(s64) s64-type]
    [else #f]))

(define (int-type? t)
  (and (type? t)
       (eq? (type-kind t) 'scalar)
       (match (type-info t)
         [(list 'bnum width signed?)
          (and (memq width '(8 16 32 64)) (boolean? signed?) #t)]
         [_ #f])))

(define type-bnum? int-type?)

(define (type-bnum-attr t)
  (and (int-type? t)
       (match (type-info t)
         [(list 'bnum width signed?) (bnum-attr width signed?)]
         [_ #f])))

(define (bnum-width t)
  (define a (type-bnum-attr t))
  (and a (bnum-attr-width a)))

(define (bnum-signed? t)
  (define a (type-bnum-attr t))
  (and a (bnum-attr-signed? a)))

(define (signed-type? t) (and (int-type? t) (bnum-signed? t)))

(define (type-bool? t) (and (type? t) (eq? (type-kind t) 'scalar) (equal? (type-info t) '(scalar bool))))
(define (type-addr? t) (and (type? t) (eq? (type-kind t) 'scalar) (equal? (type-info t) '(addr))))
;; `type-ptr?` is the storage-level pointer predicate: raw `addr` and typed
;; `(ptr S)` are both 8-byte raw pointers.  Use `type-addr?` when the raw
;; address type specifically is required.
(define (type-typed-ptr? t) (and (type? t) (eq? (type-kind t) 'ptr)))
(define (type-pointer? t) (or (type-addr? t) (type-typed-ptr? t)))
(define (type-ptr? t) (type-pointer? t))
(define (type-scalar? t) (and (type? t) (eq? (type-kind t) 'scalar)))
(define (type-value? t) (and (type? t) (eq? (type-kind t) 'value)))
(define (type-void? t)  (and (type? t) (eq? (type-kind t) 'void)))
(define (type-never? t) (and (type? t) (eq? (type-kind t) 'never)))
(define (type-lambda-ptr? t) (and (type? t) (eq? (type-kind t) 'lambda-ptr)))
(define (type-struct? t) (and (type? t) (eq? (type-kind t) 'struct)))
(define (type-array? t)  (and (type? t) (eq? (type-kind t) 'array)))

;; R3：`val` → value 槽；其余（标量/ptr/lambda-ptr/struct/array）→ raw 槽
(define (type-raw? t)
  (and (type? t) (memq (type-kind t) '(scalar ptr struct array lambda-ptr))))

;; target : label-chain，指向目标函数（code label / module-level function）。
;; 签名不在 lambda-ptr 类型里展开；按 target 查签名环境。
(define (lambda-ptr-type target)
  (define target* (if (label-chain? target) target (make-label-chain target)))
  (type (make-label-chain '()) 'lambda-ptr 8 8 'raw
        (list 'lambda-ptr target*)))

(define (lambda-ptr-target t) (cadr (type-info t)))

;; Typed pointer: 8-byte raw value carrying the pointee type in its info.
(define (ptr-to-type target)
  (unless (type? target)
    (raise-argument-error 'ptr-to-type "type?" target))
  (type (make-label-chain '()) 'ptr 8 8 'raw (list 'ptr target)))

(define (typed-ptr-target t)
  (and (type-typed-ptr? t) (cadr (type-info t))))

(define (type-equal? a b)
  (cond
    [(eq? a b) #t]
    [(or (not (type? a)) (not (type? b))) #f]
    [(and (type-lambda-ptr? a) (type-lambda-ptr? b))
     (equal? (label-chain-labels (lambda-ptr-target a))
             (label-chain-labels (lambda-ptr-target b)))]
    [(and (type-typed-ptr? a) (type-typed-ptr? b))
     (type-equal? (typed-ptr-target a) (typed-ptr-target b))]
    [(or (type-lambda-ptr? a) (type-lambda-ptr? b)) #f]
    [(or (type-typed-ptr? a) (type-typed-ptr? b)) #f]
    [else
     (and (eq? (type-kind a) (type-kind b))
          (equal? (label-chain-labels (type-labels a)) (label-chain-labels (type-labels b)))
          (equal? (type-info a) (type-info b)))]))

(define (type->string t)
  (cond
    [(ivar? t) (let ([r (ivar-resolved t)]) (if (ivar? r) "?" (type->string r)))]
    [(not (type? t)) (format "~a" t)]
    [(int-type? t) (format "~a~a" (if (bnum-signed? t) "s" "b") (bnum-width t))]
    [(type-addr? t) "addr"]
    [(type-bool? t) "bool"]
    [(type-value? t) "val"]
    [(type-void? t) "void"]
    [(type-never? t) "never"]
    [(type-lambda-ptr? t)
     (format "(lambda-ptr ~a)"
             (string-join (map symbol->string
                               (label-chain-labels (lambda-ptr-target t)))
                          " "))]
    [(type-typed-ptr? t)
     (format "(ptr ~a)" (type->string (typed-ptr-target t)))]
    [(type-struct? t)
     (define ls (label-chain-labels (type-labels t)))
     (format "(struct ~a)"
             (string-join (map symbol->string (if (and (pair? ls) (eq? (car ls) 'path)) (cdr ls) ls))
                          " "))]
    [(type-array? t)
     (format "(array ~a ~a)" (type->string (array-elem t)) (array-len t))]
    [else (format "#<type:~a>" (type-kind t))]))

;; fields : (list (name type off))
;; module-path : #f 表示直接用 (path name)；否则用真实的模块路径前缀，
;; 例如模块 (base) 里的 Point 得到 (base Point)，避免不同模块同名 struct 合并。
(define (normalize-field-name n)
  (if (hname? n)
      n
      (make-hname 'field (list 'field n '()) n)))

(define (make-struct-type name fields [module-path #f])
  (define fields*
    (for/list ([f (in-list fields)])
      (match f
        [(list n t off) (list (normalize-field-name n) t off)]
        [_ (raise-argument-error 'make-struct-type "struct field" f)])))
  (define align (apply max 1 (map (lambda (f) (type-align (cadr f))) fields*)))
  (define end (foldl (lambda (f acc) (max acc (+ (caddr f) (type-size (cadr f))))) 0 fields*))
  (define labels
    (if module-path
        (append (if (symbol? module-path) (list module-path) module-path)
                (list name))
        (list 'path name)))
  (type (make-label-chain labels) 'struct
        (align-up end align) align 'raw (list 'struct fields*)))

(define (struct-fields t) (and (type-struct? t) (cadr (type-info t))))
;; `name` is normally the field hname carried by field-ref-expr/offsetof.
;; Symbol fallback keeps datum round-trips and hand-built types usable.
(define (struct-field t name)
  (and (type-struct? t)
       (findf (lambda (f)
                (define h (car f))
                (or (hname=? h name)
                    (and (symbol? name) (eq? (hname-display h) name))))
              (struct-fields t))))

(define (make-array-type elem n)
  (define stride (align-up (type-size elem) (max 1 (type-align elem))))
  (type (make-label-chain '()) 'array (* stride n) (max 1 (type-align elem)) 'raw
        (list 'array elem n)))
(define (array-elem t) (cadr (type-info t)))
(define (array-len t) (caddr (type-info t)))

;; 类型环境（模块级类型：内置 + struct/array）
(struct type-env (table) #:transparent)

(define (make-type-env)
  (define h (make-hash))
  (for ([t (list b8-type b16-type b32-type b64-type s8-type s16-type s32-type s64-type
                  addr-type bool-type val-type void-type never-type)]
        [n '(b8 b16 b32 b64 s8 s16 s32 s64 addr bool val void never)])
    (hash-set! h n t))
  ;; Source compatibility: `ptr` resolves to the same independent `addr` type.
  (hash-set! h 'ptr addr-type)
  (type-env h))

(define (type-env-add! env name t) (hash-set! (type-env-table env) name t))
(define (type-env-lookup env name) (hash-ref (type-env-table env) name #f))
(define (type-env-has? env name) (hash-has-key? (type-env-table env) name))
