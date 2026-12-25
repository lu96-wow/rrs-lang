# 分支松弛层完成后设计审计清单

> 状态：**松弛层已实现，清单用于回归审计**。实现落点：
> `compiler/backend/rv64/relax.rkt`（固定长度 slot/Fenwick + 区间 worklist，
> align 回退 measured-layout 迭代；±2GiB 上限）、`jump.rkt`（逻辑短形式 API）、
> `target.rkt`（预留 relax scratch `t5` + `rv64-reserved-registers`）、
> `image.rkt`（validate -> relax -> layout/check/bind/encode）以及 rt/scheme
> allocator 同步排除预留 scratch。下文保留原始审计条目与本轮基线供后续核对。
>
> 背景缺陷：当前 `compiler/backend/rv64/jump.rkt` 的 `branch-form`/`jump-form`
> 直接生成固定长形式；`jump-form` 暴露并默认 `R-t0` 作为 scratch；外部
> riscv-compiler 显式选择形式、不做自动松弛。结果 emitter 被迫感知跳转范围、
> 长形式与 scratch，出现了局部 workaround。

## 0. 目标契约（后端松弛层完成后按此审计）

- emitter 只表达逻辑控制转移，不传 scratch、不选长/短形式：
  - 条件分支：逻辑 `branch(cond, rs1, rs2, target)`；
  - 无条件跳转：逻辑 `jump(target)`；
- 松弛层在编译期统一完成：
  - B-type 短分支（±4 KiB）→ `branch-jal`（±1 MiB）→
    `branch-auipc-jalr`（±2 GiB）；
  - 短 `jal x0`（±1 MiB）→ `jump-auipc-jalr`（±2 GiB）；
  - 超过 ±2 GiB 报错；
- scratch 由后端在编译期按 API/目标 profile 选择，**不得硬编码 `R-t0`**，
  不得要求 emitter 手工传入“此处 t0 已死”；
- 松弛层迭代 layout/check 直到稳定（形式只增不减），且不改变 emitter 的逻辑控制流。
- emitter 模板不得依赖任何“跳转指令会/不会 clobber 某个工作寄存器”的隐含约定；
  如果松弛层需要临时寄存器，应使用专用保留寄存器（例如未分配/未用于 emitter
  模板的 `R-t5`/`R-t6`）或等价的编译器分配机制。

## 1. 当前基线实测（供审计对比）

当前最小程序（包含完整 `scheme-control`，基础类型库 WIP）经 layout/check：

```text
code size: 693,308 bytes
layout problems: 0
branch 指令（当前全部 branch-jal）: 6496 条
  距离范围: [-47,836, 644,968]
  超出 B-type ±4 KiB: 3,806 条
  超出 branch-jal ±1 MiB: 0 条
jump 指令（当前全部 jump-auipc-jalr）: 4933 条
  距离范围: [-47,820, 685,756]
  超出 JAL ±1 MiB: 0 条
```

结论：当前总布局 **超过最短 B-type 分支范围**，但 **未超过 JAL ±1 MiB**。
不能把所有条件分支直接改成 B-type；全部无条件跳转当前可以放 `jal`，但设计上
不能依赖这个尺寸假设，必须由松弛层自动决定。

## 2. 后端接口与目标 profile 审计

### 2.1 `compiler/backend/rv64/jump.rkt`

- [ ] `branch-form` 不再直接生成固定 `branch-jal`；确认新接口产出的是逻辑/短分支，
      或由松弛层接管形式选择；
- [ ] `jump-form` 不再有 `[scratch R-t0]` 默认参数；emitter 调用不再传 scratch；
- [ ] `jump-instructions` / `branch-instructions` 的默认 scratch `R-t0` 是否保留：
      若保留为纯数值 helper，确认不会成为 emitter 的默认路径；否则改为显式必填；
- [ ] 长形式升级所需 scratch 只由松弛层传入/选择；
- [ ] 检查外部 riscv-compiler 原生长形式的操作数顺序：
      - 短条件分支是 `(beq target rs1 rs2)` 形式（目标在首位）；
      - `jal` 是 `(jal rd target)`；
      - 显式长形式是 `(branch-jal cond rs1 rs2 target)` /
        `(branch-auipc-jalr tmp cond rs1 rs2 target)` /
        `(jump-auipc-jalr link base target)`；
      确认 emitter 新封装与外部 layout/check/encode 顺序一致。

### 2.2 保留 scratch / register allocator

- [ ] 决定松弛层 scratch 寄存器集合（如 `R-t5`，必要时 `R-t6`），确认它不在
      emitter 普通 scratch `t0..t4` 中，且从可分配寄存器集合排除；
