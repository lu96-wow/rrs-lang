# RV64 backend: pre-RA layout, relaxation, and home allocation

This directory is the canonical RV64 backend implementation.  Layout and
branch relaxation run **before** register allocation, so a long-branch scratch
register is an ordinary short-lived virtual register rather than a globally
reserved physical register (`t5`).

## Own IR instead of magic s-expressions

`ir.rkt` defines a typed pre-RA machine IR.  It is intentionally not a bundle
of ordinary riscv-compiler s-expressions with magic head symbols:

```racket
(pcode  (list pblock ...) (list pfall ...))
(pblock (list label-path ...) (list pitem ...))

pitem =
  plabel | palign | ppad | pinstr
  phome-load | phome-store
  pbranch | pbranch-jal | pbranch-auipc | pjal | pjump-auipc
```

- `pvreg` is a logical register with an opaque ID namespace.
- `phome-load` / `phome-store` are value home accesses, always exactly 4 bytes:
  - register home: `addi dst, home, 0` / `addi home, src, 0`;
  - slot home: `ld dst, sfp, off` / `sd off, sfp, src` (off must fit signed
    12-bit; larger offsets are rejected with a clear diagnostic for now).
- `pframesize` is a fixed 4-byte frame-size immediate load whose key is resolved
  after home allocation; it lets frame sizes change with final spill slots
  without changing pre-RA layout.
- Control transfers are structured, not positional lists:
  - `pbranch` / `pjal`: logical short forms emitted by the backend;
  - `pbranch-jal`, `pbranch-auipc`, `pjump-auipc`: long forms produced by
    relaxation;
  - `pbranch-auipc` carries a `pvreg` scratch;
  - `pjump-auipc` carries a physical link and a base that is either the link
    itself (non-zero link) or a `pvreg` (x0 link).
- `pinstr` holds a concrete RV64 instruction/fixed-size pseudo (e.g. `li`,
  `la-pcrel`).  It may only contain physical registers.
- `pitem-size` is the single source of truth for pre-RA byte sizes.

## Pcode liveness and home allocation

`allocate.rkt` allocates storage homes rather than instruction operands:

- `phome-load` is a use of its `pvreg`; `phome-store` is a definition.
- Long-branch scratch/base `pvreg`s are item-local and **unspillable**.  They
  are colored first; spillable values that interfere with them are assigned
  slot homes under pressure.  If the unspillable subgraph itself cannot fit in
  the available registers, allocation fails with a clear diagnostic.
- `available-registers` excludes only emitter template scratch and fixed ABI
  roles.  `R-t5` is allocatable; no physical register is reserved for branch
  relaxation.
- Callers can mark `#:forced-slot` values (for example values live across a
  call or GC safepoint).  Forced-slot values are never colored, so backend
  save/restore code can be preplanned and keeps a fixed size.
- `pcode-allocation-home-map` creates the `pvreg -> home-reg | home-slot` map
  consumed by `lower-code`; a backend chooses actual frame offsets for slot
  homes from its preplanned frame layout.

`convert.rkt` lifts concrete static asm snippets (platform boot/halt/stack
helpers or legacy emitter fragments) into pcode, turning short branches into
`pbranch` and `(jal link target)` into `pjal` so pre-RA relaxation still sees
them.  Leading labels are promoted to the block head so the external layout
pass can place the block.

## Flow and data passing

```text
pcode (pre-RA, fixed-size)
  -> layout-pre-code : builds a shadow external code stream
                       (labels/align preserved, other items become explicit pad)
                       and returns:
                         layout-result(label-addresses, item-addresses)
  -> relax-code      : iterates layout + monotone branch promotion;
                       creates fresh pvregs for long-form scratch/base via
                       #:make-scratch (default: fresh integer IDs above all
                       existing pvreg IDs)
  -> analyze-pcode-liveness / allocate-pcode-homes
                       every pcode value gets a storage home (register or
                       frame slot); relaxed scratch pvregs are ordinary
                       item-local unspillable vregs colored before spillable
                       values, so pressure spills other values instead
  -> lower-code      : home-map (pvreg -> home-reg | home-slot) lowers to
                       ordinary riscv-compiler code; every item keeps exactly
                       its pre-RA byte size
  -> validate / check / encode
```

