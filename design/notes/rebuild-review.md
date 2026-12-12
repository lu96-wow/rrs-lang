# 文档重建检查（history-log → design）

本文件记录新 `design/` 相对归档的 `history-log/` 的结构变化、修正与检查。旧设计已整体移到
`history-log/`，不再作为规范；新 `design/` 取代它。

评估/生成时间：2026-12-12（当前工作树，含未提交的 aggregate 实现）。

---

## 1. 结构变化

| 项 | `history-log/`（旧） | `design/`（新） |
|---|---|---|
| 文件数 | 62 | 25（含本文件） |
| `stable/` | 14 篇 | 15 篇 |
| `todo/` | 5 篇 | 5 篇 |
| `changes/` | 36 个文件 | 不保留 |
| `notes/` | 5（README + srcloc + archive 3） | 3（README + srcloc + 本文件） |
| `rejected.md` | 保留 | 保留 |

删除的是开发过程记录与历史讨论，不删除 stable 中未实现的设计。

本次整理：原 `rebuild-doc/REVIEW.md` 移入 `design/notes/rebuild-review.md`（对比记录不属于设计规范）；
`stable/00-profiles.md` 扩为 `stable/00-overview.md`，增加架构主干（五种表示、主流程、局部边界）。

---

## 2. 主要重写/修正

| 文档 | 变化 |
|---|---|
| `stable/00-overview.md` | 入口总览：架构主干（五种表示、主流程、局部边界）、`rt` / `scheme` 定位与差异、共用 ABI（帧/调用/返回/聚合/GC 接缝）及设计原因；把原 `changes/0030` 的 profile 边界与 `0031 §3`、`0034 §8` 的 ABI 取舍并入 stable |
| `stable/09-host.md` | 整篇重写：删除 `_start → rt.init → scheme.init → rt.exit` 旧启动模型；改为 layout `entry` + `bind-rt-entry` + `runtime/rt/boot.asm` + 静态段头/首帧/arena/heap |
| `stable/01-syntax.md` | `lang` 增加 `asm`；模块协议增加 `bind-rt-entry`；layout core form 增加 `entry`；补充 asm profile 边界 |
| `stable/04-control.md` | `C1` 去掉 `rt.init`；说明 `rt` 静态直接调用跳过 descriptor/arity 查找；保留聚合 sret/尾调用规则 |
| `stable/07-rt-lang.md` | 去掉 `rt.init` 示例；保留并明确 typed pointer、值聚合、place、`i-copy-at`/`i-zero`、前向字节复制 |
| `stable/08-pipeline.md` | 对齐当前 core-expr / BIR 形状：`i-call dst`、`i-brz/i-brnz`、`i-copy-at`、`i-zero`、`i-addrof/i-addr`；模块非字面量初值改为待定 |
| `stable/11-layout.md` | 纯数据版本改为 `version 2`；增加 `entry` 声明与 `layout-datum` 的 `entry` 字段 |
| `stable/12-modules.md` | 增加 `asm` profile、`bind-rt-entry`；更新 asm label / rt code entry 导入；初始化顺序改为静态 boot |
| `stable/13-backend.md` | BIR→native 表改为当前 `i-*` 指令；跳转改为 `jal/beq/bne` + call 远跳；删除已过时的 P1/P8/P10；当前实现选择重新整理 |
| `stable/14-engineering.md` | 删除 0019 时期历史目录映射、阶段迁移记录、旧路径；测试分类补 aggregate/asm-unified |
| `README.md` | `09` 描述、`12` 描述更新；`R7` 改为静态 boot；删除 `changes/` 流程与归档入口 |
| `todo/T1` | `_start` 条目改为 boot asm / `09 §2` |
| `todo/T2` | `changes/` 改为“修订 stable” |
| `todo/T3` | 启动顺序改为 boot asm / `09 §5` |
| `todo/T5` | 删除已解决的返回点、调用结果、独立 RA、标量宽度条目；只保留跳转松弛、镜像产物、描述符冻结、gp/sp/FFI、多实例 text、优化项、向量 V |
| `rejected.md` | 去掉数字 change 引用 |

---

## 3. 已执行的检查

### 3.1 旧内容/悬空引用扫描

在 `design/` 中扫描：

```text
changes/
notes/archive
rt.init
scheme.init
rt.__init
_start
`00xx` 形式的 change 引用
version 1
P7/P8/P10（旧脚手架编号）
旧目录名：compiler/rt、bir/lower-rt、common/frame.rkt 等
```

结果：无残留（`11` 里的 `#x40000000` 等十六进制常量除外）。

### 3.2 文件/链接检查

- `design/README.md` 的文档表覆盖 `stable/00`–`14`、`todo/T1`–`T5`、`notes/`（README、`srcloc-mapping.md`、`rebuild-review.md`）、`rejected.md`。
- 删除 `changes/` 后，stable/todo 中不再出现 `changes/...` 引用。
- `09-host.md` 被其他文档引用的章节已对齐：`09 §1`（镜像）、`09 §2`（入口）、`09 §5`（初始化）。

### 3.3 当前实现测试

```sh
racket compiler/tests/run.rkt -j 8
```

结果：24/24 通过。包括：

- `rt-aggregate-syntax`
- `rt-aggregate-lower`
- `asm-unified`
- `program`（端到端 + runtime 固定源文件）