- [ ] 检查 `compiler/backend/rv64/target.rkt` 的
      `rv64-emitter-scratch-registers` 与 allocator 的 `available-registers`
      （`compiler/backend/rt/regalloc.rkt`、
      `compiler-scheme/backend/scheme/regalloc.rkt`）同步；
- [ ] 检查 `compiler/backend/rv64/materialize.rkt` 中使用
      `rv64-emitter-scratch-registers` 的 inline asm scratch 选择逻辑，避免选中松弛
      scratch；
- [ ] 检查现有测试对可用寄存器数量/集合的断言：
      `compiler/tests/backend/rt-regalloc-assign-test.rkt`、
      `compiler/tests/backend/rt-backend-foundation-test.rkt`、
      `compiler-scheme/tests/abi/abi-test.rkt`；
- [ ] 检查 `compiler-scheme/srt/emit.rkt` / `compiler/backend/rt/emit.rkt` /
      `compiler-scheme/backend/scheme/emit.rkt` 的模板没有使用保留给松弛层的
      寄存器。

### 2.3 图像 flow 与链接/重定位

- [ ] `compiler/backend/rv64/image.rkt` 的 `flow-stages` 当前：
      `flatten -> lower-code -> validate -> layout -> check -> bind-labels -> encode`；
      确认松弛层插入位置与多轮 layout/check 的集成方式；
- [ ] `compiler-scheme/backend/rv64/image.rkt` facade 是否自动获得共享松弛层；
- [ ] `compiler/backend/rv64/artifact.rkt` 的 `collect-code-relocs` 当前只识别
      `la-pcrel`、`branch-jal`、`jump-auipc-jalr`、`la-pcrel-li-add`：
      如果 emitter 开始产出短 `beq`/`jal` 符号形式，确认 raw artifact/link 层是否
      需要为短控制转移收集 code relocation，或确认松弛/布局在 reloc 之前完成；
- [ ] `compiler/backend/rv64/link.rkt`、`compiler/tests/link/rt-link-test.rkt`
      中基于 `branch-jal` 的 relocation/重定位测试更新；
- [ ] `compiler-scheme/srt/compile.rkt` 合并 srt asm 与 scheme asm 的标签/顺序：
      确认 srt asm 中的逻辑跳转也参与统一松弛，不因分模块/合并顺序形成未松弛边界。

## 3. `compiler-scheme/backend/scheme/emit.rkt` 审计点

当前文件约 48 处 `jump-form`、95 处 `branch-form`。审计时用：

```sh
grep -n "jump-form\|branch-form" compiler-scheme/backend/scheme/emit.rkt
```

逐项确认新 API 后：

### 3.1 临时 workaround / 显式 scratch 必须清理

- [ ] `emit-alloc-dyn!`（约 392–513 行）：
  - fill loop 在约 482 行目前使用 `(branch-form 'bne R-t4 R-zero fill-loop-l)`；
    这是为了避开 `jump-form` 默认 `R-t0` clobber 的局部改法，**不是设计依据**；
  - 新后端 API 下确认循环回边可以由逻辑分支自然表达，删除任何“绕开 jump-form”的
    注释/理由；
  - 约 513 行 `(jump-form init-l R-t4)`：去掉显式 scratch，由松弛层负责；
  - 重查 slow stub 中 `R-t0/R-t1/R-t2/R-t3/R-t4` 的生命周期与新 API 是否仍成立。
- [ ] `emit-allocation!`（约 390 行）：`(jump-form init-l R-t4)` 去掉显式 scratch；
- [ ] `emit-current-marks-bundle!`（约 888 行）：`(jump-form init-l R-t4)` 去掉显式
      scratch；
- [ ] `emit-dynamic-tailcall!` 约 1952 行、`emit-direct-tailcall!` 约 2059 行：
      `(jump-form write-l R-t4)` 去掉显式 scratch；
- [ ] direct tailcall 约 2089 行：`(jump-form target-entry R-t4)` 去掉显式 scratch；
- [ ] 全文是否有其他“因为 jump-form 默认 t0 / 长跳转”而故意改用 `branch-form`、
      额外保存 t0、限制函数大小或拆分模板的逻辑，全部恢复为逻辑设计。

### 3.2 按模板审计（全部改成新逻辑控制转移后检查）

- [ ] `emit-check-fixnum!` / `emit-check-char!` / `emit-check-mutable!` /
      `emit-check-object-type!`：trap-type 分支距离可能跨整个 code，确认由松弛层
      自动升级，不在模板中假设短分支可达；