Key design points:

- `layout-result` gives direct per-block/per-item addresses, so relaxation does
  not re-count labels and items in raw segment vectors.
- `scratch-site` passed to the factory is structured data
  `(block-index item-index control)`; a backend can map it to its owning
  function/instruction without parsing labels or global indices.
- Layout is allocation-independent: any home map (register or slot) produces
  the same label addresses.  `check-layout-preserved` verifies this.
- No physical register is reserved for relaxation.  If a branch site has high
  register pressure, the allocator can spill another vreg; only the scratch
  itself must be colored to a register (it is live across the long-form
  sequence).

## Files

- `ir.rkt` — typed pre-RA IR, fixed sizes, control-level/target queries.
- `layout.rkt` — shadow-code adapter over external layout; per-item addresses.
- `relax.rkt` — pre-RA branch relaxation and logical scratch creation.
- `allocate.rkt` — pcode CFG liveness, pvreg interference, scratch-first home
  allocation, and forced-slot handling.
- `convert.rkt` — lifting of concrete static asm items into typed pcode.
- `lower.rkt` — post-RA lowering with size and layout-preservation checks.
- `main.rkt` — re-export facade.
- `rt-frame.rkt` — rt pre-frame plan: fixed per-vreg home slots and forced
  call/asm-live slot set.
- `rt-emit.rkt` — rt pre-emitter producing pcode + data/metadata from pre-RA
  LIR.
- `rt-compile.rkt` — rt pre-layout pipeline orchestration (relax → per-unit
  home allocation → lower → asm).
- `image.rkt` — pre-relaxed flat image flow (validate/layout/check/bind/encode
  without the old post-RA relax pass).

Tests:
- `compiler/tests/backend/rv64-layout-relax-test.rkt`
- `compiler/tests/backend/rv64-alloc-test.rkt`
- `compiler/tests/backend/rv64-rt-pipeline-test.rkt`

## Migration status

All three backends (rt, srt, scheme) now compile through the pre-RA
layout/relaxation/home-allocation pipeline:

- **rt**: `rt-frame.rkt`, `rt-emit.rkt`, `rt-compile.rkt`, `image.rkt`.
- **srt**: `compiler-scheme/srt/pre-frame.rkt`, `pre-emit.rkt`,
  `pre-compile.rkt`, using srt's 24B scheme frame layout.
- **scheme**: `compiler-scheme/backend/scheme/pre-frame.rkt`,
  `pre-emit.rkt`, `pre-compile.rkt`, using fixed preplanned slots for
  safepoint-live values and post-RA dynamic spill-slot sizing.

Key points of the completed migration:

- Long-branch scratch/base operands are ordinary short-lived `pvreg`s colored
  by normal pcode allocation; no physical register is reserved for relaxation,
  and `t5` is allocatable again in all allocators.
- The old post-RA relaxation pass has been replaced by the pre-RA
  `compiler/backend/rv64/relax.rkt`; the dedicated `t5` reservation in
  `target.rkt` has been removed.
- `compiler/backend/rv64/image.rkt` and `link.rkt` now use the final-form image
  flow (no relaxation stage).  All artifacts produced by rt/srt/scheme already
  contain final short/long control forms before register allocation.
- Scheme safepoints force live values into preplanned forced slots; site
  live-masks are fixed before layout.  Final per-function spill slots and frame
  sizes are computed after allocation and loaded via fixed-size `pframesize`
  pcode items, so frame-size changes cannot move code.
- Scheme and srt pcode units are merged in final image order **before**
  pre-RA layout/relaxation.  Cross-artifact branches (scheme <-> srt helpers)
  therefore resolve against exact merged label addresses and are promoted only
  as far as their real distance requires.  Unresolved truly-external targets
  still conservatively promote to the widest form and are checked by the final
  encoder.
- Flat image layout now reserves 10 MiB for each of code / rodata / data / bss
  (`0x80000000..0x82800000`); boot stack, segmented arena, runtime stack, and
  scheme semispaces were shifted above the image region accordingly.

The legacy located-LIR/register-allocation/emission files have been removed,
and the pre-RA implementation now lives directly in `compiler/backend/rv64/`
as the canonical backend; all production and test paths use it directly.
