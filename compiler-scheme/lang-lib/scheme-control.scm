(module (scheme control) scheme
  ;; R7RS-small/Racket-style control facade.  Written with core forms only
  ;; (default modules do not inject the default-syntax module).
  ;;
  ;; Prompt nodes are typed prompt objects (type 10) linked by parent in the
  ;; context current-prompt slot; continuation capture/resume saves/restores
  ;; the context prompt/winder roots.  Rest-argument lambdas implement the
  ;; optional tag/handler arguments and multi-value delivery (values bundles,
  ;; type 20) without changing the fixed 24B frame header.
  (provide call-with-continuation-prompt
           abort-current-continuation
           %append2
           default-continuation-prompt-tag
           call/cc call-with-current-continuation
           call-with-composable-continuation
           call/ec call-with-escape-continuation
           values call-with-values
           current-continuation-marks
           continuation-mark-set-first
           continuation-mark-set->list
           %mark-map-set
           %dynamic-wind
           %run-under-root-prompt)

  ;; Unique identity used to distinguish an abort value delivered to the
  ;; prompt wrapper's return site from a normal proc result.
  (#%define-values (prompt-abort-tag) (cons 0 0))

  (#%define-values (default-continuation-prompt-tag) (cons 0 0))

  ;; Used by the default-syntax `append` macro.
  (#%define-values (%append2)
    (lambda (a b)
      (if (null? a)
          b
          (cons (car a) (%append2 (cdr a) b)))))

  ;; Frame-indexed per-frame mark map set (unique key per frame).
  (#%define-values (%mark-map-set)
    (lambda (map key val)
      (if (null? map)
          (%make-mark key val (quote ()))
          (if (eq? (%mark-key map) key)
              (%make-mark key val (%mark-next map))
              (%make-mark (%mark-key map) (%mark-val map)
                          (%mark-map-set (%mark-next map) key val))))))

  ;; --------------------------------------------------------------------
  ;; Multi-value bundle helpers.  A values bundle is type 20 with payload
  ;; values at +16; single values stay bare and zero/multi values use bundles.

  (#%define-values (%list-length)
    (lambda (xs)
      (if (null? xs) 0 (+ 1 (%list-length (cdr xs))))))

  (#%define-values (%list-ref)
    (lambda (xs i)
      (if (= i 0) (car xs) (%list-ref (cdr xs) (- i 1)))))

  (#%define-values (%list->bundle)
    (lambda (xs)
      ((lambda (n)
         (if (= n 0)
             (%make-values-0)
             (if (= n 1)
                 (car xs)
                 (if (= n 2)
                     (%make-values-2 (%list-ref xs 0) (%list-ref xs 1))
                     (if (= n 3)
                         (%make-values-3 (%list-ref xs 0) (%list-ref xs 1)
                                         (%list-ref xs 2))
                         (if (= n 4)
                             (%make-values-4 (%list-ref xs 0) (%list-ref xs 1)
                                             (%list-ref xs 2) (%list-ref xs 3))
                             (if (= n 5)
                                 (%make-values-5 (%list-ref xs 0) (%list-ref xs 1)
                                                 (%list-ref xs 2) (%list-ref xs 3)
                                                 (%list-ref xs 4))
                                 (if (= n 6)
                                     (%make-values-6 (%list-ref xs 0) (%list-ref xs 1)
                                                     (%list-ref xs 2) (%list-ref xs 3)
                                                     (%list-ref xs 4) (%list-ref xs 5))
                                     (if (= n 7)
                                         (%make-values-7 (%list-ref xs 0) (%list-ref xs 1)
                                                         (%list-ref xs 2) (%list-ref xs 3)
                                                         (%list-ref xs 4) (%list-ref xs 5)
                                                         (%list-ref xs 6))
                                         (if (= n 8)
                                             (%make-values-8 (%list-ref xs 0) (%list-ref xs 1)
                                                             (%list-ref xs 2) (%list-ref xs 3)
                                                             (%list-ref xs 4) (%list-ref xs 5)
                                                             (%list-ref xs 6) (%list-ref xs 7))
                                             (%arity-error)))))))))))
       (%list-length xs))))

  ;; Normalize a rest-argument list: empty -> zero-values bundle, one ->
  ;; bare value, multiple -> bundle.
  (#%define-values (%list->value)
    (lambda (xs)
      (if (null? xs)
          (%make-values-0)
          (if (null? (cdr xs))
              (car xs)
              (%list->bundle xs)))))

  ;; Apply PROC to a delivered value: bundles are unpacked into multiple
  ;; arguments; bare values are passed as a single argument.
  (#%define-values (%invoke-with-value)
    (lambda (proc v)
      (if (%values? v)
          ((lambda (n)
             (if (= n 0)
                 (proc)
                 (if (= n 1)
                     (proc (%values-ref v 0))
                     (if (= n 2)
                         (proc (%values-ref v 0) (%values-ref v 1))
                         (if (= n 3)
                             (proc (%values-ref v 0) (%values-ref v 1)
                                   (%values-ref v 2))
                             (if (= n 4)
                                 (proc (%values-ref v 0) (%values-ref v 1)
                                       (%values-ref v 2) (%values-ref v 3))
                                 (if (= n 5)
                                     (proc (%values-ref v 0) (%values-ref v 1)
                                           (%values-ref v 2) (%values-ref v 3)
                                           (%values-ref v 4))
                                     (if (= n 6)
                                         (proc (%values-ref v 0) (%values-ref v 1)
                                               (%values-ref v 2) (%values-ref v 3)
                                               (%values-ref v 4) (%values-ref v 5))
                                         (if (= n 7)
                                             (proc (%values-ref v 0) (%values-ref v 1)
                                                   (%values-ref v 2) (%values-ref v 3)
                                                   (%values-ref v 4) (%values-ref v 5)
                                                   (%values-ref v 6))
                                             (if (= n 8)
                                                 (proc (%values-ref v 0) (%values-ref v 1)
                                                       (%values-ref v 2) (%values-ref v 3)
                                                       (%values-ref v 4) (%values-ref v 5)
                                                       (%values-ref v 6) (%values-ref v 7))
                                                 (%arity-error)))))))))))
           (%values-count v))
          (proc v))))

  ;; Identity across multiple values (used as escape-continuation handler).
  (#%define-values (%identity-values)
    (lambda args (%list->value args)))

  ;; --------------------------------------------------------------------
  ;; Relative prompt/winder splicing and reentrant winder transitions.

  ;; Relative winder clones carry their original dynamic-extent identity in
  ;; the origin slot; ordinary winders have origin=null and are their own id.
  (#%define-values (%winder-identity)
    (lambda (w)
      ((lambda (o) (if (null? o) w o)) (%winder-origin w))))

  (#%define-values (%winder-same?)
    (lambda (a b)
      (if (null? a)
          (null? b)
          (if (null? b)
              #f
              (eq? (%winder-identity a) (%winder-identity b))))))

  ;; Splice a captured relative winder chain onto a new outer base chain,
  ;; preserving each node's dynamic-extent identity.
  (#%define-values (%splice-winders)
    (lambda (rel base)
      (if (null? rel)
          base
          (%make-winder-clone
           (%winder-before rel)
           (%winder-after rel)
           (%splice-winders (%winder-parent rel) base)
           ((lambda (o) (if (null? o) rel o)) (%winder-origin rel))))))

  (#%define-values (%winder-at-depth)
    (lambda (w d)
      (if (null? w)
          w
          (if (= (%winder-depth w) d)
              w
              (%winder-at-depth (%winder-parent w) d)))))

  (#%define-values (%prompt-entry-winders-for)
    (lambda (rel-prompt base-winders target-winders)
      ((lambda (rel-entry)
         (if (null? rel-entry)
             (%winder-at-depth target-winders (%winder-depth base-winders))
             (%winder-at-depth
              target-winders
              (+ (%winder-depth base-winders)
                 (%winder-depth rel-entry)))))
       (%prompt-entry-winders rel-prompt))))

  ;; Clone a captured relative prompt chain onto a target boundary prompt and
  ;; target spliced winder chain.
  (#%define-values (%splice-prompts)
    (lambda (rel base-prompt base-winders target-winders)
      (if (null? rel)
          base-prompt
          (%make-prompt
           (%prompt-tag rel)
           (%prompt-handler rel)
           (%splice-prompts (%prompt-parent rel)
                            base-prompt base-winders target-winders)
           (%prompt-outer-k rel)
           (%prompt-entry-winders-for rel base-winders target-winders)))))

  ;; Reentrant winder-chain transition state machine.
  ;; Args: (cur target a b phase)
  ;;   phase 0: align a/b by depth until eq? finds their common suffix in a
  ;;            (b is aligned in parallel; both end at the common node)
  ;;   phase 1: leave cur -> common(a); set current-winders to parent *before*
  ;;            calling each after thunk, then tail-recurse with the parent
  ;;   phase 2: enter target -> common(a) outer-first; walk target parents first
  ;;            so pre-thunks run outermost-to-innermost, each before its winder
  ;;            is installed; returns the fully entered target chain
  ;; Any control jump inside an after/before thunk abandons this recursion and
  ;; starts a fresh transition from the already-updated ctx.current-winders.
  (#%define-values (%wind-step)
    (lambda (cur target a b phase)
      (if (= phase 0)
          (if (%winder-same? a b)
              (%wind-step cur target a b 1)
              (if (> (%winder-depth a) (%winder-depth b))
                  (%wind-step cur target (%winder-parent a) b 0)
                  (if (> (%winder-depth b) (%winder-depth a))
                      (%wind-step cur target a (%winder-parent b) 0)
                      (%wind-step cur target (%winder-parent a)
                                  (%winder-parent b) 0))))
          (if (= phase 1)
              (if (%winder-same? cur a)
                  (%wind-step cur target a b 2)
                  (begin
                    (%set-current-winders! (%winder-parent cur))
                    ((%winder-after cur))
                    (%wind-step (%winder-parent cur) target a b 1)))
              (if (%winder-same? target a)
                  target
                  (begin
                    (%wind-step cur (%winder-parent target) a b 2)
                    ((%winder-before target))
                    (%set-current-winders! target)
                    target))))))

  ;; dynamic-wind procedure core kept in the trusted control module so a
  ;; thunk's multiple-value result can pass through the before/after wrapper
  ;; without being mistaken for a single-value context error.
  (#%define-values (%dynamic-wind)
    (lambda (before thunk after)
      (before)
      ((lambda (parent)
         ((lambda (w)
            (%set-current-winders! w)
            ((lambda (result)
               (%set-current-winders! parent)
               (after)
               result)
             (thunk)))
          (%make-winder before after parent)))
       (%get-current-winders))))

  (#%define-values (%abort-value?)
    (lambda (v)
      (if (pair? v) (eq? (car v) prompt-abort-tag) #f)))

  (#%define-values (%find-prompt)
    (lambda (tag chain)
      (if (null? chain)
          #f
          (if (eq? (%prompt-tag chain) tag)
              chain
              (%find-prompt tag (%prompt-parent chain))))))

  ;; --------------------------------------------------------------------
  ;; Prompt installation with default handler support.

  ;; A #f handler means the Racket default handler: it receives one thunk and
  ;; calls it with the same prompt tag reinstalled.
  (#%define-values (%default-prompt-handler)
    (lambda (tag)
      (lambda (thunk)
        (%call-with-continuation-prompt-3 thunk tag #f))))

  ;; Prompt installation uses a dedicated prompt-barrier frame (lowered by
  ;; %call-with-prompt); no full-stack continuation snapshot is captured at
  ;; prompt entry.  An abort truncates directly to the barrier and returns the
  ;; tagged abort value to the %call-with-prompt return site, where the outer
  ;; wrapper runs the handler after restoring the parent prompt.
  (#%define-values (%call-with-continuation-prompt-3)
    (lambda (proc tag handler)
      ((lambda (prompt)
         (%set-current-prompt! prompt)
         ((lambda (result)
            (begin
              (%set-current-prompt! (%prompt-parent prompt))
              (if (%abort-value? result)
                  (%invoke-with-value
                   (if handler handler (%default-prompt-handler tag))
                   (cdr result))
                  result)))
          (%call-with-prompt proc prompt)))
       (%make-prompt tag handler (%get-current-prompt) (quote ())
                     (%get-current-winders)))))

  ;; (call-with-continuation-prompt proc [tag handler]) with Racket defaults.
  (#%define-values (call-with-continuation-prompt)
    (lambda (proc . rest)
      (if (null? rest)
          (%call-with-continuation-prompt-3
           proc default-continuation-prompt-tag #f)
          (if (null? (cdr rest))
              (%call-with-continuation-prompt-3 proc (car rest) #f)
              (if (null? (cdr (cdr rest)))
                  (%call-with-continuation-prompt-3 proc (car rest)
                                                    (car (cdr rest)))
                  (%arity-error))))))

  ;; Root prompt wrapper installed by the compiler-synthesized entry thunk:
  ;; the default prompt tag always has a root prompt/barrier for the whole
  ;; program extent (module initialization and main).
  (#%define-values (%run-under-root-prompt)
    (lambda (thunk)
      (%call-with-continuation-prompt-3
       thunk default-continuation-prompt-tag #f)))

  ;; (abort-current-continuation tag v ...) delivers zero, one, or many values.
  (#%define-values (abort-current-continuation)
    (lambda (tag . vals)
      ((lambda (prompt)
         (if prompt
             (begin
               (%wind-step (%get-current-winders)
                           (%prompt-entry-winders prompt)
                           (%get-current-winders)
                           (%prompt-entry-winders prompt)
                           0)
               (%set-current-prompt! (%prompt-parent prompt))
               (%abort-to-prompt
                tag (cons prompt-abort-tag (%list->value vals))))
             (%no-matching-prompt)))
       (%find-prompt tag (%get-current-prompt)))))

  ;; --------------------------------------------------------------------
  ;; Continuation application helpers with relative dynamic-chain splice.

  (#%define-values (%apply-delimited-spliced)
    (lambda (cont value base-prompt base-winders)
      ((lambda (target-winders)
         ((lambda (target-prompt)
            (begin
              (%wind-step (%get-current-winders) target-winders
                          (%get-current-winders) target-winders 0)
              (%apply-delimited-continuation
               cont value target-prompt target-winders)))
          (%splice-prompts (%continuation-prompt-chain cont)
                           base-prompt base-winders target-winders)))
       (%splice-winders (%continuation-winders cont) base-winders))))

  (#%define-values (%apply-composable-spliced)
    (lambda (cont value)
      ((lambda (base-winders)
         ((lambda (target-winders)
            ((lambda (target-prompt)
               (begin
                 (%wind-step base-winders target-winders
                             base-winders target-winders 0)
                 (%apply-composable-continuation
                  cont value target-prompt target-winders)))
             (%splice-prompts (%continuation-prompt-chain cont)
                              (%get-current-prompt)
                              base-winders target-winders)))
          (%splice-winders (%continuation-winders cont) base-winders)))
       (%get-current-winders))))

  (#%define-values (%apply-captured-callcc)
    (lambda (cont value tag)
      ((lambda (prompt)
         (if prompt
             (%apply-delimited-spliced
              cont (cons prompt-abort-tag value)
              prompt (%prompt-entry-winders prompt))
             (%no-matching-prompt)))
       (%find-prompt tag (%get-current-prompt)))))

  (#%define-values (%apply-captured-composable)
    (lambda (cont value)
      (%apply-composable-spliced
       cont (cons prompt-abort-tag value))))

  (#%define-values (%apply-captured-callcc-full)
    (lambda (cont value)
      (begin
        (%wind-step (%get-current-winders)
                    (%continuation-winders cont)
                    (%get-current-winders)
                    (%continuation-winders cont)
                    0)
        (%resume-continuation cont (cons prompt-abort-tag value)))))

  ;; --------------------------------------------------------------------
  ;; Public continuation API.

  ;; Low-level call/cc core given an explicit prompt tag.  Captured delimited
  ;; when a matching prompt exists; legacy full capture remains as a fallback
  ;; for programs compiled without the root-prompt entry wrapper.
  (#%define-values (%call/cc-with-tag)
    (lambda (proc tag)
      ((lambda (prompt)
         ;; Evaluate the inner application non-tail so the capture frame (this
         ;; function's frame) stays intact and separate from the wrapper frame
         ;; that invokes proc; applying the captured continuation immediately
         ;; from proc then lands on the correct shared capture frame.
         ((lambda (r) r)
          ((lambda (v)
             (if (%abort-value? v)
                 (cdr v)
                 ((lambda (r) r)
                  (proc (lambda args
                          (if prompt
                              (%apply-captured-callcc
                               v (%list->value args) tag)
                              (%apply-captured-callcc-full
                               v (%list->value args))))))))
           (if prompt
               (%capture-delimited-continuation tag)
               (if (eq? tag default-continuation-prompt-tag)
                   (%capture-continuation)
                   (%no-matching-prompt))))))
       (%find-prompt tag (%get-current-prompt)))))

  ;; (call/cc proc [tag])
  (#%define-values (call/cc)
    (lambda (proc . rest)
      (if (null? rest)
          (%call/cc-with-tag proc default-continuation-prompt-tag)
          (if (null? (cdr rest))
              (%call/cc-with-tag proc (car rest))
              (%arity-error)))))

  (#%define-values (call-with-current-continuation)
    (lambda (proc . rest)
      (if (null? rest)
          (call/cc proc)
          (if (null? (cdr rest))
              (call/cc proc (car rest))
              (%arity-error)))))

  ;; (call-with-composable-continuation proc [tag])
  (#%define-values (%composable-with-tag)
    (lambda (proc tag)
      ((lambda (r) r)
       ((lambda (v)
          (if (%abort-value? v)
              (cdr v)
              ((lambda (r) r)
               (proc (lambda args
                       (%apply-captured-composable
                        v (%list->value args)))))))
        (%capture-delimited-continuation tag)))))

  (#%define-values (call-with-composable-continuation)
    (lambda (proc . rest)
      (if (null? rest)
          (%composable-with-tag proc default-continuation-prompt-tag)
          (if (null? (cdr rest))
              (%composable-with-tag proc (car rest))
              (%arity-error)))))

  ;; Escape continuations: a fresh unique prompt tag around proc; invoking the
  ;; escape closure aborts to that prompt, and once the extent has returned the
  ;; tag has no matching prompt.
  (#%define-values (call/ec)
    (lambda (proc)
      ((lambda (tag)
         (%call-with-continuation-prompt-3
          (lambda ()
            (proc (lambda args
                    (abort-current-continuation tag (%list->value args)))))
          tag
          %identity-values))
       (cons 0 0))))

  (#%define-values (call-with-escape-continuation)
    (lambda (proc) (call/ec proc)))

  ;; --------------------------------------------------------------------
  ;; Multi-value public API.

  ;; (values v ...): zero -> zero-values bundle, one -> v, multiple -> bundle.
  (#%define-values (values)
    (lambda args (%list->value args)))

  (#%define-values (call-with-values)
    (lambda (producer consumer)
      (%invoke-with-value consumer (producer))))

  ;; --------------------------------------------------------------------
  ;; Continuation mark set API.  A mark set is a distinct type-21 object whose
  ;; payload is alternating (key val ...) words ordered from innermost to
  ;; outermost frame, collected from the current continuation down to the prompt
  ;; barrier matching TAG.  It is an ordinary single value (not a values bundle).

  (#%define-values (current-continuation-marks)
    (lambda args
      (if (null? args)
          (%current-marks-bundle default-continuation-prompt-tag)
          (if (null? (cdr args))
              (%current-marks-bundle (car args))
              (%arity-error)))))

  ;; Search a mark-set bundle for KEY from inner to outer; return NONE if absent.
  (#%define-values (%mark-set-search)
    (lambda (ms key none i n)
      (if (>= i n)
          none
          (if (eq? (%mark-set-ref ms i) key)
              (%mark-set-ref ms (+ i 1))
              (%mark-set-search ms key none (+ i 2) n)))))

  (#%define-values (continuation-mark-set-first)
    (lambda (ms key . rest)
      (if (null? rest)
          (%mark-set-search ms key #f 0 (%mark-set-count ms))
          (if (null? (cdr rest))
              (%mark-set-search ms key (car rest) 0 (%mark-set-count ms))
              (%arity-error)))))

  ;; Collect all values for KEY into a Scheme list (inner to outer).
  (#%define-values (%mark-set-collect)
    (lambda (ms key i n acc)
      (if (>= i n)
          acc
          (if (eq? (%mark-set-ref ms i) key)
              (%mark-set-collect ms key (+ i 2) n
                                 (cons (%mark-set-ref ms (+ i 1)) acc))
              (%mark-set-collect ms key (+ i 2) n acc)))))

  (#%define-values (continuation-mark-set->list)
    (lambda (ms key . rest)
      (if (null? rest)
          ((lambda (acc) (%mark-set-reverse acc (quote ())))
           (%mark-set-collect ms key 0 (%mark-set-count ms) (quote ())))
          (%arity-error))))

  ;; Reverse a list built by %mark-set-collect so innermost comes first.
  (#%define-values (%mark-set-reverse)
    (lambda (xs acc)
      (if (null? xs) acc (%mark-set-reverse (cdr xs) (cons (car xs) acc))))))
