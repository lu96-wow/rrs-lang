# asm/ — asm module consumer

Implemented:

- `model.rkt` / `parse.rkt` adapted from the historical snapshot.
- `driver/analyze-program.rkt` treats `asm` modules as a language consumer:
  - resolves imported rt procedure labels and asm labels;
  - parses labels/instructions after macro expansion;
  - exposes a `label` space in `module-interface`.
- `driver/image.rkt` converts asm modules to b-sections, includes them in
  `collect-sections`/`measure-sections`, and passes them to `emit-image`.

Current instruction subset is the historical one: `la`, `li`, `addi`, `add`,
`j`, plus labels.
