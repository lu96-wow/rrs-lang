#lang racket/base

;; Independent world artifact and section-table data shapes.
;;
;; A world artifact is produced by compiling one language world (rt or scheme)
;; without assuming anything about the other world's physical placement.  The
;; final linker (`linker.rkt`) consumes printable artifacts and combines their
;; independent sections into one deterministic image.
;;
;; Shapes are printable s-exp data:
;;
;;   (section
;;     (name <symbol>)
;;     (kind code | data | hole)
;;     (align <positive-integer>)
;;     (items (<asm-item> | <data-item> ...)))
;;
;;   (world-artifact
;;     (world rt | scheme)
;;     (sections (<section> ...))
;;     (entries (<entry-datum> ...))     ; rt-abi-export / scheme entry metadata
;;     (externs ((symbol <label>) ...))) ; unresolved cross-world references

(provide section? make-section
         section-name section-kind section-align section-items
         section-kind?
         world-artifact? make-world-artifact
         world-artifact-world world-artifact-sections
         world-artifact-entries world-artifact-externs
         validate-section validate-world-artifact
         world-artifact->string string->world-artifact
         write-world-artifact read-world-artifact
         write-world-artifact-file read-world-artifact-file)

(require racket/list
         racket/file
         racket/port
         "../common/sexp.rkt")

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
(define (make-world-artifact world sections [entries '()] [externs '()])
  (unless (memq world '(rt scheme))
    (raise-arguments-error 'world-artifact "bad world" "world" world))
  (list 'world-artifact
        (list 'world world)
        (list 'sections sections)
        (list 'entries entries)
        (list 'externs externs)))
(define (world-artifact-world w) (tagged-field w 'world))
(define (world-artifact-sections w) (tagged-field w 'sections))
(define (world-artifact-entries w) (tagged-field w 'entries))
(define (world-artifact-externs w) (tagged-field w 'externs))


;; ---------------------------------------------------------------------------
;; validation and file serialization
;;
;; The artifact shape is already printable s-exp; `write`/`read` preserves all
;; asm/data items (including byte-string data items).  File boundaries are also
;; where malformed hand-edited artifacts are rejected.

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

(define (validate-world-artifact w)
  (unless (world-artifact? w)
    (raise-arguments-error 'world-artifact "not a world artifact" "artifact" w))
  (unless (memq (world-artifact-world w) '(rt scheme))
    (raise-arguments-error 'world-artifact "bad world symbol" "artifact" w))
  (define sections (world-artifact-sections w))
  (unless (list? sections)
    (raise-arguments-error 'world-artifact "sections must be a list" "artifact" w))
  (for ([s (in-list sections)]) (validate-section s))
  (define names (map section-name sections))
  (unless (= (length names) (length (remove-duplicates names)))
    (raise-arguments-error 'world-artifact "duplicate section name" "artifact" w))
  (unless (list? (world-artifact-entries w))
    (raise-arguments-error 'world-artifact "entries must be a list" "artifact" w))
  (unless (list? (world-artifact-externs w))
    (raise-arguments-error 'world-artifact "externs must be a list" "artifact" w))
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
