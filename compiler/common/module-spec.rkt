#lang racket/base

;; Pure require/provide syntax parsing.
;;
;; This module is language-neutral: it only turns surface module protocol
;; syntax into printable data.  It does not know bindings, macro/value spaces,
;; languages, or types.  A consumer projects the part it owns.

(provide
 ;; name specs
 name-spec? name-spec
 name-spec-name name-spec-space name-spec->datum
 ;; require specs
 req-path? req-path req-path-path
 req-rename? req-rename req-rename-path req-rename-pairs
 req-prefix? req-prefix req-prefix-prefix req-prefix-inner
 req-only? req-only req-only-path req-only-names
 req-except? req-except req-except-path req-except-names
 req-for-phase? req-for-phase req-for-phase-phase req-for-phase-specs
 parse-require-spec
 require-spec? require-spec-paths require-spec->datum
 require-spec-items
 require-spec-may-import-macro?
 resolve-require-spec
 ;; provide specs
 provide-name? provide-name provide-name-space provide-name-id
 provide-all-defined? provide-all-defined
 provide-struct-out? provide-struct-out provide-struct-out-id
 provide-all-from? provide-all-from provide-all-from-paths
 provide-rename? provide-rename provide-rename-pairs
 provide-prefix? provide-prefix provide-prefix-prefix provide-prefix-specs
 provide-except? provide-except provide-except-inner provide-except-names
 provide-for-phase? provide-for-phase provide-for-phase-phase provide-for-phase-specs
 parse-provide-form
 parse-provide-spec
 provide-spec? provide-spec->datum)

(require racket/list
         racket/match
         "sexp.rkt"
         "syntax.rkt"
         "phase.rkt"
         "module-path.rkt"
         "diagnostic.rkt"
         "error.rkt")

