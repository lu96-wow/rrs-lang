#lang racket/base

;; Canonical source manifest for the scheme runtime world.
;;
;; This is the single source of truth for which `.rt` modules are compiled into
;; the rt world that backs a scheme image.  The scheme driver and the
;; scheme/state runtime tests must both consume this manifest so the runtime
;; modules exercised by tests are exactly the ones shipped by the driver.
;;
;; Order follows module dependencies (rt foundation, state ABI, trap, state
;; helpers, GC, general runtime libraries, world init).

(provide runtime-module-relative-parts
         runtime-module-paths)

(define runtime-module-relative-parts
  '(("rt" "runtime" "mem.rt")
    ("rt" "runtime" "object.rt")
    ("rt" "runtime" "rt.rt")
    ("scheme" "runtime" "value-abi.rt")
    ("scheme" "state" "runtime" "state-abi.rt")
    ("scheme" "runtime" "trap.rt")
    ("scheme" "state" "runtime" "roots.rt")
    ("scheme" "state" "runtime" "boundary.rt")
    ("scheme" "state" "runtime" "control.rt")
    ("scheme" "state" "runtime" "snapshot.rt")
    ("scheme" "state" "runtime" "context.rt")
    ("scheme" "state" "runtime" "init.rt")
    ("scheme" "state" "runtime" "alloc.rt")
    ("scheme" "state" "runtime" "segment.rt")
    ("scheme" "state" "runtime" "gc.rt")
    ("scheme" "runtime" "numbers.rt")
    ("scheme" "runtime" "hash.rt")
    ("scheme" "runtime" "objects.rt")
    ("scheme" "state" "runtime" "world_init.rt")))

(define (runtime-module-paths rebuild-root)
  (for/list ([parts (in-list runtime-module-relative-parts)])
    (apply build-path rebuild-root parts)))
