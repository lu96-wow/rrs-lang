#lang racket/base

;; rt language reader.
;;
;; This is an independent reader: it has its own tokenizer and does not call
;; the compiler's default reader.  It normalizes every surface datum directly
;; into core s-exp:
;;
;;   core-datum := nil | symbol | integer | boolean | pair
;;
;; Non-uniform surface forms do not survive:
;;
;;   "abc"   -> (#%string 97 98 99)
;;   #\A     -> (#%utf8 A)
;;   #\wow   -> (#%utf8 wow)
;;   #(1 2)  -> (#%vector 1 2)
;;   #u8(1 2)-> (#%bytes 1 2)
;;   #x10    -> 16                 ; integer atom
;;
;; `#%...` forms are explicit compiler-evaluation forms, not macros.  The
;; generic expander leaves them opaque; the core evaluator turns them into
;; atoms.  Character payloads keep the surface name; the language layer decides
;; what a name such as `wow` means.
;;
;; Quote / quasiquote / unquote are NOT rt forms and do not have `#%...`
;; normalization heads.  The reader rejects them as rt syntax errors (`'x`,
;; `'()`, `\`x`, `,x`).  There is no `#%quote` evaluation form.
;;
;; A source file may start with the language tag `rt`; the reader wraps the
;; remaining forms as `(module <absolute-file-path> rt body ...)` and injects
;; `(require rt-syntax)`.  The file reader also resolves relative require paths
;; to canonical s-exp path identifiers, loads the dependency file list, and
;; extracts `(bind-rt-entry <id>)` into an independent `(entry <module> <id>)`
;; datum.
;;
;; Core paths are Linux absolute path components as s-exp, not filesystem
;; strings:
;;
;;   a/b/c       -> (a b c)
;;   /a/b/c      -> (/ a b c)
;;
;; Path-string parsing and filesystem access stay in this reader/loader layer
;; and `common/protocol-path.rkt`.

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         file-path->module-path
         module-path->file-path
         entry-id? entry-id entry-id-module-path entry-id-name)

(require racket/list
         racket/port
         racket/path
         "../../common/api.rkt"
         "../../common/protocol-path.rkt")

