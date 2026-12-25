(module (scheme base) scheme
  ;; R7RS-small base library facade.
  ;; Core syntax and primitive procedures are recognized by the scheme
  ;; frontend/parser; this module exists so user modules can require
  ;; `(scheme base)` using the normal Racket-style module protocol.  Library
  ;; procedures/macros are added incrementally in the default control/base
  ;; facade modules.
  (provide))
