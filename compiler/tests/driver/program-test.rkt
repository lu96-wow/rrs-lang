#lang racket/base

;; 多模块 + layout（14 §6 阶段 4）

(require rackunit
         racket/list
         racket/file
         racket/runtime-path
         "../../driver/api.rkt"
         "../../modules/api.rkt"
         "../../layout/api.rkt"
         "../../common/api.rkt")

(define-runtime-path app "../../../examples/rt/app.rt")
(define-runtime-path lib "../../../examples/rt/lib.rt")
(define-runtime-path map-path "../../../examples/rt/uart-map.rt")

(define pc (compile-program-files (list app lib map-path)))

;; 依赖图：runtime 最先，provider 先于 dependent（MO5）
(check-equal? (module-graph-order (program-compilation-graph pc)) '(rt.mem rt rt.boot lib app))

;; 运行时库总是被链接（阶段 5），且排在用户模块之前
(define all-labels (map bir-code-label (bir-module-codes (program-compilation-bir pc))))
(check-true (and (member '(rt put-char) all-labels) #t))
(check-true (and (member '(rt exit) all-labels) #t))
(check-true (and (member '(rt trap) all-labels) #t))

;; 用户模块的 code 都在同一个 BIR 里，label 带 module path
(check-equal? (filter (lambda (l) (memq (car l) '(lib app))) all-labels)
              '((lib inc) (lib put-byte) (app main) (app boot)))

;; app 的 main 调的是 lib 的函数（key 是 lib 的）
(define main-code
  (findf (lambda (c) (equal? (bir-code-label c) '(app main)))
         (bir-module-codes (program-compilation-bir pc))))
(check-true (ormap i-call? (bir-code-instrs main-code)))

;; layout：region 地址与 uart 符号
(define layout (program-compilation-layout pc))
(check-equal? (region-base (layout-region layout 'text)) #x80000000)
(check-equal? (region-base (layout-region layout 'rodata)) #x80010000)
(check-equal? (region-base (layout-region layout 'data)) #x80011000)
(check-equal? (layout-symbol-address layout 'uart) #x10000000)

;; 新 boot 路径：rt.boot 显式放在 text 基址；不再有 (d boot) text/bss
(define boot-text (layout-section layout '(rt.boot) 'text))
(check-not-false boot-text)
(check-equal? (section-base boot-text) #x80000000)
(for ([m '((rt.mem) (rt) (lib) (app))])
  (define sec (layout-section layout m 'text))
  (check-not-false sec)
  (check-true (> (section-size sec) 0))
  (check-true (>= (section-base sec) (section-end boot-text))))
;; rodata / data 也都有 section；静态 boot state 在 (d boot) data
(check-not-false (layout-section layout '(app) 'rodata))
(check-not-false (layout-section layout '(lib) 'rodata))
(check-not-false (layout-section layout '(d boot) 'data))
;; section 不重叠且顺序递增
(define text-secs (filter (lambda (s) (eq? (section-kind s) 'text))
                          (layout-sections layout)))
(for ([a (in-list text-secs)] [b (in-list (cdr text-secs))])
  (check-true (<= (section-end a) (section-base b))))

;; layout 的 section 地址与实际链接符号一致（section 头 label 被 place 过）
(define (link-addr pc chain)
  (define b (program-compilation-build pc))
  (define link (findf (lambda (x) (and (pair? x) (eq? (car x) 'link))) (cdr b)))
  (define rows (filter (lambda (e) (and (pair? e) (eq? (car e) 'symbol))) (cdr link)))
  (define hit (findf (lambda (e) (equal? (cadr e) chain)) rows))
  (and hit (caddr hit)))
(for ([s (in-list (layout-sections layout))])
  (define head (append (section-module s) (list (section-kind s))))
  (check-equal? (link-addr pc head) (section-base s)
                (format "section ~a base" head)))

;; 镜像：入口是 text 的基址，非空
(check-equal? (program-compilation-entry pc) #x80000000)
(check-true (> (bytes-length (program-compilation-image pc)) 0))

;; asm module：扁平 text section 进入镜像，可跳到 require 进来的 rt label
(define apc
  (compile-program
   '((module a rt
       (provide main)
       (bind-rt-entry main)
       (define-fun main () void (return)))
     (module boot asm
       (require a)
       (provide start)
       (label start)
       (j main))
     (module m layout
       (region text   (base #x80000000) (size #x10000) (align 16) (flags r x))
       (region rodata (after text)      (size #x1000)  (align 16) (flags r))
       (region data   (after rodata)    (size #x20000) (align 16) (flags r w))
       (region bss    (after data)      (size #x10000) (align 16) (flags r w))
       (place boot text text)
       (entry (boot start))))))
(check-true (and (memq 'boot (module-graph-order (program-compilation-graph apc))) #t))
(define alink (findf (lambda (x) (and (pair? x) (eq? (car x) 'link))) (cdr (program-compilation-build apc))))
(check-true (and (member '(boot start) (map cadr (filter (lambda (e) (and (pair? e) (eq? (car e) 'symbol))) (cdr alink)))) #t))
;; asm section 也进入 layout（默认 placement 或显式 place）
(check-not-false (layout-section (program-compilation-layout apc) '(boot) 'text))
(check-true (> (bytes-length (program-compilation-image apc)) 0))

;; layout (entry label-chain)：入口地址来自最终 link 表，不是 text 基址
(define lepc
  (compile-program
   '((module a rt
       (provide main)
       (bind-rt-entry main)
       (define-fun main () void (return)))
     (module boot asm
       (label start)
       (j (a main)))
     (module m layout
       (region text   (base #x80000000) (size #x10000) (align 16) (flags r x))
       (region rodata (after text)      (size #x1000)  (align 16) (flags r))
       (region data   (after rodata)    (size #x20000) (align 16) (flags r w))
       (region bss    (after data)      (size #x20000) (align 16) (flags r w))
       (entry (boot start))))))
(define lelink (findf (lambda (x) (and (pair? x) (eq? (car x) 'link)))
                      (cdr (program-compilation-build lepc))))
(define lestart
  (findf (lambda (e) (and (pair? e) (eq? (car e) 'symbol)
                          (equal? (cadr e) '(boot start))))
         (cdr lelink)))
(check-equal? (program-compilation-entry lepc) (caddr lestart))

;; bind-rt-entry：显式、本模块 define-fun、无参数、全程序唯一
(define epc
  (compile-program
   '((module e rt
       (bind-rt-entry main)
       (define (main) void (return)))
     (module m layout
       (region text   (base #x80000000) (size #x10000) (align 16) (flags r x))
       (region rodata (after text)      (size #x1000)  (align 16) (flags r))
       (region data   (after rodata)    (size #x20000) (align 16) (flags r w))
       (region bss    (after data)      (size #x10000) (align 16) (flags r w))
       (place rt.boot text text)
       (entry (rt.boot start))))))
(check-equal? (rt-entry-name (program-compilation-rt-entry epc)) 'main)
(check-equal? (rt-entry-path (program-compilation-rt-entry epc)) 'e)
(check-equal? (key-name (rt-entry-key (program-compilation-rt-entry epc))) 'main)

(check-exn exn:fail?
           (lambda ()
             (compile-program
              '((module e rt
                  (bind-rt-entry nope)
                  (define (main) void (return)))))))

(check-exn exn:fail?
           (lambda ()
             (compile-program
              '((module e rt
                  (bind-rt-entry main)
                  (define (main (s64 x)) void (return)))))))

(check-exn exn:fail?
           (lambda ()
             (compile-program
              '((module a rt
                  (bind-rt-entry fa)
                  (define (fa) void (return)))
                (module b rt
                  (bind-rt-entry fb)
                  (define (fb) void (return)))))))

;; 缺 layout 时 (layout-addr …) 要报错
(check-exn exn:fail?
           (lambda ()
             (compile-program-files (list app lib))))

;; 循环 require 报错
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module a rt (require b) (define-fun fa () void (return)))
                    '(module b rt (require a) (define-fun fb () void (return)))))))

;; 重复 module path 报错
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module a rt (define-fun fa () void (return)))
                    '(module a rt (define-fun fb () void (return)))))))

;; require 未知模块报错
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module a rt (require nope) (define-fun fa () void (return)))))))

;; ---------------------------------------------------------------------------
;; layout-bind（11 §3.7 / 12 §6）

(define-runtime-path bind-map "../../../examples/rt/uart-bind-map.rt")
(define-runtime-path bind-app "../../../examples/rt/uart-bind.rt")
(define bpc (compile-program-files (list bind-app bind-map)))
(define blayout (program-compilation-layout bpc))

;; bind 记录：module-symbol 是 (uart-bind uart)，目标是 mmio 符号
(check-equal? (length (layout-binds blayout)) 1)
(define b (car (layout-binds blayout)))
(check-equal? (label-chain-labels (module-symbol-labels (layout-binding-module-symbol b)))
              '(uart-bind uart))
(check-equal? (layout-binding-symbol b) 'uart)
(check-equal? (layout-binding-addr b) #x10000000)
(check-equal? (layout-binding-size b) 4)
(check-equal? (layout-binding-align b) 4)

;; bind 也参与纯数据往返（L12）
(check-true (layout=? blayout (datum->layout (layout->datum blayout))))

;; 被钉住的变量不进 data/bss
(check-false (findf (lambda (g) (equal? (bir-global-label g) '(uart-bind uart)))
                    (bir-module-globals (program-compilation-bir bpc))))

;; 写入走的是绝对地址常量（li），不是 global-set
(define bmain (findf (lambda (c) (equal? (bir-code-label c) '(uart-bind main)))
                     (bir-module-codes (program-compilation-bir bpc))))
(check-true (and (ormap (lambda (i) (and (i-const? i)
                                         (pair? (i-const-op i))
                                         (eq? (car (i-const-op i)) 'image)))
                        (bir-code-instrs bmain))
                 #t))

;; 目标必须是本模块自己定义的变量（import/未知名字报错）
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module m layout
                       (region data (base #x1000) (size #x1000))
                       (symbol x (at #x1000) (size 8) (align 8) (kind data) (flags r w)))
                    '(module a rt
                       (layout-struct T (size 8) (align 8) ((a s64 0)))
                       (define-var (T x))
                       (layout-bind x nope)
                       (define-fun main () void (return)))))))

;; 自动符号不能当 layout-bind 目标
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module m layout
                       (region data (base #x1000) (size #x1000)))
                    '(module a rt
                       (layout-struct T (size 8) (align 8) ((a s64 0)))
                       (define-var (T x))
                       (layout-bind x data)
                       (define-fun main () void (return)))))))

;; 一个布局符号只能被绑定一次
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module m layout
                       (region data (base #x1000) (size #x1000))
                       (symbol x (at #x1000) (size 8) (align 8) (kind data) (flags r w)))
                    '(module a rt
                       (layout-struct T (size 8) (align 8) ((f s64 0)))
                       (define-var (T p))
                       (define-var (T q))
                       (layout-bind p x)
                       (layout-bind q x)
                       (define-fun main () void (return)))))))

;; mmio 目标必须是 raw、可写、无 init
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module m layout
                       (region data (base #x1000) (size #x1000))
                       (symbol x (at #x1000) (size 8) (align 8) (kind mmio) (flags r)))
                    '(module a rt
                       (layout-struct T (size 8) (align 8) ((f s64 0)))
                       (define-var (T p))
                       (layout-bind p x)
                       (define-fun main () void (return)))))))

;; 声明了 layout-bind 但没有 layout
(check-exn exn:fail?
           (lambda ()
             (compile-program
              (list '(module a rt
                       (layout-struct T (size 8) (align 8) ((f s64 0)))
                       (define-var (T p))
                       (layout-bind p x)
                       (define-fun main () void (return)))))))

(printf "program-test: ok\n")