;; Protocol-spec parse errors are structured diagnostics, not raw host errors.
(define (module-spec-error who fmt . args)
  (define msg (apply format fmt args))
  (raise-diagnostics!
   (list (make-diagnostic* who msg msg #f 'module #f))))

;; ---------------------------------------------------------------------------
;; name specs

;; A surface name selector.  `space = #f` means the user wrote a bare name.
;; Printable tagged-list shape: (name-spec space name)
(define (name-spec? x) (tagged-list? x 'name-spec))
(define (name-spec space name) (list 'name-spec space name))
(define (name-spec-space n) (list-ref n 1))
(define (name-spec-name n) (list-ref n 2))
;; space : #f | value | type | macro | label
;; name  : symbol

(define (datum->name-spec d)
  (cond
    [(symbol? d) (name-spec #f d)]
    [(and (pair? d)
          (= 2 (length d))
          (memq (car d) '(value type macro label))
          (symbol? (cadr d)))
     (name-spec (car d) (cadr d))]
    [else (module-spec-error 'module-spec "bad name spec: ~a" d)]))

(define (name-spec->datum n)
  (if (name-spec-space n)
      (list (name-spec-space n) (name-spec-name n))
      (name-spec-name n)))

;; ---------------------------------------------------------------------------
;; require specs

;; Printable tagged-list require specs.
(define (req-path? x) (tagged-list? x 'req-path))
(define (req-path path) (list 'req-path path))
(define (req-path-path x) (list-ref x 1))

(define (req-rename? x) (tagged-list? x 'req-rename))
(define (req-rename path pairs) (list 'req-rename path pairs))
(define (req-rename-path x) (list-ref x 1))
(define (req-rename-pairs x) (list-ref x 2))
;; pairs : (listof (list name-spec new-symbol))

(define (req-prefix? x) (tagged-list? x 'req-prefix))
(define (req-prefix prefix inner) (list 'req-prefix prefix inner))
(define (req-prefix-prefix x) (list-ref x 1))
(define (req-prefix-inner x) (list-ref x 2))

(define (req-only? x) (tagged-list? x 'req-only))
(define (req-only path names) (list 'req-only path names))
(define (req-only-path x) (list-ref x 1))
(define (req-only-names x) (list-ref x 2))
;; names : (listof name-spec)

(define (req-except? x) (tagged-list? x 'req-except))
(define (req-except path names) (list 'req-except path names))
(define (req-except-path x) (list-ref x 1))
(define (req-except-names x) (list-ref x 2))

(define (req-for-phase? x) (tagged-list? x 'req-for-phase))
(define (req-for-phase phase specs) (list 'req-for-phase phase specs))
(define (req-for-phase-phase x) (list-ref x 1))
(define (req-for-phase-specs x) (list-ref x 2))
;; phase : named phase symbol
;; specs : (listof require-spec), evaluated at the named phase

(define (require-spec? x)
  (or (req-path? x) (req-rename? x) (req-prefix? x)
      (req-only? x) (req-except? x) (req-for-phase? x)))

(define require-operators
  '(rename-in prefix-in only-in except-in for-phase for-syntax))

(define (parse-require-spec spec)
  (cond
    [(and (pair? spec) (memq (car spec) require-operators))
     (case (car spec)
       [(rename-in)
        (match spec
          [(list 'rename-in path pairs ...)
           (req-rename
            path
            (for/list ([p (in-list pairs)])
              (match p
                [(list old new)
                 (unless (symbol? new)
                   (module-spec-error 'module-spec "rename-in target must be a symbol: ~a" new))
                 (list (datum->name-spec old) new)]
                [_ (module-spec-error 'module-spec "bad rename-in pair: ~a" p)])))]
          [_ (module-spec-error 'module-spec "bad rename-in: ~a" spec)])]
       [(prefix-in)
        (match spec
          [(list 'prefix-in prefix inner)
           (req-prefix (name-spec-name (datum->name-spec prefix))
                       (parse-require-spec inner))]
          [_ (module-spec-error 'module-spec "bad prefix-in: ~a" spec)])]
       [(only-in)
        (match spec
          [(list 'only-in path names ...)
           (req-only path (map datum->name-spec names))]
          [_ (module-spec-error 'module-spec "bad only-in: ~a" spec)])]
       [(except-in)
        (match spec
          [(list 'except-in path names ...)
           (req-except path (map datum->name-spec names))]
          [_ (module-spec-error 'module-spec "bad except-in: ~a" spec)])]
       [(for-phase)
        (match spec
          [(list 'for-phase phase inner ...)
           (unless (phase-name? phase)
             (module-spec-error 'module-spec "unknown phase: ~a" phase))
           (when (null? inner)
             (module-spec-error 'module-spec "for-phase needs at least one require spec"))
           (req-for-phase phase (map parse-require-spec inner))]
          [_ (module-spec-error 'module-spec "bad for-phase: ~a" spec)])]
       [(for-syntax)
        ;; Sugar for the named syntax phase.  It is not a phase shift.
        (match spec
          [(list 'for-syntax inner ...)
           (when (null? inner)
             (module-spec-error 'module-spec "for-syntax needs at least one require spec"))
           (req-for-phase phase-syntax (map parse-require-spec inner))]
          [_ (module-spec-error 'module-spec "bad for-syntax: ~a" spec)])]
       [else (module-spec-error 'module-spec "bad require spec: ~a" spec)])]
    [(module-path? spec) (req-path spec)]
    [else (module-spec-error 'module-spec "bad require spec: ~a" spec)]))

(define (require-spec-paths spec)
  (paths-of (if (require-spec? spec) spec (parse-require-spec spec))))

(define (paths-of s)
  (match s
    [(list 'req-path p) (list p)]
    [(list 'req-rename p _) (list p)]
    [(list 'req-prefix _ inner) (paths-of inner)]
    [(list 'req-only p _) (list p)]
    [(list 'req-except p _) (list p)]
    [(list 'req-for-phase _ specs) (append* (map paths-of specs))]))

;; Flatten explicit phase wrappers into (phase . plain-spec) items.  Plain
;; specs use the base phase (runtime by default).  An outer for-phase applies
;; to its plain sibling specs; an inner for-phase names the target for its own
;; subtree.  This is explicit annotation, not an implicit shift.
(define (require-spec-items spec [base-phase phase-runtime])
  (let loop ([s (if (require-spec? spec) spec (parse-require-spec spec))]
             [phase base-phase])
    (match s
      [(list 'req-for-phase target specs)
       (append* (for/list ([inner (in-list specs)])
                  (loop inner target)))]
      [_ (list (cons phase s))])))

(define (require-spec->datum spec)
  (cond
    [(req-path? spec) (req-path-path spec)]
    [(req-rename? spec)
     (cons 'rename-in
           (cons (req-rename-path spec)
                 (for/list ([pr (in-list (req-rename-pairs spec))])
                   (list (name-spec->datum (car pr)) (cadr pr)))))]
    [(req-prefix? spec)
     (list 'prefix-in (req-prefix-prefix spec)
           (require-spec->datum (req-prefix-inner spec)))]
    [(req-only? spec)
     (cons 'only-in
           (cons (req-only-path spec)
                 (map name-spec->datum (req-only-names spec))))]
    [(req-except? spec)
     (cons 'except-in
           (cons (req-except-path spec)
                 (map name-spec->datum (req-except-names spec))))]
    [(req-for-phase? spec)
     (cons 'for-phase
           (cons (req-for-phase-phase spec)
                 (map require-spec->datum (req-for-phase-specs spec))))]
    [else spec]))


(define (name-spec-may-be-macro? n)
  (let ([sp (name-spec-space n)])
    (or (not sp) (eq? sp 'macro))))

(define (require-spec-may-import-macro? spec)
  (let loop ([s (if (require-spec? spec) spec (parse-require-spec spec))])
    (match s
      [(list 'req-path _) #t]
      [(list 'req-rename _ pairs)
       (for/or ([pr (in-list pairs)]) (name-spec-may-be-macro? (car pr)))]
      [(list 'req-prefix _ inner) (loop inner)]
      [(list 'req-only _ names)
       (for/or ([n (in-list names)]) (name-spec-may-be-macro? n))]
      ;; `except-in` imports every entry that is not excluded.  Without the
      ;; provider's interface we cannot prove that no macro is imported, even
      ;; when every excluded name is an explicit non-macro selector.
      [(list 'req-except _ _) #t]
      [(list 'req-for-phase _ specs)
       (for/or ([inner (in-list specs)]) (loop inner))])))

;; entries : (listof (list name space datum))
;; -> (values selected missing)
;; selected : (listof (list local-name space datum explicit?))
;; missing  : (listof name-spec)     ; only explicit-space selectors
;;
;; A bare name that matches nothing is not "missing"; another space may own it.
(define (resolve-require-spec spec entries)
  (define (find name space)
    (for/list ([e (in-list entries)]
               #:when (and (eq? (car e) name)
                           (or (not space) (eq? (cadr e) space))))
      e))
  (define (explicit? space) (and space #t))

  (let loop ([s (if (require-spec? spec) spec (parse-require-spec spec))])
    (match s
      [(list 'req-path _)
       (values (for/list ([e (in-list entries)])
                 (list (car e) (cadr e) (caddr e) #f))
               '())]
      [(list 'req-rename _ pairs)
       (define-values (selected-rev missing-rev)
         (for/fold ([selected-rev '()] [missing-rev '()]) ([pr (in-list pairs)])
           (define old (car pr))
           (define new (cadr pr))
           (define hits (find (name-spec-name old) (name-spec-space old)))
           (define selected-rev*
             (for/fold ([acc selected-rev]) ([e (in-list hits)])
               (cons (list new (cadr e) (caddr e)
                           (explicit? (name-spec-space old)))
                     acc)))
           (values selected-rev*
                   (if (and (null? hits) (name-spec-space old))
                       (cons old missing-rev)
                       missing-rev))))
       (values (reverse selected-rev) (reverse missing-rev))]
      [(list 'req-prefix prefix inner)
       (define-values (selected missing) (loop inner))
       (values (for/list ([x (in-list selected)])
                 (list (string->symbol (format "~a~a" prefix (car x)))
                       (cadr x) (caddr x) (cadddr x)))
               missing)]
      [(list 'req-only _ names)
       (define-values (selected-rev missing-rev)
         (for/fold ([selected-rev '()] [missing-rev '()]) ([n (in-list names)])
           (define hits (find (name-spec-name n) (name-spec-space n)))
           (define selected-rev*
             (for/fold ([acc selected-rev]) ([e (in-list hits)])
               (cons (list (car e) (cadr e) (caddr e)
                           (explicit? (name-spec-space n)))
                     acc)))
           (values selected-rev*
                   (if (and (null? hits) (name-spec-space n))
                       (cons n missing-rev)
                       missing-rev))))
       (values (reverse selected-rev) (reverse missing-rev))]
      [(list 'req-except _ names)
       (define drop
         (for/list ([n (in-list names)])
           (list (name-spec-name n) (name-spec-space n))))
       (define selected
         (for/list ([e (in-list entries)]
                    #:unless (for/or ([d (in-list drop)])
                               (and (eq? (car e) (car d))
                                    (or (not (cadr d)) (eq? (cadr e) (cadr d))))))
           (list (car e) (cadr e) (caddr e) #f)))
       (define missing
         (for/list ([n (in-list names)]
                    #:when (and (name-spec-space n)
                                (null? (find (name-spec-name n) (name-spec-space n)))))
           n))
       (values selected missing)]
      [(list 'req-for-phase _ specs)
       (define-values (selected-rev missing-rev)
         (for/fold ([selected-rev '()] [missing-rev '()])
                   ([inner (in-list specs)])
           (define-values (s m) (loop inner))
           (values (append (reverse s) selected-rev)
                   (append (reverse m) missing-rev))))
       (values (reverse selected-rev) (reverse missing-rev))])))

;; ---------------------------------------------------------------------------
;; provide specs

;; Printable tagged-list provide specs.
(define (provide-name? x) (tagged-list? x 'provide-name))
(define (provide-name space id) (list 'provide-name space id))
(define (provide-name-space x) (list-ref x 1))
(define (provide-name-id x) (list-ref x 2))
;; space : #f | value | type | macro | label
;; id    : stx identifier | symbol

(define (provide-all-defined? x) (tagged-list? x 'provide-all-defined))
(define (provide-all-defined) (list 'provide-all-defined))

(define (provide-struct-out? x) (tagged-list? x 'provide-struct-out))
(define (provide-struct-out id) (list 'provide-struct-out id))
(define (provide-struct-out-id x) (list-ref x 1))

(define (provide-all-from? x) (tagged-list? x 'provide-all-from))
(define (provide-all-from paths) (list 'provide-all-from paths))
(define (provide-all-from-paths x) (list-ref x 1))

(define (provide-rename? x) (tagged-list? x 'provide-rename))
(define (provide-rename pairs) (list 'provide-rename pairs))
(define (provide-rename-pairs x) (list-ref x 1))
;; pairs : (listof (list old-spec new-id))

(define (provide-prefix? x) (tagged-list? x 'provide-prefix))
(define (provide-prefix prefix specs) (list 'provide-prefix prefix specs))
(define (provide-prefix-prefix x) (list-ref x 1))
(define (provide-prefix-specs x) (list-ref x 2))

(define (provide-except? x) (tagged-list? x 'provide-except))
(define (provide-except inner names) (list 'provide-except inner names))
(define (provide-except-inner x) (list-ref x 1))
(define (provide-except-names x) (list-ref x 2))
;; names : (listof name-spec)

(define (provide-for-phase? x) (tagged-list? x 'provide-for-phase))
(define (provide-for-phase phase specs) (list 'provide-for-phase phase specs))
(define (provide-for-phase-phase x) (list-ref x 1))
(define (provide-for-phase-specs x) (list-ref x 2))
;; phase : named phase symbol
;; specs : (listof provide-spec), exported at the named phase

(define (provide-spec? x)
  (or (provide-name? x) (provide-all-defined? x) (provide-struct-out? x)
      (provide-all-from? x)
      (provide-rename? x) (provide-prefix? x) (provide-except? x)
      (provide-for-phase? x)))

(define (provide-form-specs form)
  (define e (syntax-list-elements form))
  (cond
    [(and e (eq? (stx-e (car e)) 'replace))
     (provide-form-specs (cadr e))]
    [(and e (eq? (stx-e (car e)) 'provide))
     (cdr e)]
    [else '()]))

(define (parse-provide-form form)
  (for/list ([s (in-list (provide-form-specs form))])
    (parse-provide-spec s)))

(define (parse-provide-spec spec)
  (define e (syntax-list-elements spec))
  (cond
    [(identifier? spec) (provide-name #f spec)]
    [(and e (pair? e))
     (case (stx-e (car e))
       [(value type macro label)
        (unless (and (= 2 (length e)) (identifier? (cadr e)))
          (module-spec-error 'module-spec "bad provide name spec: ~a" (stx->datum spec)))
        (provide-name (stx-e (car e)) (cadr e))]
       [(all-defined-out) (provide-all-defined)]
       [(struct-out)
        (unless (and (= 2 (length e)) (identifier? (cadr e)))
          (module-spec-error 'module-spec "bad struct-out: ~a" (stx->datum spec)))
        (provide-struct-out (cadr e))]
       [(all-from-out)
        (provide-all-from (map stx->datum (cdr e)))]
       [(rename-out)
        (provide-rename
         (for/list ([pr (in-list (cdr e))])
           (define pe (syntax-list-elements pr))
           (unless (and pe (= 2 (length pe)) (identifier? (cadr pe)))
             (module-spec-error 'module-spec "bad rename-out pair: ~a" (stx->datum pr)))
           (list (parse-provide-spec (car pe)) (cadr pe))))]
       [(prefix-out)
        (unless (>= (length e) 3)
          (module-spec-error 'module-spec "bad prefix-out: ~a" (stx->datum spec)))
        (provide-prefix (stx-e (cadr e))
                        (map parse-provide-spec (cddr e)))]
       [(except-out)
        (unless (>= (length e) 2)
          (module-spec-error 'module-spec "bad except-out: ~a" (stx->datum spec)))
        (define names
          (for/list ([n (in-list (cddr e))])
            (define d (stx->datum n))
            (datum->name-spec d)))
        (provide-except (parse-provide-spec (cadr e)) names)]
       [(for-phase)
        (unless (>= (length e) 3)
          (module-spec-error 'module-spec "bad for-phase provide: ~a" (stx->datum spec)))
        (define phase (stx-e (cadr e)))
        (unless (phase-name? phase)
          (module-spec-error 'module-spec "unknown phase: ~a" phase))
        (provide-for-phase phase (map parse-provide-spec (cddr e)))]
       [(for-syntax)
        (unless (>= (length e) 2)
          (module-spec-error 'module-spec "bad for-syntax provide: ~a" (stx->datum spec)))
        (provide-for-phase phase-syntax (map parse-provide-spec (cdr e)))]
       [else (module-spec-error 'module-spec "bad provide spec: ~a" (stx->datum spec))])]
    [else (module-spec-error 'module-spec "bad provide spec: ~a" (stx->datum spec))]))

(define (provide-spec->datum spec)
  (cond
    [(provide-name? spec)
     (define id (provide-name-id spec))
     (define name (if (stx? id) (stx->datum id) id))
     (if (provide-name-space spec)
         (list (provide-name-space spec) name)
         name)]
    [(provide-all-defined? spec) '(all-defined-out)]
    [(provide-struct-out? spec)
     (list 'struct-out (stx->datum (provide-struct-out-id spec)))]
    [(provide-all-from? spec) (cons 'all-from-out (provide-all-from-paths spec))]
    [(provide-rename? spec)
     (cons 'rename-out
           (for/list ([pr (in-list (provide-rename-pairs spec))])
             (list (provide-spec->datum (car pr))
                   (stx->datum (cadr pr)))))]
    [(provide-prefix? spec)
     (cons 'prefix-out
           (cons (provide-prefix-prefix spec)
                 (map provide-spec->datum (provide-prefix-specs spec))))]
    [(provide-except? spec)
     (cons 'except-out
           (cons (provide-spec->datum (provide-except-inner spec))
                 (map name-spec->datum (provide-except-names spec))))]
    [(provide-for-phase? spec)
     (cons 'for-phase
           (cons (provide-for-phase-phase spec)
                 (map provide-spec->datum (provide-for-phase-specs spec))))]
    [else spec]))
