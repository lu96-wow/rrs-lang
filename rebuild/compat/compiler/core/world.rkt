#lang racket/base

;; Independent world artifact and section-table data shapes.
;;
;; A world artifact carries:
;;   - link-abi version of this connection contract;
;;   - a world symbol (generic; no hardcoded language semantics);
;;   - physical sections;
;;   - exported raw symbols (code/data/section-anchor);
;;   - declared imports from other worlds.
;;
;; Printable s-exp shape:
;;
;;   (world-artifact
;;     (link-abi 1)
;;     (world <symbol>)
;;     (sections (<section> ...))
;;     (exports (<export> ...))
;;     (imports (<import> ...)))

(provide section? make-section
         section-name section-kind section-align section-items
         section-kind?
         world-artifact? make-world-artifact
         world-artifact-link-abi world-artifact-world
         world-artifact-sections world-artifact-exports world-artifact-imports
         validate-section validate-world-artifact
         world-artifact->string string->world-artifact
         write-world-artifact read-world-artifact
         write-world-artifact-file read-world-artifact-file)

(require racket/list
         racket/file
         racket/port
         "../common/sexp.rkt"
         "link-contract.rkt")

(define (section? x) (tagged-list? x 'section))
(define (section-kind? x) (memq x '(code data hole)))
(define (make-section name kind align items)
  (unless (symbol? name)
    (raise-arguments-error 'section "name must be a symbol" "name" name))
  (unless (section-kind? kind)
    (raise-arguments-error 'section "bad section kind" "kind" kind))
  (unless (and (exact-positive-integer? align))
    (raise-arguments-error 'section "align must be positive" "align" align))
  (list 'section
        (list 'name name)
        (list 'kind kind)
        (list 'align align)
        (list 'items items)))
(define (section-name s) (tagged-field s 'name))
(define (section-kind s) (tagged-field s 'kind))
(define (section-align s) (tagged-field s 'align))
(define (section-items s) (tagged-field s 'items))

(define (world-artifact? x) (tagged-list? x 'world-artifact))
(define (make-world-artifact world sections [exports '()] [imports '()])
  (unless (symbol? world)
    (raise-arguments-error 'world-artifact "world must be a symbol" "world" world))
  (list 'world-artifact
        (list 'link-abi LINK-ABI-VERSION)
        (list 'world world)
        (list 'sections sections)
        (list 'exports exports)
        (list 'imports imports)))
(define (world-artifact-link-abi w) (tagged-field w 'link-abi))
(define (world-artifact-world w) (tagged-field w 'world))
(define (world-artifact-sections w) (tagged-field w 'sections))
(define (world-artifact-exports w) (tagged-field w 'exports))
(define (world-artifact-imports w) (tagged-field w 'imports))

;; ---------------------------------------------------------------------------
;; validation and file serialization

(define (validate-section s)
  (unless (section? s)
    (raise-arguments-error 'world-artifact "bad section" "section" s))
  (unless (symbol? (section-name s))
    (raise-arguments-error 'world-artifact "bad section name" "section" s))
  (unless (section-kind? (section-kind s))
    (raise-arguments-error 'world-artifact "bad section kind" "section" s))
  (unless (exact-positive-integer? (section-align s))
    (raise-arguments-error 'world-artifact "bad section align" "section" s))
  (unless (list? (section-items s))
    (raise-arguments-error 'world-artifact "section items must be a list"
                           "section" s))
  s)

(define (validate-unique-labels who entries)
  (define chains (map (lambda (e) (link-label->chain (tagged-field e 'symbol))) entries))
  (define keys (map (lambda (c) (format "~s" c)) chains))
  (unless (= (length keys) (length (remove-duplicates keys)))
    (raise-arguments-error who "duplicate symbols" "symbols" keys)))

(define (validate-world-artifact w)
  (unless (world-artifact? w)
    (raise-arguments-error 'world-artifact "not a world artifact" "artifact" w))
  (unless (= (world-artifact-link-abi w) LINK-ABI-VERSION)
    (raise-arguments-error 'world-artifact
                           "unsupported link-abi version"
                           "artifact" (world-artifact-link-abi w)))
  (unless (symbol? (world-artifact-world w))
    (raise-arguments-error 'world-artifact "world must be a symbol" "artifact" w))
  (define sections (world-artifact-sections w))
  (unless (list? sections)
    (raise-arguments-error 'world-artifact "sections must be a list" "artifact" w))
  (for ([s (in-list sections)]) (validate-section s))
  (define names (map section-name sections))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-arguments-error 'world-artifact "duplicate section name" "artifact" w))
  (define exports (world-artifact-exports w))
  (unless (list? exports)
    (raise-arguments-error 'world-artifact "exports must be a list" "artifact" w))
  (for ([e (in-list exports)]) (validate-export e))
  (validate-unique-labels 'world-artifact exports)
  (define imports (world-artifact-imports w))
  (unless (list? imports)
    (raise-arguments-error 'world-artifact "imports must be a list" "artifact" w))
  (for ([i (in-list imports)]) (validate-import i))
  (validate-unique-labels 'world-artifact imports)
  w)

(define (world-artifact->string w)
  (validate-world-artifact w)
  (with-output-to-string (lambda () (write w))))

(define (string->world-artifact str)
  (define in (open-input-string str))
  (define datum (read in))
  (when (eof-object? datum)
    (raise-arguments-error 'world-artifact "empty world artifact file"))
  (define trailing (read in))
  (unless (eof-object? trailing)
    (raise-arguments-error 'world-artifact
                           "trailing datum after world artifact" "datum" trailing))
  (validate-world-artifact datum))

(define (write-world-artifact w out)
  (validate-world-artifact w)
  (write w out)
  (newline out))

(define (read-world-artifact in)
  (define datum (read in))
  (when (eof-object? datum)
    (raise-arguments-error 'world-artifact "empty world artifact stream"))
  (define trailing (read in))
  (unless (eof-object? trailing)
    (raise-arguments-error 'world-artifact
                           "trailing datum after world artifact" "datum" trailing))
  (validate-world-artifact datum))

(define (write-world-artifact-file w path)
  (call-with-output-file path #:exists 'replace
    (lambda (out) (write-world-artifact w out))))

(define (read-world-artifact-file path)
  (call-with-input-file path read-world-artifact))
