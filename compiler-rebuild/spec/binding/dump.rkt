#lang racket/base

;; spec/binding/dump.rkt — print every binding/interface product.
;;
;; This is the "single-step verification" view: each stage's output is a value
;; you can read, diff, or paste into golden.rkt.

(require "../legacy/binding.rkt"
         "../legacy/interface.rkt"
         "../../common/diagnostic.rkt"
         "example.rkt")

(define (show label datum)
  (printf "~a\n~s\n\n" label datum))

(show "lib: def requests"
      (map def-req->datum ex-lib-def-reqs))
(show "lib: bindings (assign-identities)"
      (map binding-event->datum ex-lib-bindings))
(show "lib: defined-sym table"
      (defined-table->datum ex-lib-defined-table))
(show "lib: provide request"
      (provide-req->datum ex-lib-provide-req))
(show "lib: exports (resolve-provides)"
      (map export-event->datum ex-lib-exports))
(show "lib: interface"
      (module-interface->datum ex-lib-iface))

(show "mid: imports (resolve-imports)"
      (map binding-event->datum ex-mid-imports))
(show "mid: interface"
      (module-interface->datum ex-mid-iface))

(show "app: imports"
      (map binding-event->datum ex-app-imports))
(show "app: interface"
      (module-interface->datum ex-app-iface))

(show "diagnostics: undefined export"
      (map diagnostic->datum ex-missing-diags))
(show "diagnostics: prelude export"
      (map diagnostic->datum ex-prelude-diags))
(show "diagnostics: unmatched selector"
      (map diagnostic->datum ex-unmatched-diags))
(show "diagnostics: import/def conflict"
      (map diagnostic->datum ex-conflict-diags))
