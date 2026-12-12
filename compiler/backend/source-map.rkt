#lang racket/base

;; backend/source-map：地址 <-> BIR 指令 <-> native 行 <-> source。

(provide (struct-out code-position)
         code-offset-map
         code-positions
         positions-by-source
         asm-listing)

(require racket/list
         racket/match
         "../core/api.rkt"
         "../mir/mir.rkt"
         "native.rkt"
         "sections.rkt"
         "image.rkt")

(define (errorf fmt . args) (apply error 'backend-source-map fmt args))

;; ---------------------------------------------------------------------------
;; 位置 -> 地址映射

(struct code-position (code instr pos address section-offset image-offset src)
  #:transparent)

(define (build-segments build)
  (filter (lambda (x) (and (pair? x) (eq? (car x) 'segment))) (cdr build)))

(define (build-image-base build)
  (define segs
    (filter (lambda (s) (bytes? (cadr (assq 'bytes (cdr s)))))
            (build-segments build)))
  (unless (pair? segs) (errorf "image has no bytes to emit"))
  (apply min (map (lambda (s) (cadr (assq 'start (cdr s)))) segs)))

;; 每个文本 section 的 mark 是
;; (code-label bir-instr ordinal code-relative-offset src native-lines)。
;; 这里把 code-relative offset 变成绝对地址 / section offset / flat image offset。
(define (code-offset-map build sections)
  (define base (build-image-base build))
  (define out (make-hash))
  (for ([s (in-list sections)]
        #:when (eq? (cadr (b-section-key s)) 'text))
    (define section-addr
      (link-symbol-address build (car (b-section-labels s))))
    (for ([m (in-list (b-section-marks s))])
      (match-define (list code instr ordinal rel src _lines) m)
      (define code-addr (link-symbol-address build code))
      (define addr (+ code-addr rel))
      (define pos
        (code-position code instr ordinal addr
                       (- addr section-addr)
                       (- addr base)
                       src))
      ;; key 统一为 BIR 指令：MIR 指令用 origin；prologue/spill 等 #f 跳过。
      ;; 同一个 BIR 指令展开成多条 MIR 时保留第一条地址。
      (define key-instr
        (if (mir-instr? instr)
            (mir-instr-origin instr)
            instr))
      (when key-instr
        (unless (hash-has-key? out (list code key-instr))
          (hash-set! out (list code key-instr) pos)))))
  out)

;; 全部位置，按 section 顺序 + 指令顺序（确定性；SRC8）。
(define (code-positions build sections)
  (append*
   (for/list ([s (in-list sections)]
              #:when (eq? (cadr (b-section-key s)) 'text))
     (define section-addr
       (link-symbol-address build (car (b-section-labels s))))
     (for/list ([m (in-list (b-section-marks s))])
       (match-define (list code instr ordinal rel src _lines) m)
       (define code-addr (link-symbol-address build code))
       (define addr (+ code-addr rel))
       (code-position code instr ordinal addr
                      (- addr section-addr)
                      (- addr (build-image-base build))
                      src)))))

;; source -> (listof code-position)，按地址顺序。
;; 这是 1:N 的反向视图；由有序 positions 分组派生，不依赖 hash 遍历。
(define (positions-by-source positions)
  (define out (make-hash))
  (for ([p (in-list positions)])
    (hash-update! out (code-position-src p)
                  (lambda (xs) (cons p xs)) '()))
  (for/hash ([(src ps) (in-hash out)])
    (values src (reverse ps))))

;; 最终 native 指令级 listing（每条 native 指令对应一个 source）。
;; 元素：(code instr ordinal address section-offset image-offset native-datum native-rel src)
(define (asm-listing build sections)
  (append*
   (for/list ([s (in-list sections)]
              #:when (eq? (cadr (b-section-key s)) 'text))
     (define section-addr
       (link-symbol-address build (car (b-section-labels s))))
     (append*
      (for/list ([m (in-list (b-section-marks s))])
        (match-define (list code instr ordinal rel src lines) m)
        (define code-addr (link-symbol-address build code))
        (for/list ([line (in-list lines)])
          (define nrel (native-line-rel line))
          (define datum (native-line-datum line))
          (define lsrc (native-line-src line))
          (define addr (+ code-addr rel nrel))
          (list code instr ordinal addr
                (- addr section-addr)
                (- addr (build-image-base build))
                datum nrel lsrc)))))))

