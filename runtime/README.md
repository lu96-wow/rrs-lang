# runtime/ — srt runtime sources

`runtime/srt/*.srt` are **srt** sources: the scheme world's low-level runtime
layer.  Srt has its own reader policy, module identity
`(module (srt ...) srt ...)`, ABI constants, 24B scheme frame layout/emitter and
compilation bridge in `compiler-scheme/srt/`.

`rt` (`compiler/`) remains an independent raw language with its own 16B frame
ABI; srt only borrows language-neutral machine pieces (RV64 asm/image and the
generic raw typed/backend algorithm functions) one way from `compiler/` without modifying rt.

Dependency direction:

```text
compiler-scheme  ->  compiler (shared machine layer; rt language unchanged)
compiler-scheme  ->  runtime/srt/*.srt (srt sources loaded by scheme driver)
```

Scheme calls srt functions like ordinary scheme functions: same segmented
stack, same fixed registers, same 24B scheme frame header, caller-built frame,
direct jump.  There is no world/register switch or boundary-state save.  Srt
frames are simply not scanned by the scheme GC (the GC entry scans from the
explicit scheme caller frame parameters):

```text
scheme alloc slow stub
  -> 24B scheme-style caller-built frame (no hidden self, raw args at slot0..)
  -> srt-compiled runtime entry (srt 24B scheme frame layout)
  -> srt GC scans scheme frames from explicit (caller_seg, caller_sfp,
     gc_info, ctx) raw arguments; srt frames are skipped
  -> srt returns with rv = allocated raw address; scheme resumes at site label
```

Current srt modules:

- `srt/abi.srt`: zero-argument compile-time macros for scheme ABI constants
  (values mirror `compiler-scheme/abi/scheme.rkt` and `compiler/abi/raw.rkt`).
- `srt/prelude.srt`: raw memory/cast/comparison macro helpers.
- `srt/trap.srt`: fatal exit through the platform QEMU virt test finisher.
- `srt/gc.srt`: precise single-generation semispace Cheney GC compiled with
  the srt 24B scheme frame layout/emitter, plus continuation/snapshot scanners
  and stack-snapshot capture/restore helpers.
