#lang racket/base

;; rt command line for the 0019 front end.
;;
;;   racket compiler/driver/cli.rkt -o app.bin examples/rt/app.rt \
;;     examples/rt/lib.rt examples/rt/uart-map.rt [--qemu]

(provide main)

(require racket/cmdline
         racket/file
         racket/path
         racket/system
         "compile-program.rkt"
         "compile-image.rkt")

(define (main args)
  (define out-path #f)
  (define qemu? #f)
  (define files
    (command-line
     #:program "rt"
     #:once-each
     [("-o" "--output") p "output image" (set! out-path p)]
     [("--qemu") "run qemu-system-riscv64" (set! qemu? #t)]
     [("--no-opt") "disable the MIR optimisation layer (opt/)"
      (current-optimize? #f)]
          #:args fs fs))
  (define paths (map (lambda (f) (if (path? f) f (string->path f))) files))
  (unless (pair? paths) (error 'cli "expected at least one source file"))
  (define pc (compile-program-files paths))
  (define r (program-compilation-result pc))
  (define out (or out-path (path-add-extension (car paths) ".bin")))
  (call-with-output-file out #:exists 'replace
    (lambda (o) (write-bytes (image-result-image r) o)))
  (printf "image: ~a (~a bytes) entry=#x~x\n"
          out (bytes-length (image-result-image r)) (image-result-entry r))
  (when qemu?
    (system (format "qemu-system-riscv64 -machine virt -nographic -bios none -kernel ~a"
                    (path->string (path->complete-path out)))))
  (void))

(module+ main (main (current-command-line-arguments)))