;; Reader-level normalization heads.  These are compiler-evaluation forms,
;; not macros; the macro frontend leaves them opaque.
(define char-head '#%utf8)
(define string-head '#%string)
(define bytes-head '#%bytes)
(define vector-head '#%vector)
(define injected-requires '(rt-syntax))

(define empty-props (hash))

(struct reader-error exn:fail (srcloc) #:transparent)

;; ---------------------------------------------------------------------------
;; cursor

(struct rstate (src name pos) #:mutable)

(define (r-peek st [k 0])
  (define p (+ (rstate-pos st) k))
  (and (< p (string-length (rstate-src st)))
       (string-ref (rstate-src st) p)))

(define (r-next! st)
  (define c (r-peek st))
  (when (char? c) (set-rstate-pos! st (add1 (rstate-pos st))))
  c)

(define (r-eof? st) (>= (rstate-pos st) (string-length (rstate-src st))))

(define (r-loc st start)
  (srcloc (rstate-name st) start (rstate-pos st)))

(define (reader-fail st start fmt . args)
  (raise (reader-error (apply format fmt args)
                       (current-continuation-marks)
                       (r-loc st start))))

;; ---------------------------------------------------------------------------
;; core syntax construction

(define (atom-stx d loc)
  (stx d empty-scope-set loc empty-props))

(define (nil-stx loc)
  (make-syntax-nil empty-scope-set loc empty-props))

;; Build a syntax list from elements in reverse order (the reader's native
;; accumulator order).  The spine shares the list's srcloc; each element keeps
;; its own srcloc.
(define (spine-stx rev tail loc)
  (for/fold ([out tail]) ([x (in-list rev)])
    (stx (cons x out) empty-scope-set loc empty-props)))

(define (list-stx elems tail loc)
  (spine-stx (reverse elems) tail loc))

(define (form-stx head args loc)
  (list-stx (cons (atom-stx head loc) args) (nil-stx loc) loc))

;; ---------------------------------------------------------------------------
;; whitespace and comments

(define (delimiter? c)
  (or (not (char? c))
      (char-whitespace? c)
      (memv c '(#\( #\) #\[ #\] #\{ #\} #\" #\' #\` #\, #\;))))

(define (skip-space! st)
  (let loop ()
    (define c (r-peek st))
    (cond
      [(not c) (void)]
      [(char-whitespace? c) (r-next! st) (loop)]
      [(eqv? c #\;) ; line comment
       (let skip ()
         (define d (r-next! st))
         (cond [(not d) (void)]
               [(eqv? d #\newline) (loop)]
               [else (skip)]))]
      [(and (eqv? c #\#) (eqv? (r-peek st 1) #\|))
       (define start (rstate-pos st))
       (r-next! st) (r-next! st)
       (skip-block-comment! st start 1)
       (loop)]
      [(and (eqv? c #\#) (eqv? (r-peek st 1) #\;))
       (r-next! st) (r-next! st)
       (skip-space! st)
       (when (r-eof? st)
         (reader-fail st (- (rstate-pos st) 2) "datum comment at end of input"))
       (void (read-datum st))
       (loop)]
      [else (void)])))

(define (skip-block-comment! st start depth)
  (cond
    [(r-eof? st) (reader-fail st start "unterminated block comment")]
    [else
     (define a (r-next! st))
     (define b (r-peek st))
     (cond
       [(and (eqv? a #\|) (eqv? b #\#))
        (r-next! st)
        (unless (= depth 1) (skip-block-comment! st start (sub1 depth)))]
       [(and (eqv? a #\#) (eqv? b #\|))
        (r-next! st)
        (skip-block-comment! st start (add1 depth))]
       [else (skip-block-comment! st start depth)])]))

;; ---------------------------------------------------------------------------
;; datum reader

(define (read-datum st)
  (skip-space! st)
  (define start (rstate-pos st))
  (define c (r-peek st))
  (cond
    [(not c) (reader-fail st start "unexpected end of input")]
    [(or (eqv? c #\() (eqv? c #\[) (eqv? c #\{))
     (read-list-datum st start)]
    [(or (eqv? c #\)) (eqv? c #\]) (eqv? c #\}))
     (reader-fail st start "unexpected closing bracket")]
    [(memv c '(#\' #\` #\,))
     (reader-fail st start
                  "rt does not support quote/quasiquote syntax: ~a" c)]
    [(eqv? c #\") (read-string-datum st start)]
    [(eqv? c #\|) (read-escaped-symbol st start)]
    [(eqv? c #\#) (read-dispatch st start)]
    [else (read-token-datum st start)]))

(define (read-list-datum st start)
  (define open-ch (r-next! st))
  (define close-ch
    (case open-ch
      [(#\() #\)]
      [(#\[) #\]]
      [(#\{) #\}]
      [else (reader-fail st start "expected opening bracket, got ~a" open-ch)]))
  (let loop ([rev '()])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (reader-fail st start "unterminated list")]
      [(eqv? c close-ch)
       (r-next! st)
       (define loc (r-loc st start))
       (spine-stx rev (nil-stx loc) loc)]
      [(or (eqv? c #\)) (eqv? c #\]) (eqv? c #\}))
       (reader-fail st (rstate-pos st) "mismatched closing bracket: expected ~a, got ~a"
                    close-ch c)]
      [else
       (define d (read-datum st))
       (cond
         [(and (stx? d) (eq? (stx-e d) '|.|))
          (skip-space! st)
          (define tail (read-datum st))
          (skip-space! st)
          (define tail-close (r-peek st))
          (unless (eqv? tail-close close-ch)
            (reader-fail st (rstate-pos st)
                         "expected ~a after dotted tail, got ~a"
                         close-ch (if tail-close tail-close 'eof)))
          (r-next! st)
          (define loc (r-loc st start))
          (spine-stx rev tail loc)]
         [else (loop (cons d rev))])])))

;; ---------------------------------------------------------------------------
;; atoms

(define (read-token-datum st start)
  (define tok (scan-token st))
  (token->atom st start tok))

(define (token->atom st start tok)
  (cond
    [(string=? tok "") (reader-fail st start "unexpected character")]
    [(string=? tok ".") (atom-stx '|.| (r-loc st start))]
    [else
     (define n (string->number tok))
     (cond
       [(not n) (atom-stx (string->symbol tok) (r-loc st start))]
       [(not (exact-integer? n))
        (reader-fail st start "only fixnum integer literals are supported: ~a" tok)]
       [(not (fixnum? n))
        (reader-fail st start "integer literal out of fixnum range: ~a" tok)]
       [else (atom-stx n (r-loc st start))])]))

(define (scan-token st)
  (let loop ([acc '()])
    (define c (r-peek st))
    (if (delimiter? c)
        (list->string (reverse acc))
        (begin (r-next! st) (loop (cons c acc))))))

;; ---------------------------------------------------------------------------
;; strings / chars

(define (read-string-datum st start)
  (r-next! st)
  (let loop ([acc '()])
    (define c (r-next! st))
    (cond
      [(not c) (reader-fail st start "unterminated string")]
      [(eqv? c #\")
       (define bs (string->bytes/utf-8 (list->string (reverse acc))))
       (form-stx string-head
                 (for/list ([b (in-bytes bs)]) (atom-stx b (r-loc st start)))
                 (r-loc st start))]
      [(eqv? c #\\)
       (define e (r-next! st))
       (unless e (reader-fail st start "unterminated string escape"))
       (define decoded
         (case e
           [(#\n) #\newline]
           [(#\t) #\tab]
           [(#\r) #\return]
           [(#\a) #\u0007]
           [(#\b) #\u0008]
           [(#\v) #\u000b]
           [(#\f) #\u000c]
           [(#\0) #\nul]
           [(#\") #\"]
           [(#\\) #\\]
           [else (reader-fail st start "unknown string escape: \\~a" e)]))
       (loop (cons decoded acc))]
      [else (loop (cons c acc))])))

(define (read-escaped-symbol st start)
  (r-next! st)
  (let loop ([acc '()])
    (define c (r-next! st))
    (cond
      [(not c) (reader-fail st start "unterminated |symbol|")]
      [(eqv? c #\|)
       (atom-stx (string->symbol (list->string (reverse acc))) (r-loc st start))]
      [(eqv? c #\\)
       (define e (r-next! st))
       (unless e (reader-fail st start "unterminated |symbol|"))
       (loop (cons e acc))]
      [else (loop (cons c acc))])))

(define (char-form-stx name loc)
  (form-stx char-head (list (atom-stx name loc)) loc))

(define (read-char-datum st start)
  ;; Current position is just after `#\`.
  (define c (r-peek st))
  (cond
    [(not c) (reader-fail st start "unterminated character literal")]
    [(or (char-whitespace? c) (delimiter? c))
     (r-next! st)
     (define name
       (cond
         [(char=? c #\space) 'space]
         [(char=? c #\newline) 'newline]
         [(char=? c #\tab) 'tab]
         [else (string->symbol (string c))]))
     (char-form-stx name (r-loc st start))]
    [else
     (define tok (scan-token st))
     (when (string=? tok "")
       (reader-fail st start "empty character literal"))
     ;; Keep the surface name.  `wow`, `space`, `A`, `x41` are all payloads for
     ;; the language layer; this reader does not call char->integer.
     (char-form-stx (string->symbol tok) (r-loc st start))]))

;; ---------------------------------------------------------------------------
;; dispatch

(define (starts-with? st s)
  (for/and ([c (in-string s)] [k (in-naturals)])
    (eqv? c (r-peek st k))))

(define (skip-string! st s)
  (for ([_ (in-string s)]) (r-next! st)))

(define (read-boolean-or-token st start)
  (define tok (scan-token st))
  (cond
    [(member tok '("#t" "#true")) (atom-stx #t (r-loc st start))]
    [(member tok '("#f" "#false")) (atom-stx #f (r-loc st start))]
    [(string=? tok "#") (atom-stx (string->symbol "#") (r-loc st start))]
    [else (token->atom st start tok)]))

(define (read-dispatch st start)
  ;; Current character is `#`.
  (define c1 (r-peek st 1))
  (cond
    [(eqv? c1 #\() (r-next! st) (read-vector-datum st start)]
    [(starts-with? st "#u8(")
     (skip-string! st "#u8")
     (read-bytevector-datum st start)]
    [(starts-with? st "#vu8(")
     (skip-string! st "#vu8")
     (read-bytevector-datum st start)]
    [(eqv? c1 #\\) (r-next! st) (r-next! st) (read-char-datum st start)]
    [(or (eqv? c1 #\t) (eqv? c1 #\f))
     (read-boolean-or-token st start)]
    [else (read-boolean-or-token st start)]))

(define (read-sharp-sequence st start head what check-element)
  ;; Current char is `(`; the `#<prefix>` part was already consumed.
  (r-next! st)
  (let loop ([rev '()])
    (skip-space! st)
    (define c (r-peek st))
    (cond
      [(not c) (reader-fail st start "unterminated ~a" what)]
      [(eqv? c #\))
       (r-next! st)
       (form-stx head (reverse rev) (r-loc st start))]
      [(or (eqv? c #\]) (eqv? c #\}))
       (reader-fail st start "mismatched bracket in ~a" what)]
      [else
       (define d (read-datum st))
       (check-element d)
       (loop (cons d rev))])))

(define (read-vector-datum st start)
  (read-sharp-sequence st start vector-head "vector" (lambda (_d) (void))))

(define (read-bytevector-datum st start)
  (read-sharp-sequence
   st start bytes-head "bytevector"
   (lambda (d)
     (unless (and (stx? d) (exact-integer? (stx-e d))
                  (<= 0 (stx-e d) 255))
       (reader-fail st start
                    "bytevector element must be an exact integer in 0..255")))))

;; ---------------------------------------------------------------------------
;; top-level module and path handling

(define (module-form-syntax? s)
  (define elems (syntax-list-elements s))
  (and elems
       (>= (length elems) 4)
       (identifier? (car elems))
       (eq? (stx-e (car elems)) 'module)))

(define (inject-rt-require s)
  (cond
    [(module-form-syntax? s)
     (define loc (stx-srcloc s))
     (define elems (syntax-list-elements s))
     (define header (take elems 3))
     (define body (drop elems 3))
     (define injected
       (form-stx 'require
                 (for/list ([m (in-list injected-requires)])
                   (atom-stx m loc))
                 loc))
     (list-stx (append header (list injected) body) (nil-stx loc) loc)]
    [else s]))

(define (normalize-top-form s)
  (inject-rt-require s))

(define (module-path-stx path loc)
  (cond
    [(symbol? path) (atom-stx path loc)]
    [else
     (list-stx (for/list ([seg (in-list path)])
                 (atom-stx seg loc))
               (nil-stx loc) loc)]))

(define (absolute-file-path path)
  (define p (if (path? path) path (string->path path)))
  (simplify-path (path->complete-path p) #f))

(define (syntax-head-symbol s)
  (define els (syntax-list-elements s))
  (and els (identifier? (car els)) (stx-e (car els))))

(define (record-dependency! box mp)
  (unless (member mp (unbox box))
    (set-box! box (append (unbox box) (list mp)))))

(define (rebuild-syntax-list elems loc)
  (list-stx elems (nil-stx loc) loc))

(define (entry-id? x)
  (and (pair? x) (eq? (car x) 'entry) (= 3 (length x))))
(define (entry-id module-path name) (list 'entry module-path name))
(define (entry-id-module-path e) (list-ref e 1))
(define (entry-id-name e) (list-ref e 2))

(define (module-form-path-datum m)
  (define elems (syntax-list-elements m))
  (stx->datum (cadr elems)))

(define (parse-entry-form f)
  (define els (syntax-list-elements f))
  (unless (and els (= (length els) 2) (identifier? (cadr els)))
    (raise (reader-error "bind-rt-entry expects a function identifier"
                         (current-continuation-marks)
                         (stx-srcloc f))))
  (stx-e (cadr els)))

(define (normalize-module-stx module-stx source-dir deps-box)
  (define loc (stx-srcloc module-stx))
  (define elems (syntax-list-elements module-stx))
  (define header (take elems 3))
  (define module-path (stx->datum (cadr elems)))
  (define body-rev '())
  (define entry #f)
  (for ([f (in-list (drop elems 3))])
    (case (syntax-head-symbol f)
      [(require provide)
       (define-values (f* ds) (resolve-protocol-form f source-dir))
       (for ([d (in-list ds)]) (record-dependency! deps-box d))
       (set! body-rev (cons f* body-rev))]
      [(bind-rt-entry)
       (define name (parse-entry-form f))
       (when entry
         (raise (reader-error "duplicate bind-rt-entry in module"
                              (current-continuation-marks)
                              (stx-srcloc f))))
       (set! entry (entry-id module-path name))]
      [else (set! body-rev (cons f body-rev))]))
  (values (rebuild-syntax-list (append header (reverse body-rev)) loc)
          entry))

(define (shorthand-tag? s)
  (and (stx? s) (identifier? s) (eq? (stx-e s) 'rt)))

(define (wrap-shorthand forms module-path)
  (define tag (car forms))
  (define body (cdr forms))
  (define loc (stx-srcloc tag))
  (define path-s (module-path-stx module-path loc))
  (define lang-s (atom-stx 'rt loc))
  (form-stx 'module (cons path-s (cons lang-s body)) loc))

(define (default-shorthand-module-path name)
  (list (if (symbol? name) name '<rt>)))

(define (normalize-program-forms forms name module-path)
  (define deps-box (box '()))
  (cond
    [(and (pair? forms) (shorthand-tag? (car forms)))
     (define mp (or module-path (default-shorthand-module-path name)))
     (define wrapped (inject-rt-require (wrap-shorthand forms mp)))
     (define-values (module-stx entry)
       (normalize-module-stx wrapped (module-source-directory mp) deps-box))
     (values (list module-stx)
             (unbox deps-box)
             (if entry (list entry) '()))]
    [else
     (define modules '())
     (define entries '())
     (for ([f (in-list forms)])
       (define m (normalize-top-form f))
       (cond
         [(module-form-syntax? m)
          (define mp (module-form-path-datum m))
          (define-values (m* entry)
            (normalize-module-stx m (module-source-directory mp) deps-box))
          (set! modules (append modules (list m*)))
          (when entry (set! entries (append entries (list entry))))]
         [else (set! modules (append modules (list m)))]))
     (values modules (unbox deps-box) entries)]))

(define (read-datum-forms in name)
  (define st (rstate (port->string in) name 0))
  (let loop ([acc '()])
    (skip-space! st)
    (if (r-eof? st)
        (reverse acc)
        (loop (cons (read-datum st) acc)))))

(define (read-program-syntax in [name '<rt>]
                             #:module-path [module-path #f])
  (define forms (read-datum-forms in name))
  (define-values (modules _deps _entries)
    (normalize-program-forms forms name module-path))
  modules)

(define (read-program-string str [name '<rt>]
                             #:module-path [module-path #f])
  (read-program-syntax (open-input-string str)
                       name
                       #:module-path module-path))

(define (read-module-file path)
  (define abs (absolute-file-path path))
  (define name (path->string abs))
  (define forms
    (call-with-input-file abs
      (lambda (in) (read-datum-forms in name))))
  (define-values (modules deps entries)
    (normalize-program-forms forms name (file-path->module-path abs)))
  (unless (= (length modules) 1)
    (raise (reader-error "file must contain exactly one module"
                         (current-continuation-marks)
                         (srcloc name 0 0))))
  (values (car modules) deps (if (pair? entries) (car entries) #f)))

(define (read-program-file path)
  (define seen (make-hash))
  (define modules-rev '())
  (define root-entry #f)
  (define (visit file root?)
    (define abs (absolute-file-path file))
    (cond
      [(hash-has-key? seen abs) (void)]
      [else
       (hash-set! seen abs 'visiting)
       (define-values (module-stx deps entry) (read-module-file abs))
       (when root? (set! root-entry entry))
       (for ([dep (in-list deps)])
         (visit (module-path->file-path dep) #f))
       (hash-set! seen abs module-stx)
       (set! modules-rev (cons module-stx modules-rev))]))
  (visit path #t)
  (values (reverse modules-rev) root-entry))
