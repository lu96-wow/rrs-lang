# syntax/ — common reader and macro expander

This directory is language-neutral.

## Phase 0

`expand.rkt` knows only:

```
module begin require provide override
#%define-syntaxes begin-for-syntax
layout-bind bind-rt-entry
quote quote-syntax #%datum
```

Everything else is either a macro or opaque syntax.  In particular it does not
know `define-var`, `define-fun`, `lambda`, `let`, `region`, `label`, or `asm`.

Generic expansion:

- if a list head resolves to a macro, apply the transformer and re-expand;
- otherwise recursively expand all children;
- do not descend into `quote`, `quote-syntax`, or `#%datum`;
- splice module-top-level `begin`;
- collect `require` / `provide` / `override` / `layout-bind` / `bind-rt-entry`;
- evaluate `#%define-syntaxes` and `begin-for-syntax` at phase 1.

Output is a `module-expansion` with three streams:

```
syntax-stream     ; expanded language forms
requires          ; raw require forms, including macro-generated ones
provides          ; raw provide forms, including macro-generated ones
protocol          ; layout-bind / bind-rt-entry, including macro-generated ones
```

## Phase 1

The macro language remains Scheme-like because the phase-1 evaluator, P1
primitives, `syntax-rules`, and `syntax-case` are written against `#%app`,
`#%datum`, `lambda`, `if`, etc.  This is the boot language, not a user
language profile.

## Binder ownership

The expander introduces macro scopes only.  Local value/type binder scopes
(`lambda`, `let`, `define-var`, `label`, ...) are established by each language
consumer's declaration pass using `common/scope.rkt`.

## Known limitation

Because phase 0 does not bind local value/type identifiers,
`free-identifier=?` on local value identifiers inside a transformer is not
fully resolved.  Macro-space identity is complete.  See
`design/changes/0019-three-stream-frontend.md` §14.
