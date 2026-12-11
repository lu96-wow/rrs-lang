# driver/ — expand-program

Implemented in `expand-program.rkt`:

- DFS module expansion with `unstarted -> expanding -> expanded`.
- `require` edges are discovered while expanding; macro-generated requires are
  processed at their source position.
- Macro imports are resolved from the provider interface and installed before
  the importer continues.
- Macro-cycle detection with the full module path stack.
- Deterministic expansion order; every module is expanded by the end.
- Value/type-only requires do not create a macro edge and may be expanded later.
- Aggregate each module's protocol stream into `program-expansion-protocol`.

Still planned:

- Literal `require` pre-scan if position-independent availability is needed.
- Runtime value/type graph and ordering (language consumers).
- Hand the streams to language consumers, then lower/assemble.


`analyze-program.rkt` (implemented, rt first slice):

- consumes `program-expansion`;
- recursively analyzes value/type requires;
- runs `rt` declaration and provide resolution;
- fills interface value/type exports;
- annotates binders, parses and typechecks rt modules;
- checks `layout-bind` / `bind-rt-entry` targets;
- builds runtime order and reports value/type cycles.


`image.rkt` (implemented, rt + layout first slice):

- finds the expanded layout module and `(entry …)`;
- finds `bind-rt-entry` and its checked function key;
- builds `layout-bind` requests and pinned globals;
- lowers, allocates and vasm-elaborates BIR;
- collects/measures sections, elaborates layout, resolves binds/entry, emits image.

Still missing: asm sections.



`program.rkt` (implemented, historical runtime linking policy):

- reads source files as syntax;
- links `rt.mem` + `rt`, optional `alloc`, optional `rt.boot`;
- runs `expand-program → analyze-program → compile-image`.

Verified manually with QEMU: `examples/rt/app.rt` prints `C\n`.