- [ ] `emit-tag-predicate!` / `emit-object-type-predicate!`：验证分支和布尔汇合；
- [ ] `emit-raise-seg-used!`、`emit-store-argc-slot!`；
- [ ] `emit-current-mark-set-first!`、`emit-marks-scan!`、
      `emit-current-marks-bundle!`：循环/跨段/barrier 分支；确认没有依赖 jump
      scratch clobber 或固定长形式；
- [ ] `emit-prim!` 中所有 trap/bounds/value 标签分支：
  - 算术溢出 `trap-overflow`；
  - `%type-error` / `%arity-error` / `trap-no-prompt` / `trap-result-arity`；
  - char/string/vector/bytevector/hash 的类型、边界、immutable 检查；
  - `%single-value` / values / mark-set 检查；
  这些很多跳到文件后部的 trap 标签（远距离），应由松弛层处理，不能改回手工
  branch-jal 或保留 scratch 工作区。
- [ ] 动态调用 `emit-dynamic-call!` / 直接调用 `emit-direct-call!`：arity 检查、
  `ok-l`、`overflow-helper` 跳转；
- [ ] 提示/abort/capture/apply/resume：
  - `emit-call-with-prompt!`；
  - `emit-capture!` / `emit-capture-delimited!`；
  - `emit-abort-to-prompt!`；
  - `emit-apply-continuation!`；
  - `emit-resume!`；
  检查 no-prompt/trap 及返回目标跳转；
- [ ] 尾调用：`emit-dynamic-tailcall!` / `emit-direct-tailcall!` 中
  `trap-arity`、`overflow-helper`、`write-l`、`target-entry`；
- [ ] 指令/终止符发射：`emit-instr!` 中的 `sl-jump`、`sl-branch`、`sl-ret`
  underflow 分支；
- [ ] boot/finish/trap/overflow/underflow inline items（文件末尾）：
  `jump-form` 到 `start-fn`、`halt-label`、`overflow-ok-l`、`underflow-bottom-l`
  等；确认全部走统一松弛，不保留手工 auipc scratch 或 `R-t4`/`R-t0` 约定。

### 3.3 语义检查

- [ ] 所有循环回边（marks scan、dynamic alloc fill、GC 模板等）可保持短 B-type；
- [ ] 所有跨整个 code 的 trap/helper 边自动升级；
- [ ] 没有 emitter 代码读取/依赖 `jump-form` 的 scratch 被写入的值（包括“反正在
      done 标签后不用 t0”这类隐含假设）；
- [ ] 所有显式寄存器值在逻辑跳转前后保持不变，除非松弛层使用专用预留 scratch。

## 4. `compiler-scheme/srt/emit.rkt` 审计点

当前约 15 处 `jump-form`、10 处 `branch-form`：

- [ ] 循环模板（当前约 338/344、358/362 行附近）：短循环回边；
- [ ] 动态/直接调用与 tailcall（约 648–745、878–926 行）：arity/overflow/callee；
- [ ] 分支终止符（约 984–996 行）：`term-jump`、`term-branch`、false label；
- [ ] underflow/boot/exit（约 1038 行及末尾）：检查 overflow/underflow helper、
      exit/halt 标签跨 srt+scheme 合并后 code 的距离，确认松弛层能跨合并后的
      asm label 工作；
- [ ] 删除任何依赖 `jump-form` 默认 `R-t0` 的隐含逻辑；
- [ ] srt 自身的 runtime stack 预算/帧布局不应受跳转形式影响，确认无副作用。

## 5. `compiler/backend/rt/emit.rkt` 审计点

当前约 19 处 `jump-form`、10 处 `branch-form`：

- [ ] 与第 4 节相同的循环、调用/tailcall、分支终止符、underflow、boot/trap/halt
      模板；
- [ ] RT 与 scheme 共享 `compiler/backend/rv64/jump.rkt` / target scratch 配置，
      确认 RT emitter 也不依赖默认 t0 scratch；
- [ ] `rt_boot` / `rt_bss_zero_loop` / `entry-sym` / `halt-label` 等跨段/跨代码跳转
      在松弛层下验证；
- [ ] RT 的寄存器分配器（`compiler/backend/rt/regalloc.rkt`）同步排除松弛保留
      scratch。

## 6. 测试审计 / 需更新和新增的测试

### 6.1 现有测试更新

- [ ] `compiler/tests/backend/rt-riscv-backend-integration-test.rkt`
  - 当前约 137–142 行断言 `branch-form -> branch-jal`、
    `jump-form -> jump-auipc-jalr`、`jump-form'(target) R-zero` 报错；
  - 改为新逻辑 API 断言（短形式/无 scratch）；
  - `branch-instructions`/`jump-instructions` 数值 helper 测试同步。
