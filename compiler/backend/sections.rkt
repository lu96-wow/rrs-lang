#lang racket/base

;; backend/sections：section 纯数据与 measure。
;;
;; 具体 collect（MIR code/data/boot）在 mir/sections；这里只保留
;; image-params、b-section、measure 和 layout 需要的通用查询。

(provide (struct-out image-params)
         default-image-params
         (struct-out b-section)
         measure-sections
         code-form
         text-heads
         module->key
         path-list)

(require racket/list
         racket/match
         (file "/home/lu96/work/racket-s-compiler/riscv/riscv-compiler/api.rkt")
         "../layout/api.rkt")

(define (errorf fmt . args) (apply error 'backend-sections fmt args))

(struct image-params (code-base data-base bss-base arena-size heap-size target) #:transparent)

(define (default-image-params)
  (image-params #x80000000 #x80008000 #x8000C000 #x4000 #x4000 target-rv64-all))

;; key = (list module-path kind)；kind ∈ text | rodata | data | bss
(struct b-section (key blocks items labels marks) #:transparent)

(define (module->key path kind) (list path kind))
(define (path-list p) (if (symbol? p) (list p) p))

(define (code-form blocks) `(code (blocks ,@blocks) (falls)))

(define (measure-sections sections params target)
  (define code (code-form (append* (for/list ([s (in-list sections)]
                                              #:when (eq? (cadr (b-section-key s)) 'text))
                                     (b-section-blocks s)))))
  (define data-items (append* (for/list ([s (in-list sections)]
                                         #:when (not (eq? (cadr (b-section-key s)) 'text)))
                                (b-section-items s))))
  (define (place-labels segname labels)
    (and (pair? labels) (cons 'place (cons segname labels))))
  (define spec
    `((origin #x10000000)
      (segments
       (segment (name text) (kind code) (start #x10000000) (end #x14000000) (align 16))
       (segment (name data) (kind data) (start #x20000000) (end #x24000000) (align 16))
       (segment (name bss) (kind hole) (start #x30000000) (size #x4000000) (align 16)))
      ,@(filter values
                (list
                 (place-labels 'text (text-heads sections))
                 (place-labels 'data
                               (append* (for/list ([s (in-list sections)]
                                                   #:when (memq (cadr (b-section-key s)) '(rodata data)))
                                          (b-section-labels s))))
                 (place-labels 'bss
                               (append* (for/list ([s (in-list sections)]
                                                   #:when (eq? (cadr (b-section-key s)) 'bss))
                                          (b-section-labels s))))))))
  (define measured (layout-program target code data-items spec))
  (define anchors (cdr (assq 'anchors (cdr measured))))
  (define seg-sizes
    (for/hash ([seg (in-list (cdr (assq 'segments (cdr measured))))])
      (values (cadr (assq 'name (cdr seg))) (cadr (assq 'size (cdr seg))))))
  (define offset-of
    (for/hash ([a (in-list anchors)])
      (match-define (list 'anchor chain segname off) a)
      (values chain off)))
  (define sizes (make-hash))
  (for ([segname (in-list '(text data bss))])
    (define secs (filter (lambda (s) (segment-of s segname)) sections))
    (define infos
      (sort (for/list ([s (in-list secs)])
              (define o (hash-ref offset-of (car (b-section-labels s)) #f))
              (and o (list o (b-section-key s))))
            < #:key car))
    (let loop ([is (filter values infos)])
      (cond
        [(null? is) (void)]
        [(null? (cdr is))
         (hash-set! sizes (cadar is) (- (hash-ref seg-sizes segname) (caar is)))]
        [else
         (hash-set! sizes (cadar is) (- (caadr is) (caar is)))
         (loop (cdr is))])))
  sizes)

(define (text-heads sections)
  (for/list ([s (in-list sections)] #:when (eq? (cadr (b-section-key s)) 'text))
    (car (b-section-labels s))))

(define (segment-of s segname)
  (case (cadr (b-section-key s))
    [(text) (eq? segname 'text)]
    [(rodata data) (eq? segname 'data)]
    [(bss) (eq? segname 'bss)]
    [else #f]))
