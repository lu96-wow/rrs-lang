#lang racket/base

;; Branch / jump relaxation for asm s-exp.
;;
;; Input and output are printable asm item lists.  The pass only upgrades
;; control forms that no longer fit their short range:
;;
;;   jump:   j (jal x0, 4B, ±1MiB)
;;             -> jump-auipc-jalr x0 scratch, 8B, ±2GiB
;;
;;   branch: b-type (4B, ±4KiB)
;;             -> branch-jal cond rs1 rs2, 8B, ±1MiB
;;             -> branch-auipc-jalr scratch cond rs1 rs2, 12B, ±2GiB
;;
;; Algorithm state is explicit and data-shaped:
;;   - sites: immutable descriptions of every control item (index, kind,
;;     operands, target);
;;   - forms: one selected form symbol per site, aligned with sites;
;;   - each iteration lays out current forms, records labels + site offsets,
;;     and returns the next forms list.  Upgrades are monotone (a form only
;;     grows), so the fixpoint terminates with at most two upgrades per site.
;;
;; Public result:
;;
;;   (relax-info
;;     (iterations n)
;;     (converged? #t)
;;     (sites ((index kind form target offset target-offset distance size) ...)))

(provide relax-info?
         make-relax-info
         relax-info-iterations
         relax-info-converged?
         relax-info-sites
         relax-code
         relax-code-sections)

(require racket/list
         racket/match
         "../common/sexp.rkt"
         "asm.rkt"
         "asm-upstream.rkt"
         "registers.rkt"
         "riscv-api.rkt")


;; ---------------------------------------------------------------------------
;; public info shape

(define (relax-info? x) (tagged-list? x 'relax-info))
(define (make-relax-info iterations converged? sites)
  (list 'relax-info
        (list 'iterations iterations)
        (list 'converged? converged?)
        (list 'sites sites)))
(define (relax-info-iterations i) (tagged-field i 'iterations))
(define (relax-info-converged? i) (tagged-field i 'converged?))
(define (relax-info-sites i) (tagged-field i 'sites))

;; ---------------------------------------------------------------------------
;; internal site / state data (also printable s-exp)

(define (make-site index kind form cond rs1 rs2 target-label target-chain item)
  (list 'site
        (list 'index index)
        (list 'kind kind)
        (list 'form form)
        (list 'cond cond)
        (list 'rs1 rs1)
        (list 'rs2 rs2)
        (list 'target-label target-label)
        (list 'target-chain target-chain)
        (list 'item item)))

(define (site-index s) (tagged-field s 'index))
(define (site-kind s) (tagged-field s 'kind))
(define (site-form s) (tagged-field s 'form))
(define (site-cond s) (tagged-field s 'cond))
(define (site-rs1 s) (tagged-field s 'rs1))
(define (site-rs2 s) (tagged-field s 'rs2))
(define (site-target-label s) (tagged-field s 'target-label))
(define (site-target-chain s) (tagged-field s 'target-chain))
(define (site-item-origin s) (tagged-field s 'item))

(define branch-short-mnemonics '(beq bne blt bge bltu bgeu))

(define (branch-short? x)
  (and (memq x branch-short-mnemonics) #t))

;; Parse one asm item into a control site, or #f for non-control items.
(define (parse-site it index)
  (and (asm-insn? it)
       (let ([op (asm-insn-mnemonic it)]
             [ops (asm-insn-operands it)])
         (match (cons op ops)
           [(list 'j (? asm-sym? target))
            (define label (asm-sym-label target))
            (make-site index 'jump 'short #f #f #f
                       label (asm-label-chain label) it)]

           [(list (? branch-short? op) (? symbol? rs1) (? symbol? rs2)
                  (? asm-sym? target))
            (define label (asm-sym-label target))
            (make-site index 'branch 'short op rs1 rs2
                       label (asm-label-chain label) it)]

           [(list 'branch-jal (? branch-short? cond) (? symbol? rs1)
                  (? symbol? rs2) (? asm-sym? target))
            (define label (asm-sym-label target))
            (make-site index 'branch 'branch-jal
                       cond rs1 rs2
                       label (asm-label-chain label) it)]

           [(list 'branch-auipc-jalr (? symbol? tmp) (? branch-short? cond)
                  (? symbol? rs1) (? symbol? rs2) (? asm-sym? target))
            (define label (asm-sym-label target))
            (make-site index 'branch 'branch-auipc-jalr
                       cond rs1 rs2
                       label (asm-label-chain label) it)]

           [(list 'jump-auipc-jalr (? symbol? link) (? symbol? base)
                  (? asm-sym? target))
            (define label (asm-sym-label target))
            (make-site index 'jump 'jump-auipc-jalr #f #f #f
                       label (asm-label-chain label) it)]

           [_ #f]))))

(define (collect-sites items)
  (let loop ([its items] [index 0] [acc '()])
    (cond
      [(null? its) (reverse acc)]
      [else
       (define s (parse-site (car its) index))
       (loop (cdr its) (add1 index)
             (if s (cons s acc) acc))])))

;; ---------------------------------------------------------------------------
;; form selection

(define (form-rank kind form)
  (case kind
    [(jump)
     (case form
       [(short) 0]
       [(jump-auipc-jalr) 1]
       [else (error 'relax "bad jump form ~a" form)])]
    [(branch)
     (case form
       [(short) 0]
       [(branch-jal) 1]
       [(branch-auipc-jalr) 2]
       [else (error 'relax "bad branch form ~a" form)])]))

(define (rank->form kind rank)
  (case kind
    [(jump) (if (= rank 0) 'short 'jump-auipc-jalr)]
    [(branch) (case rank
                [(0) 'short]
                [(1) 'branch-jal]
                [(2) 'branch-auipc-jalr]
                [else (error 'relax "bad branch rank ~a" rank)])]))

;; Construct the asm item for a site/form.  Unchanged sites keep their exact
;; original item; upgrades use the reserved emitter scratch (`x31`).
(define (site-item site form)
  (if (eq? form (site-form site))
      (site-item-origin site)
      (case (site-kind site)
        [(jump)
         (case form
           [(jump-auipc-jalr)
            (asm-insn 'jump-auipc-jalr
                      'x0 relax-scratch
                      (asm-sym (site-target-label site)))]
           [else (error 'relax "cannot materialize jump form ~a" form)])]
        [(branch)
         (case form
           [(branch-jal)
            (asm-insn 'branch-jal
                      (site-cond site)
                      (site-rs1 site)
                      (site-rs2 site)
                      (asm-sym (site-target-label site)))]
           [(branch-auipc-jalr)
            (asm-insn 'branch-auipc-jalr
                      relax-scratch
                      (site-cond site)
                      (site-rs1 site)
                      (site-rs2 site)
                      (asm-sym (site-target-label site)))]
           [else (error 'relax "cannot materialize branch form ~a" form)])])))

;; Minimal form rank that reaches distance `d` from this site.  #f means the
;; distance is outside even the explicit far form; keep the current form and
;; let upstream `check` report the final out-of-range problem.
(define (required-rank site d xlen)
  (case (site-kind site)
    [(jump)
     (cond
       [(fits-jal? d) 0]
       [(fits-auipc-pair? d xlen) 1]
       [else #f])]
    [(branch)
     ;; branch-jal puts jal at +4; branch-auipc-jalr puts auipc at +4.
     (cond
       [(fits-branch? d) 0]
       [(fits-jal? (- d 4)) 1]
       [(fits-auipc-pair? (- d 4) xlen) 2]
       [else #f])]))

;; ---------------------------------------------------------------------------
;; explicit-state layout and upgrade passes

;; Walk items with the aligned site/form cursors.  State is passed as explicit
;; loop arguments; labels and site offsets are returned as source-order lists.
(define (layout-items items sites forms)
  (let loop ([its items] [index 0] [sites sites] [forms forms]
             [offset 0] [labels '()] [site-offsets '()])
    (cond
      [(null? its)
       (unless (and (null? sites) (null? forms))
         (error 'relax "site cursor not exhausted: ~a" (length sites)))
       (values (reverse labels) (reverse site-offsets))]
      [else
       (define site? (and (pair? sites)
                          (= index (site-index (car sites)))))
       (define-values (sites* forms* size)
         (if site?
             (values (cdr sites) (cdr forms)
                     (asm-item-size (site-item (car sites) (car forms))))
             (values sites forms (asm-item-size (car its)))))
       (define it (car its))
       (define labels*
         (if (asm-label? it)
             (cons (cons (asm-label-chain (asm-label-name it)) offset)
                   labels)
             labels))
       (define offsets*
         (if site? (cons offset site-offsets) site-offsets))
       (loop (cdr its) (add1 index) sites* forms* (+ offset size)
             labels* offsets*)])))

(define (labels->table labels)
  ;; Internal lookup table only; output order remains driven by source-order
  ;; labels/sites lists so results stay deterministic.
  (define t (make-hash))
  (for ([cell (in-list labels)])
    (hash-set! t (car cell) (cdr cell)))
  t)

(define (upgrade-forms sites forms site-offsets labels xlen)
  (define label-table (labels->table labels))
  (for/list ([site (in-list sites)]
             [form (in-list forms)]
             [offset (in-list site-offsets)])
    (define target-off (hash-ref label-table (site-target-chain site) #f))
    (if (not target-off)
        form
        (let* ([d (- target-off offset)]
               [req (required-rank site d xlen)])
          (if (not req)
              form
              (let ([kind (site-kind site)]
                    [cur (form-rank (site-kind site) form)])
                (rank->form kind (max cur req))))))))

(define (rewrite-items items sites forms)
  (let loop ([its items] [index 0] [sites sites] [forms forms] [acc '()])
    (cond
      [(null? its)
       (unless (and (null? sites) (null? forms))
         (error 'relax "site cursor not exhausted during rewrite"))
       (reverse acc)]
      [else
       (define it (car its))
       (define site? (and (pair? sites)
                          (= index (site-index (car sites)))))
       (cond
         [site?
          (loop (cdr its) (add1 index)
                (cdr sites) (cdr forms)
                (cons (site-item (car sites) (car forms)) acc))]
         [else
          (loop (cdr its) (add1 index) sites forms (cons it acc))])])))

(define (site-report sites forms site-offsets labels)
  (define label-table (labels->table labels))
  (for/list ([site (in-list sites)]
             [form (in-list forms)]
             [offset (in-list site-offsets)])
    (define target-off (hash-ref label-table (site-target-chain site) #f))
    (list 'site
          (list 'index (site-index site))
          (list 'kind (site-kind site))
          (list 'form form)
          (list 'target (site-target-chain site))
          (list 'offset offset)
          (list 'target-offset target-off)
          (list 'distance (and target-off (- target-off offset)))
          (list 'size (asm-item-size (site-item site form))))))

;; ---------------------------------------------------------------------------
;; section-aware layout for independent code sections

;; Each section is (list align items).  Section starts follow the same
;; align-up rule as the upstream layout pass, so relaxation sees the exact
;; distance including inter-section alignment padding.
(define (layout-section-items sections sites forms)
  (let loop ([secs sections] [index 0] [sites sites] [forms forms]
             [cursor 0] [labels '()] [site-offsets '()])
    (cond
      [(null? secs)
       (unless (and (null? sites) (null? forms))
         (error 'relax "site cursor not exhausted across sections"))
       (values (reverse labels) (reverse site-offsets))]
      [else
       (define align (caar secs))
       (define its (cadar secs))
       (define start
         (if (zero? align)
             cursor
             (* align (quotient (+ cursor (sub1 align)) align))))
       (define-values (index* sites* forms* end-off labels* offsets*)
         (let item-loop ([its its] [idx index] [sites sites] [forms forms]
                         [offset start] [labels labels] [offsets site-offsets])
           (cond
             [(null? its)
              (values idx sites forms offset labels offsets)]
             [else
              (define it (car its))
              (define site? (and (pair? sites)
                                 (= idx (site-index (car sites)))))
              (define-values (sites* forms* size)
                (if site?
                    (values (cdr sites) (cdr forms)
                            (asm-item-size (site-item (car sites) (car forms))))
                    (values sites forms (asm-item-size it))))
              (define labels*
                (if (asm-label? it)
                    (cons (cons (asm-label-chain (asm-label-name it)) offset)
                          labels)
                    labels))
              (define offsets*
                (if site? (cons offset offsets) offsets))
              (item-loop (cdr its) (add1 idx) sites* forms*
                         (+ offset size) labels* offsets*)])))
       (loop (cdr secs) index* sites* forms* end-off labels* offsets*)])))

(define (split-item-chunks items lengths)
  (let loop ([its items] [ls lengths] [acc '()])
    (cond
      [(null? ls)
       (unless (null? its)
         (error 'relax "leftover items after section chunk split"))
       (reverse acc)]
      [else
       (define n (car ls))
       (define-values (head tail) (split-at its n))
       (loop tail (cdr ls) (cons head acc))])))

(define (relax-code-sections sections)
  (define flat (append* (map cadr sections)))
  (define lengths (map (lambda (s) (length (cadr s))) sections))
  (define sites (collect-sites flat))
  (define forms0 (map site-form sites))
  (define xlen (target-xlen riscv-target))
  (let loop ([forms forms0] [iterations 1])
    (define-values (labels site-offsets)
      (layout-section-items sections sites forms))
    (define next-forms
      (upgrade-forms sites forms site-offsets labels xlen))
    (cond
      [(equal? next-forms forms)
       (define out (rewrite-items flat sites forms))
       (define chunks (split-item-chunks out lengths))
       (define info
         (make-relax-info iterations #t
                          (site-report sites forms site-offsets labels)))
       (values chunks info)]
      [else
       (loop next-forms (add1 iterations))])))

;; ---------------------------------------------------------------------------
;; entry

(define (relax-code items)
  (define sites (collect-sites items))
  (define forms0 (map site-form sites))
  (define xlen (target-xlen riscv-target))
  (let loop ([forms forms0] [iterations 1])
    (define-values (labels site-offsets) (layout-items items sites forms))
    (define next-forms
      (upgrade-forms sites forms site-offsets labels xlen))
    (cond
      [(equal? next-forms forms)
       (define out (rewrite-items items sites forms))
       (define info
         (make-relax-info iterations #t
                          (site-report sites forms site-offsets labels)))
       (values out info)]
      [else
       (loop next-forms (add1 iterations))])))
