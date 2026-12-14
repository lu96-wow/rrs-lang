# design-rebuild

`compiler-rebuild/` 的设计记录。原 `compiler/` 的规范与笔记仍在 `design/`；
这里不放旧实现文档，避免两套设计混在一起。

| 文件 | 内容 |
|---|---|
| `rt-syntax.md` | **rt 表面语法唯一真源**：reader/literal、类型、模块协议、声明、表达式、place、顺序 `let`、asm、`cond`、类型检查/语义摘要 |
| `rt-overall.md` | **rt 重建总设计（入口）**：s-exp 数据契约、typed AST→core IR→final IR→asm、控制/函数、数据/存储、liveness/RA/emit |
| `macro-frontend.md` | **宏前端边界与重构**：宏只做宏；`macro-program` 数据形状；混合 require/provide 的 space 视图机制 |
| `rt-asm.md` | **inline asm 定稿**：asm 是分析边界；in/out 复用变量 vreg；temp 新 vreg；fixed 只钉 temp；asm clique；reads/writes 由后端分析 |
| `rt-lower.md` | **rt lower v1**：typed AST / storage-plan / declarations 数据；显式 lower-state；控制流、place、call 到 core IR |
| `rt-liveness-regalloc.md` | **后端重构细化（B1–B9 已实现）**：dense id + bitset；`live-info` 块级化；`ra-problem`/`allocation`/`spill-map` 数据契约；`materialize` 纯重写 |
| `rt-core-rebuild.md` | 上一版 rt core/后端草案：单 core IR、liveness/RA、无 asm 的第一垂直片（保留作参考） |
| `module-names.md` | 模块名字设计：space 内部化、用户只写裸名字、冲突即错误、显式 `replace` 遮蔽 |
| `module-letrec.md` | 模块局部名字 letrec：环境 pass、宏前向引用、phase body、语言 consumer 的责任 |
| `rt-syntax-and-literals.md` | reader 把 `"..."` / `#\...` / `#x...` / `#(...)` 统一成 s-exp；`#%...` 是显式编译器求值形式，求值成 atom；`rt-syntax` 只放 Racket 宿主宏；`cond` 常量分支消除流水线 |
| `scheme-abi.md` | **纯 Scheme ABI 设计**：去掉 C/FFI 兼容后的固定寄存器、帧头/布局、caller 建帧栈传参、返回/尾调用、分段栈溢出/underflow、safepoint/GC、continuation/prompt |
| `scheme-gc.md` | **scheme GC 与指针判定**：Chez 分代/复制/mark-sweep、`FIXMEDIATE` + segment 表、对象 type/mask/reloc 扫描、栈 livemask 扫描；本项目精确 STW semispace copying、tag + managed heap 判定、frame layout 扫描与 forwarding |
| `rt-abi.md` | **rt ABI**：直接复用 scheme 纯 ABI 的寄存器/3 字帧头/分段栈/调用返回；rt 差异：静态直接调用、raw `(ptr τ)`/聚合、`val` value 槽、hidden sret、无编译器 safepoint、运行时 GC 按 layout 扫描 rt 帧 |