- [ ] `compiler/tests/link/rt-link-test.rkt`
  - 当前约 80–83 行检查 `branch-jal` target code relocation；
  - 若短分支/短跳转成为 emitter 输出形式，更新/新增对应 relocation 覆盖。
- [ ] `compiler/tests/backend/rt-regalloc-assign-test.rkt`
  - 当前断言 `available-registers` 长度为 19；若新增保留松弛 scratch，更新数量与
    成员检查。
- [ ] `compiler/tests/backend/rt-backend-foundation-test.rkt`、
      `compiler-scheme/tests/abi/abi-test.rkt` 中对 scratch 集合的断言同步。
- [ ] 其他检查 asm item/label/instruction 形态的测试执行全量回归（scheme/rt/srt）。

### 6.2 新增测试

- [ ] 短条件分支在 ±4 KiB 内保持 4B；超出时升级为 `branch-jal`（8B）；
- [ ] `branch-jal` 超 ±1 MiB 时升级为 `branch-auipc-jalr`（12B，±2 GiB）；
- [ ] 短 `jal` 超 ±1 MiB 时升级为 `jump-auipc-jalr`（8B，±2 GiB）；
- [ ] 超 ±2 GiB 明确报错，不静默截断；
- [ ] 多轮提升/迭代收敛后所有 label 偏移、metadata/site label、source map 仍正确；
- [ ] 松弛 scratch 与 emitter 模板/allocator 不冲突：构造 jump 点处原 `R-t0` 及
      其他工作寄存器 live 的用例，验证长形式升级后结果仍正确（回归本次
      fill loop/t0 clobber 类型 bug）；
- [ ] B-type 升级不改变分支条件语义（包括反向条件分支 + jal 的符号/范围）；
- [ ] 跨模块/srt+scheme 合并 asm 后的松弛测试；
- [ ] 检查 code section 容量与 ±2 GiB 误差路径。

## 7. 文档 / 注释审计

- [ ] `compiler/backend/rv64/jump.rkt` 顶部注释“固定 long forms”更新为松弛层
      契约；
- [ ] `compiler-scheme/README.md` 约 57–58 行“长跳转展开”描述更新；
- [ ] `compiler-scheme/design/scheme-compiler.md`、`scheme-backend.md`、
      `scheme-srt.md` 中如提及跳转/scratch/固定长形式，补充/修正；
- [ ] `compiler-scheme/backend/scheme/emit.rkt` 中关于 `jump-form` scratch、
      `branch-form` 规避、长跳转假设的注释全部清理；
- [ ] `compiler-scheme/srt/emit.rkt` / `compiler/backend/rt/emit.rkt` 同类注释清理。

## 8. 本分支已做但需在 POST-RELAX 重新评估的临时改动

- [ ] `compiler-scheme/backend/scheme/emit.rkt`：
  - 新增 `emit-alloc-dyn!`（约 392–513 行）及 fill-loop 的 `branch-form` 改动；
  - 该 fill-loop 改动最初用于规避 `jump-form` 默认 `R-t0` clobber，后端松弛层
    完成后按新 API 重写/确认，不需要保留“绕开 jump-form”的痕迹；
- [ ] `compiler/backend/rv64/target.rkt` 约 91–97 行：
  - 为容纳基础类型库临时把 section map 扩大为 code 832 KiB / rodata 128 KiB /
    data 32 KiB / bss 32 KiB；
  - 松弛层引入短形式后 code size 会变化，重新评估该 section map 是否仍合理、
    是否应恢复/重新平衡，以及是否与共享 rt/scheme target 规划一致；
- [ ] 当前基础类型 WIP 增加了 `scheme-control` 代码量（影响上述 code size 基线）；
      这不是跳转设计决策，但审计/回归时需用新布局重新测量。

## 9. 审计完成判定

全部完成后应满足：

1. emitter 中不再出现显式 jump scratch 参数或 `t0` 被跳转覆盖的规避逻辑；
2. 所有控制转移由统一逻辑 API + 松弛层处理，最大 ±2 GiB，超限报错；
3. 短/中/长三级形式只在后端松弛层出现；
4. 保留 scratch 与 emit/allocator 隔离，有专门回归测试；
5. rt/srt/scheme 三个 emitter 与 link/image flow 一致；
6. 现有测试更新通过，新增松弛/越界/scratch 冲突测试通过；
7. 相关文档与注释不再声称“必须手工选择长跳转/默认 t0 scratch”。
