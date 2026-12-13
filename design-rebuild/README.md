# design-rebuild

`compiler-rebuild/` 的设计记录。原 `compiler/` 的规范与笔记仍在 `design/`；
这里不放旧实现文档，避免两套设计混在一起。

| 文件 | 内容 |
|---|---|
| `rt-core-rebuild.md` | rt 编译核心重建：单 core IR、liveness/RA、无 asm 的第一垂直片 |
| `module-names.md` | 模块名字设计：space 内部化、用户只写裸名字、冲突即错误、显式 `replace` 遮蔽 |
| `module-letrec.md` | 模块局部名字 letrec：环境 pass、宏前向引用、phase-1 body、语言 consumer 的责任 |
| `rt-syntax-and-literals.md` | reader 把 `"..."` / `#\...` / `#x...` / `#(...)` 统一成 s-exp；`#%...` 是显式编译器求值形式，求值成 atom；`rt-syntax` 只放 Racket 宿主宏；`cond` 常量分支消除流水线 |
