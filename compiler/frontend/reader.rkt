#lang racket/base

;; Frontend reader selector.
;;
;; There are two independent backend readers:
;;   - compiler/lang/rt/reader.rkt      (rt language + rt default syntax)
;;   - compiler/lang/scheme/reader.rkt  (scheme language + scheme default syntax)
;;
;; This frontend selector only inspects module headers / shorthand tags and
;; delegates whole modules and files to the selected backend reader.  It does
;; not own a shared reader core and does not parameterize reader policy.
;;
;; Programs may contain multiple top-level `(module ...)` forms in different
;; languages (for example a scheme module requiring an rt helper module); the
;; selector splits top-level source forms, selects the reader by each module's
;; declared language, and merges the resulting normalized module syntax.

(provide read-program-string
         read-program-syntax
         read-module-file
         read-program-file
         default-module-file-paths
         module-form-syntax? module-form-path-datum module-form-language)

(require racket/file
         racket/list
         racket/path
         racket/port
         racket/runtime-path
         racket/string
         "../common/api.rkt"
         "../common/diagnostic.rkt"
         "../common/error.rkt"
         "../common/protocol-path.rkt"
         (prefix-in rt: "../lang/rt/reader.rkt")
         (prefix-in scheme: "../lang/scheme/reader.rkt"))

(define-runtime-path lang-lib-dir "../../lang-lib")
(define default-module-file-paths
  (list (build-path lang-lib-dir "rt-default-syntax.rt")
        (build-path lang-lib-dir "scheme-default-syntax.scm")))

;; ---------------------------------------------------------------------------
;; module syntax helpers (frontend graph/driver only)