---

## 4. 与当前实现对齐的设计点

以下点按当前工作树固定进 stable：

- 静态 boot：`s7/s11/s8/s10/s9` 由 `runtime/rt/boot.asm` 建立，静态段头/首帧/arena/heap 由 backend 生成。
- `bind-rt-entry`：全程序唯一、零参数 `define-fun`，为 asm 提供 `rt-entry` 别名。
- 聚合值语义：`struct`/`layout-struct`/`array` 可整体赋值、按值传参/返回；聚合槽不参与 RA。
- hidden sret：聚合返回在源级 formals 后追加隐藏指针参数；尾调用转发。
- `i-copy-at` / `i-zero`：前向逐字节复制/清零；不提供 memmove 语义。
- layout 纯数据：`version 2` + `entry`。
- BIR：`i-call` 带 `dst`；`i-jump` 用 `jal`；条件分支用 `i-brz/i-brnz`；`i-load/i-store` 带 `type`。
- 寄存器分配：live interval 图着色 + local/clobber spill；asm vreg 与 BIR 槽统一分配。
- asm profile：label chain 导出/导入、rt code entry 导入、只产生 text section。

---

## 5. 仍保留在 stable 的未实现设计

按约定，以下内容不因当前未实现而删除：

- 分段栈溢出/下溢、段分配与回收（`04 §6`、`03 §3`）
- GC、对象头、闭包、延续、prompt、Scheme 侧原语（`05`、`04 §7`、`06 §1.3`）
- scheme profile 的 parse/static/槽分类/lower（`01`、`08`）
- layout 的 `place` 选项、flags 校验、分支松弛接口（`11`）
- 多实例/内核模型（`10`、`T4`）
- 向量 V（`T5 §7`）

这些是设计规范，不是实现状态说明。

---

## 6. 二次检查（本轮）

### 6.1 已修正

- `stable/12-modules.md`：asm label 按 label chain 处理，不再把 `label` 当作 `module-symbol` 的 space/kind（实现里 `make-module-symbol` 只接受 value/type/macro）；`§4.1` 恢复为三个语言空间。
- `stable/12-modules.md`：`MO4` 恢复“用户 module”限定，补回 initial-env 例外；`MO9` 补 asm 导入例外；`§2.1` 补 `bind-rt-entry` 处理。
- `bind-rt-entry` 按**编译期标记**处理：允许宏生成；`rt.boot` 属于 runtime 固定源文件列表，不再动态链接；重复由 `analyze-program` 报错。修改 `compile-program.rkt`、`analyze-program.rkt`、新增 `runtime-files.rkt` 与 `program-test.rkt`。
- `stable/12-modules.md`：`type.kind` 列表与实现对齐（去掉不存在的 `'val`/`'bool`，补 `'lambda-ptr`）；`info-datum` 补 `addr`/`value`/`void`/`never`，修正 `(ptr …)` 示例。
- `stable/03-frames.md` / `09-host.md`：段 `flags` 统一为 code 的 `bit0 = bottom`；`09` 的 `flags = 1` 不再与 `03` 冲突。
- `stable/05-objects.md`：模块全局槽明确为有初值进 `data`、零初始化进 `bss`。
- `stable/10-multi-runtime.md`：删除已废弃的 `d.globals`，改为各 module 的 `data`/`bss`。
- `stable/07-rt-lang.md`：区分表达式级 `(asm ...)` 与独立 `asm` module；前者没有 `la`/`j`，后者见 `12 §2.3`。
- `todo/T3-host.md`：删除已移入 `11`/`12` 的旧模块/映像细节与过时 module symbol 形式；保留仍待定的映像边界；启动顺序引用改为 `T3 §3`。
- `README.md`（rebuild）：`T5` 条目去掉已解决的返回点/寄存器分配/标量宽度，补向量 V；`T3`/`MO9` 同步。
- `08 §7` 的 R 编号范围、`11` 的 profile 计数、`14` 的 asm 测试/目录引用同步。
- 完成 `regalloc ↔ asm-region` 去环：`regalloc` 只保留通用 `alloc-node`/着色/槽分配；asm 模型、`asm-nodes`、spill plan、统一分配编排全部在 `asm-region`。BIR 不再携带 `regs`/`instr-homes`/`asm-colors`/`asm-plans`；新增 `core/machine.rkt` 的 `slot-allocation`/`machine-code`/`machine-module`，backend 只消费 `machine-module`。
- 项目根 `README.md`：`T5` 的章节引用改为 `T5 §7`；`runtime/README.md`、`lib/README.md` 的旧路径与 `rt.init`/`boot.rt` 描述同步到当前 boot 路径。

### 6.2 验证

```sh
racket compiler/tests/run.rkt -j 8        # 24/24 通过
```

跨文档引用扫描无悬空 `NN §M`；`changes/`、`notes/archive`、`rt.init`、`_start`、`version 1` 在 `design/` 中无残留（本文件自身的扫描词除外）。

### 6.3 仍未对齐的实现/文档差异

- `09 §5`/`12 §8` 的非字面量模块初值仍是设计待定项，当前实现直接报错。
- `14 §6` 的 `--emit`/`--from` 已标注为目标能力；当前 `driver/cli.rkt` 只有 `-o`/`--qemu`。
