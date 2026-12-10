#lang racket/base

;; rt 命令行：编译 .rt 文件并写出 flat 镜像
;;
;;   racket compiler/driver/cli-rt.rkt -o hello.bin examples/rt/hello.rt [--entry main] [--qemu]

(provide main)

(require racket/cmdline
         racket/system
         racket/file
         racket/pretty
         "rt-compile.rkt"
         "program.rkt"
         "../backend/api.rkt")

(define (main args)
  (define out-path #f)
  (define entry 'main)
  (define qemu? #f)
  (define emit 'emit)
  (define src
    (command-line
     #:program "rt"
     #:once-each
     [("-o" "--output") path "输出镜像" (set! out-path path)]
     [("--entry") name "入口函数名" (set! entry (string->symbol name))]
     [("--qemu") "运行 qemu-system-riscv64" (set! qemu? #t)]
     [("--emit") stage "停在这一层并打印产物（read/parse/typecheck/lower/emit）"
      (set! emit (string->symbol stage))]
     #:args files files))
  (set! src (map (lambda (f) (if (path? f) f (string->path f))) src))
  (define src-path (car src))
  (define multi? (> (length src) 1))
  (define c (cond
              [multi? (compile-program-files src entry)]
              [(eq? emit 'emit)
               (compile-rt-source (file->string src-path) (path->string src-path)
                                  (default-image-params) entry)]
              [else (compile-rt-until (file->string src-path) emit (path->string src-path)
                                      (default-image-params) entry)]))
  (define out (or out-path (path-add-extension src-path ".bin")))
  (if (not (eq? emit 'emit))
      (if multi?
          (error 'cli "--emit is only supported for single-module compiles")
          (let ([artifact (case emit
                            [(read) (rt-compilation-syntax c)]
                            [(parse) (rt-compilation-module c)]
                            [(typecheck) (rt-compilation-checked c)]
                            [(lower) (rt-compilation-bir c)]
                            [else (error 'cli "unknown --emit stage ~a" emit)])])
            (pretty-print artifact)))
      (begin
        (let ([img (if multi? (program-compilation-image c) (rt-compilation-image c))]
              [ent (if multi? (program-compilation-entry c) (rt-compilation-entry c))])
          (call-with-output-file out #:exists 'replace
            (lambda (o) (write-bytes img o)))
          (printf "image: ~a (~a bytes) entry=#x~x\n" out (bytes-length img) ent))))
  (when (and qemu? (eq? emit 'emit))
    (system "qemu-system-riscv64 -machine virt -nographic -bios none -kernel ~a"
            (path->string (path->complete-path out))))
  (void))

(module+ main (main (current-command-line-arguments)))