(define (module-form-syntax? s)
  (define elems (syntax-list-elements s))
  (and elems
       (>= (length elems) 4)
       (identifier? (car elems))
       (eq? (stx-e (car elems)) 'module)))

(define (module-form-path-datum m)
  (define elems (syntax-list-elements m))
  (stx->datum (cadr elems)))

(define (module-form-language m)
  (define elems (syntax-list-elements m))
  (and elems (>= (length elems) 3)
       (let ([l (caddr elems)])
         (cond
           [(symbol? (stx-e l)) (stx-e l)]
           [else (stx->datum l)]))))

;; ---------------------------------------------------------------------------
;; selector diagnostics

(define (selector-fail name start end msg)
  (define loc (srcloc name start end))
  (define d (make-diagnostic* 'reader msg #f loc 'reader #f))
  (raise (diagnostic-exn msg (current-continuation-marks) (list d))))

;; ---------------------------------------------------------------------------
;; minimal top-level source scanner (header selection only)
;;
;; The scanner only finds balanced top-level form spans and module header
;; language tags.  Actual datum parsing/normalization is always performed by
;; the selected backend reader.

(define (ch-at s i)
  (and (>= i 0)
       (< i (string-length s))
       (string-ref s i)))

(define (scanner-delimiter? c)
  (or (not (char? c))
      (char-whitespace? c)
      (memv c '(#\( #\) #\[ #\] #\{ #\} #\" #\' #\` #\, #\;))))

(define (starts-at? s i sub)
  (and (<= (+ i (string-length sub)) (string-length s))
       (string=? (substring s i (+ i (string-length sub))) sub)))

(define (skip-line s i)
  (cond
    [(>= i (string-length s)) i]
    [(char=? (string-ref s i) #\newline) (add1 i)]
    [else (skip-line s (add1 i))]))

(define (skip-block-comment s i name)
  (let loop ([j (+ i 2)] [depth 1])
    (cond
      [(>= j (string-length s))
       (selector-fail name i j "unterminated block comment")]
      [(and (char=? (string-ref s j) #\#)
            (let ([k (ch-at s (add1 j))])
              (and k (char=? k #\|))))
       (loop (+ j 2) (add1 depth))]
      [(and (char=? (string-ref s j) #\|)
            (let ([k (ch-at s (add1 j))])
              (and k (char=? k #\#))))
       (if (= depth 1)
           (+ j 2)
           (loop (+ j 2) (sub1 depth)))]
      [else (loop (add1 j) depth)])))

(define (skip-string s i name)
  (let loop ([j (add1 i)])
    (cond
      [(>= j (string-length s))
       (selector-fail name i j "unterminated string")]
      [(char=? (string-ref s j) #\\)
       (if (< (add1 j) (string-length s))
           (loop (+ j 2))
           (selector-fail name i (string-length s)
                          "unterminated string escape"))]
      [(char=? (string-ref s j) #\") (add1 j)]
      [else (loop (add1 j))])))

(define (skip-escaped-symbol s i name)
  (let loop ([j (add1 i)])
    (cond
      [(>= j (string-length s))
       (selector-fail name i j "unterminated |symbol|")]
      [(char=? (string-ref s j) #\\)
       (if (< (add1 j) (string-length s))
           (loop (+ j 2))
           (selector-fail name i (string-length s)
                          "unterminated |symbol|"))]
      [(char=? (string-ref s j) #\|) (add1 j)]
      [else (loop (add1 j))])))

(define (scan-token-end s i)
  (let loop ([j i])
    (if (scanner-delimiter? (ch-at s j))
        j
        (loop (add1 j)))))

(define (skip-token s i)
  (scan-token-end s i))

(define (skip-list s i name)
  (define open (ch-at s i))
  (define close
    (case open
      [(#\() #\)] [(#\[) #\]] [(#\{) #\}] [else #\)]))
  (let loop ([j (add1 i)])
    (define k (skip-space-comments s j name))
    (define c (ch-at s k))
    (cond
      [(not c)
       (selector-fail name i k "unterminated list")]
      [(char=? c close) (add1 k)]
      [(memv c '(#\) #\] #\}))
       (selector-fail name k (add1 k) "mismatched closing bracket")]
      [else (loop (skip-datum s k name))])))

(define (skip-space-comments s i name)
  (let loop ([j i])
    (define c (ch-at s j))
    (cond
      [(not c) j]
      [(char-whitespace? c) (loop (add1 j))]
      [(char=? c #\;) (loop (skip-line s (add1 j)))]
      [(and (char=? c #\#)
            (let ([k (ch-at s (add1 j))])
              (and k (char=? k #\|))))
       (loop (skip-block-comment s j name))]
      [(and (char=? c #\#)
            (let ([k (ch-at s (add1 j))])
              (and k (char=? k #\;))))
       (define next (skip-space-comments s (+ j 2) name))
       (loop (skip-datum s next name))]
      [else j])))

(define (skip-datum s i name)
  (define j (skip-space-comments s i name))
  (define c (ch-at s j))
  (cond
    [(not c) j]
    [(memv c '(#\( #\[ #\{)) (skip-list s j name)]
    [(memv c '(#\) #\] #\})) (add1 j)]
    [(char=? c #\") (skip-string s j name)]
    [(char=? c #\|) (skip-escaped-symbol s j name)]
    [(memv c '(#\' #\` #\,))
     (define k
       (if (and (char=? c #\,)
                (let ([d (ch-at s (add1 j))])
                  (and d (char=? d #\@))))
           (+ j 2)
           (add1 j)))
     (skip-datum s k name)]
    [(char=? c #\#)
     (cond
       [(let ([d (ch-at s (add1 j))])
          (and d (char=? d #\\)))
        (define k (+ j 3))
        (define first (ch-at s (+ j 2)))
        (cond
          [(not first) k]
          [(or (char-whitespace? first)
               (memv first '(#\( #\) #\[ #\] #\{ #\} #\" #\' #\` #\, #\;)))
           k]
          [else (skip-token s (+ j 2))])]
       [(let ([d (ch-at s (add1 j))])
          (and d (char=? d #\()))
        (skip-list s (add1 j) name)]
       [(starts-at? s j "#u8(") (skip-list s (+ j 3) name)]
       [(starts-at? s j "#vu8(") (skip-list s (+ j 4) name)]
       [else (skip-token s j)])]
    [else (skip-token s j)]))

(define (top-level-spans s name)
  (let loop ([i (skip-space-comments s 0 name)] [acc '()])
    (cond
      [(>= i (string-length s)) (reverse acc)]
      [else
       (define j (skip-datum s i name))
       (if (<= j i)
           (reverse acc)
           (loop (skip-space-comments s j name)
                 (cons (cons i j) acc)))])))

;; ---------------------------------------------------------------------------
;; language detection

(define (leading-shorthand s name)
  (define i (skip-space-comments s 0 name))
  (define c (ch-at s i))
  (cond
    [(not c) #f]
    [(memv c '(#\( #\[ #\{)) #f]
    [else
     (define end (scan-token-end s i))
     (define tok (substring s i end))
     (cond
       [(string=? tok "rt") 'rt]
       [(string=? tok "scheme") 'scheme]
       [else #f])]))

(define (detect-module-language chunk name)
  (define i (skip-space-comments chunk 0 name))
  (define c (ch-at chunk i))
  (cond
    [(not (and c (memv c '(#\( #\[ #\{)))) #f]
    [else
     (define head-start (skip-space-comments chunk (add1 i) name))
     (define head-end (scan-token-end chunk head-start))
     (define head (substring chunk head-start head-end))
     (cond
       [(not (string=? head "module")) #f]
       [else
        (define path-start (skip-space-comments chunk head-end name))
        (define path-end (skip-datum chunk path-start name))
        (define lang-start (skip-space-comments chunk path-end name))
        (define lang-end (scan-token-end chunk lang-start))
        (define lang
          (and (< lang-start lang-end)
               (substring chunk lang-start lang-end)))
        (cond
          [(equal? lang "rt") 'rt]
          [(equal? lang "scheme") 'scheme]
          [else #f])])]))

(define (detect-source-language str name)
  (define sh (leading-shorthand str name))
  (cond
    [sh sh]
    [else
     (define spans (top-level-spans str name))
     (define lang
       (and (pair? spans)
            (let ([span (car spans)])
              (detect-module-language
               (substring str (car span) (cdr span)) name))))
     (or lang
         (selector-fail name 0 (min 1 (string-length str))
                        "cannot determine reader language from source header"))]))

(define (file-language path)
  (define abs (absolute-file-path path))
  (detect-source-language (file->string abs) (path->string abs)))

(define (absolute-file-path path)
  (define p (if (path? path) path (string->path path)))
  (simplify-path (path->complete-path p) #f))

;; ---------------------------------------------------------------------------
;; default syntax module partitioning + backend dispatch

(define (defaults-by-language paths)
  (define rt-rev '())
  (define scheme-rev '())
  (for ([p (in-list paths)])
    (case (file-language p)
      [(rt) (set! rt-rev (cons p rt-rev))]
      [(scheme) (set! scheme-rev (cons p scheme-rev))]))
  (hash 'rt (reverse rt-rev) 'scheme (reverse scheme-rev)))

(define (reader-read-program-string lang str name module-path defaults)
  (case lang
    [(rt) (rt:read-program-string str name
                                  #:module-path module-path
                                  #:default-module-paths defaults)]
    [(scheme) (scheme:read-program-string str name
                                          #:module-path module-path
                                          #:default-module-paths defaults)]
    [else (selector-fail name 0 0 (format "unknown reader language: ~a" lang))]))

(define (reader-read-module-file lang abs defaults)
  (case lang
    [(rt) (rt:read-module-file abs #:default-module-paths defaults)]
    [(scheme) (scheme:read-module-file abs #:default-module-paths defaults)]
    [else (selector-fail (path->string abs) 0 0
                         (format "unknown reader language: ~a" lang))]))

(define (module-form-key m)
  (and (module-form-syntax? m)
       (module-path-canonical (module-form-path-datum m))))

(define (raise-duplicate-module! fallback-name m)
  (define loc (stx-srcloc m))
  (define src (and loc (srcloc-source loc)))
  (selector-fail (or src fallback-name)
                 (if loc (srcloc-start loc) 0)
                 (if loc (srcloc-end loc) 0)
                 (format "duplicate module path: ~a"
                         (module-form-path-datum m))))

;; ---------------------------------------------------------------------------
;; public reader selector API

(define (read-program-string str [name '<mixed>]
                             #:module-path [module-path #f]
                             #:default-module-paths
                             [default-paths default-module-file-paths])
  (define defaults (defaults-by-language default-paths))
  (define sh (leading-shorthand str name))
  (cond
    [sh
     (reader-read-program-string sh str name module-path
                                 (hash-ref defaults sh '()))]
    [else
     (define spans (top-level-spans str name))
     ;; Default syntax modules are identical across chunks of the same language;
     ;; collect them by canonical path and emit each once.  User modules instead
     ;; must be unique by canonical path.
     (define default-forms (make-hash))
     (define default-order-rev '())
     (define overridden-defaults (make-hash))
     (define user-seen (make-hash))
     (define users-rev '())
     (for ([span (in-list spans)])
       (define start (car span))
       (define end (cdr span))
       (define chunk (substring str start end))
       (define lang
         (or (detect-module-language chunk name)
             (selector-fail name start end
                            "cannot determine reader language from module header")))
       (define padded (string-append (make-string start #\space) chunk))
       (define forms
         (reader-read-program-string lang padded name module-path
                                     (hash-ref defaults lang '())))
       (unless (pair? forms)
         (selector-fail name start end "module reader produced no forms"))
       ;; For a single top-level module chunk, the backend reader returns its
       ;; default syntax modules followed by exactly one user module.
       (define user (last forms))
       (define chunk-defaults (drop-right forms 1))
       (for ([d (in-list chunk-defaults)])
         (define k (module-form-key d))
         (unless (hash-has-key? default-forms k)
           (hash-set! default-forms k d)
           (set! default-order-rev (cons k default-order-rev))))
       (define uk (module-form-key user))
       (when (hash-has-key? user-seen uk)
         (raise-duplicate-module! name user))
       (hash-set! user-seen uk #t)
       (when (hash-has-key? default-forms uk)
         (hash-set! overridden-defaults uk #t))
       (set! users-rev (cons user users-rev)))
     (define defaults-out
       (for/list ([k (in-list (reverse default-order-rev))]
                  #:unless (hash-has-key? overridden-defaults k))
         (hash-ref default-forms k)))
     (append defaults-out (reverse users-rev))]))

(define (read-program-syntax in [name '<mixed>]
                             #:module-path [module-path #f]
                             #:default-module-paths
                             [default-paths default-module-file-paths])
  (read-program-string (port->string in) name
                       #:module-path module-path
                       #:default-module-paths default-paths))

(define (read-module-file path
                          #:default-module-paths
                          [default-paths default-module-file-paths])
  (define abs (absolute-file-path path))
  (define defaults (defaults-by-language default-paths))
  (define lang (file-language abs))
  (reader-read-module-file lang abs (hash-ref defaults lang '())))

(define (read-program-file path
                           #:default-module-paths
                           [default-paths default-module-file-paths])
  (define defaults (defaults-by-language default-paths))
  (define file-cache (make-hash))
  (define (read-file-entry abs)
    (hash-ref!
     file-cache abs
     (lambda ()
       (define lang (file-language abs))
       (define-values (stx deps entry)
         (reader-read-module-file lang abs (hash-ref defaults lang '())))
       (list stx deps entry))))
  (define default-file-map
    (for/hash ([p (in-list default-paths)])
      (define abs (absolute-file-path p))
      (define entry (read-file-entry abs))
      (values (module-path-canonical (module-form-path-datum (car entry))) abs)))
  (define (dep-file dep)
    (hash-ref default-file-map
              (module-path-canonical dep)
              (lambda () (module-path->file-path dep))))
  (define seen (make-hash))
  (define modules-rev '())
  (define root-entry #f)
  (define (visit file root?)
    (define abs (absolute-file-path file))
    (cond
      [(eq? (hash-ref seen abs #f) 'visiting)
       (selector-fail (path->string abs) 0 0
                      (format "module dependency cycle involving ~a"
                              (path->string abs)))]
      [(hash-has-key? seen abs) (void)]
      [else
       (hash-set! seen abs 'visiting)
       (define entry (read-file-entry abs))
       (define stx (car entry))
       (define deps (cadr entry))
       (define entry-mod (caddr entry))
       (when root? (set! root-entry entry-mod))
       (for ([dep (in-list deps)])
         (visit (dep-file dep) #f))
       (hash-set! seen abs 'done)
       (set! modules-rev (cons stx modules-rev))]))
  (visit path #t)
  (values (reverse modules-rev) root-entry))
