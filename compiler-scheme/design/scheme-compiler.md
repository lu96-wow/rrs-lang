# scheme 编译器设计

> ABI 见 `design/scheme-abi.md`；GC/栈/延长运行时见 `design/scheme-gc.md`；
> 后端实现见 `design/scheme-backend.md`；运行时边界见 `design/scheme-srt.md`。

## 0. 定位与约束

目标语言：**R7RS-small 变体**（Racket 风格模块/宏 + 定界延续）；不兼容 R6RS/Loko
前端或库。scheme 是独立的动态类型语言/编译器世界：

- 自己的 reader/macro/core forms/类型/值模型/对象布局/GC/continuation；
- 自己的编译流水线和 backend profile；
- 不要求 rt 编译器理解 scheme 语义，也不把 scheme 语义放进 rt 世界；
- 通过 scheme 侧 FFI/包装层调用 rt 导出的 raw 函数。

scheme 与 rt 可共享：

- 宿主侧通用基础设施：诊断、路径、scope/宏前端、构建驱动；
- 语言无关的机器层算法：汇编发射、relax、寄存器分配实现细节、链接/image；
- 公共平台 profile（RV64GC/QEMU virt）。

不共享：语义 IR、语言类型系统、对象/值 ABI、GC/continuation 语义、rt raw 类型系统。

硬约束：

- Core IR 与 ABI 不因后端实现改变；每次 ABI 修改同步 `abi/scheme.rkt`、文档、消费方与测试；
- 所有 pass 输入输出为确定性 struct/vector/bitset；不把 s-exp/tagged list 作为 pass 间格式；
- scheme 与 rt 语义 IR 不共享；机器层复用 `backend/rv64/` 或抽出的语言无关算法；
- 任何可能触发 GC 的点必须先满足 `design/scheme-gc.md` 的 safepoint 契约。

---

## 1. 前端与 Core IR

### 1.1 流水线

```text
source/file
  -> reader/frontend selector + macro/expand-program
  -> lang/scheme (binding-resolved AST, lifted lambdas)
  -> analysis (assigned/captured/boxed)
  -> lower (scheme Core IR)
  -> lower-lir (scheme LIR)
  -> optimize -> liveness
  -> pre-frame -> pre-emit (fixed-size pcode + explicit barriers/safepoints)
  -> merge scheme/srt pcode in final image order
  -> shared backend: code-only layout -> relax (scratch pvreg)
     -> pcode liveness/home allocation -> lower -> final frame facts
  -> metadata/data layout -> flat RV64 image
```

### 1.2 可变捕获（box）

closure conversion 前做 mutation/capture 分析，只对“既被赋值又被捕获”的 lexical binding
引入 heap box（`type=box`, size 16, 单 value 字段）：

```text
boxed?(bid) = assigned?(bid) && captured?(bid)
assigned?   : sc-set! 赋值过的 lexical binding id
captured?   : 出现在定义函数之外的 free-ids
owner(bid)  : 定义该 bid 的 sc-function
```

- 只对必要 binding 装箱；非捕获 mutable 参数直接写 local slot；非 mutable 捕获按值复制；
- parser 允许对任意可见 lexical binding 生成 `sc-set!`；`set!` place 使用同样记录 free-variable；
- lowering 环境项四态：

  ```text
  (local slot) / (local-box slot) / (free idx) / (free-box idx)
  ```

- boxed 参数入口：分配 box、写 init、把参数槽替换为 box 指针；闭包捕获 box 指针；
  读先取 box 再读 `+8`，写 `+8`，结果为 unspecified；
- Core IR 显式节点：

  ```text
  (sc-box-alloc init)
  (sc-box-ref box)
  (sc-box-set! box val)
  ```

- emitter 必须先完成 header/value 写入再推进 `ap`，保证半初始化对象不可见；
- 单代 GC 下无写屏障。

### 1.3 真尾调用

lowering 在函数体尾部递归标记 tailexpr（`if` 两支、`begin` 最后一项、函数体本身）；
尾位置 application 降为：

```text
(sc-tail-app callee args)
(sc-tail-direct-app fnid self args)
```

发射算法（动态尾调用）：

1. callee 与 args 求值到当前帧临时槽；
2. 读 closure/code-desc，检查 arity，取 target-frame-size/target-entry；
3. `stage = sfp + max(self-frame-size, target-frame-size)`；
4. 栈检查 `stage + (1 + argc)*8 <= slim`；不满足进入 tailcall overflow；
5. 正常路径：保留当前帧头 3 个 raw 字；参数经 staging 安全复制到当前帧参数槽；保持
   `sfp` 不变，跳到 target entry；
6. 尾调用 overflow：从 stack arena 分配新段，新段首帧 header 复制当前帧的
   `return_pc`/`return_gc_info`，`parent_offset=0`；`ur` 保留调用者位置；不再含存活帧的旧段
   直接废弃；
7. staging 只做纯值复制，期间无 safepoint。

验收：尾递归常数栈空间；不同 arity；尾调用 overflow 返回链；参数槽重叠正确。

### 1.4 对象与字面量

按 ABI 类型表补齐对象构造与基础操作：

- `char` immediate；`utf-string` 按 R7RS 支持可变字符串（`string-set!`），字面量/常量字符串
  标记 immutable 并禁止修改；常量在 init 期物化到 heap 并占 constants root 槽；不得在
  rodata 放需要重定位的堆指针字段；
- `symbol`：boot 初始化 intern 表，context 持有 symbol 表根；
- `vector`/`bytevector`/`box`/`record`：堆对象，按 type-desc/object_layout 精确扫描；
- 用户 `define-struct`：每个 struct 类型按确定性声明顺序分配 type code，记录字段全为 value；
- `equal?` 按 type-desc/kind 分派；`eqv?` 对 immediate 值/指针身份；`eq?` 指针/立即字身份。

---

## 2. scheme LIR 与优化/分配

### 2.1 LIR 形状

```text
program(entry, functions, globals, constants, modules)

function(id, nparams, free-count, nvregs, blocks)   ; nparams 含 hidden self
block(label, instrs, term)

operand ::= vreg(id) | imm(tagged raw word) | preg(name) | slot(i)
          | global(gid) | label(sym) | code-desc(fnid)
```

约定：

- `nparams` 含 closure-self（slot 0）；`call-direct`/`tailcall-direct` 的 args 以 self 为元素 0；
- lexical 参数/局部变量用可多次定义的 param vreg + `mov` 表示；
- `cons` 降为 `obj-alloc` + 两次 `store`；
- 所有 alloc/call/tailcall 指令带 per-function site id；
- 所有 vreg 默认 scheme value（tagged word）；raw size/地址通过显式 raw load/store 或
  类型标注区分，不混入 GC root。

指令：

```text
param(dst, index)                  ; slot 0=self, 1..n=user params
const(dst, word)
mov(dst, src)
local-load(dst, slot) / local-store(slot, src)
free-load(dst, self, free-index) / free-store(self, free-index, src)
box-alloc(dst, init)               ; safepoint（alloc）
box-ref(dst, box) / box-set!(box, src)
obj-alloc(dst, type, size)         ; safepoint（alloc）
load(type, dst, addr, offset)      ; type = value|ptr|raw|byte
store(type, value, addr, offset)
global-load(dst, gid) / global-store(gid, src)
prim(op, dst, args...)             ; tagged 原语
closure-alloc(dst, fnid, free...)  ; safepoint（alloc）
call(dst?, callee, args..., site)
call-direct(dst?, fnid, args..., site)
tailcall(callee, args...)
tailcall-direct(fnid, args...)
asm(asm-desc)

terminator:
  jump(target)
  branch(op, a, b, then-label, else-label)
  ret(value)
```

- `alloc`/`call`/`call-direct`/`tailcall` 带 site id；pre-frame 为每个 site 记录
  `site-info(label, kind)`，L5 后按最终 home 分配生成该 site 的 live-slot 集合；
- `tailcall*` 是 terminator；不产生返回 safepoint；
- 一个 block 恰好一个 terminator；vreg dense `0..nvregs-1`；block label 唯一。

### 2.2 统一 analyzer

`backend/scheme/analyzer.rkt` 产出统一 `inst-info(uses, defs, all-vregs, effects, clobbers,
safepoint?, alloc-size-raw?, ...)`；liveness、优化、pre-frame、pre-emit、metadata 生成只消费
这一份分析结果，不各自写 case。`prim` 的 pure/trap/read-memory 分类集中在此。

### 2.3 liveness、safepoint 与 home 分配

- vreg liveness 用块级整数 bitset fixpoint + 逐 item live 边界；
- safepoint live 集合由 `liveness.rkt` 统一定义：
  - call 返回点：`live-out - defs`（返回值在 `rv`，不占 live vreg）；
  - alloc/capture slow stub 返回后仍要读取的 source operands 显式并入 live 集合；
- pre-frame 固定 24B frame 的原始槽：参数槽 0..nparams-1、hidden `mark_map`/
  `frame_id` 槽、home 池起点；不按 LIR 干涉图预分配普通 home slot；
- pre-emit 输出固定尺寸 pcode：`phome-load/store`（4B）、逻辑短控制形式、
  `pcall*`/`psafepoint` barrier、`pframesize`（策略固定尺寸）。普通 vreg 的 home
  offset 尚未决定；
- 共享 L5 在 relaxed-pcode 上重算 liveness/干涉：
  - `pcall*`/`psafepoint` 的 live pvreg 全部强制为 slot home（不进入寄存器 root，
    不需要 per-site save-map）；
  - relax scratch 为 register-only、不可 spill；
  - 普通 pvreg 在 pcode 干涉图上二选一：register home 或在 home 池中分配/复用
    slot offset；
- L5 产出最终 frame facts（slot count、frame size、每 vreg home、每 safepoint
  live-slot 集合）；之后才生成 `live_mask`/`gc_info`/`code-desc`；
- 可分配寄存器为 scratch 去掉 emitter 保留寄存器与固定 ABI 角色；`t5` 可分配，
  无松弛专用保留寄存器；帧槽全部为 `value` class，safepoint 只通过 `live_mask`
  描述根。

### 2.4 emitter 与最终 metadata

- pre-emitter 每个 LIR op 展开为固定尺寸 pcode item；prim 模板含 tag/type/overflow
  检查；所有调用的返回延续边和 clobber barrier 由 `pcall*` 表达，所有 GC site
  由 `psafepoint` 表达（包括 overflow/helper 合成调用）；
- alloc 模板：bump `ap/lim` 快路径；失败跳 per-site slow stub（见
  `design/scheme-gc.md §7`）；
- call 模板：标准 caller 建帧/分段栈 overflow/underflow；
- tailcall 模板：staging/overflow 算法；
- 最终 metadata（L5 之后按最终 frame facts 生成）：
  - 每函数 64B `code-desc` + `param_slots` + 56B `type-desc`；
  - 每个 safepoint 独立 48B `gc_info`（live_mask_ptr/slot_count/site_kind/resume_pc）
    + `live_mask`，frame header（24B）直接携带 `return_gc_info`；不发射
    frame_layout/code-table/code-map；
- 无写屏障；所有 heap 字段写直接生成 store。

### 2.5 优化（顺序：lower -> optimize -> liveness -> pre-frame -> pre-emit -> shared backend）

新增 S4.3 LIR/编译约定：`%make-values-*` 降为 `sl-obj-alloc` + raw count/value stores；
`%current-marks-bundle` 降为 `sl-marks-bundle`（alloc safepoint，动态 size 模板内分配
type 21 mark-set）；variadic closure 的 call/tailcall/direct-call/overflow 路径检查 arity
范围并写 argc 槽，`code-desc +32/+40` 记录 arity flags/min-nparam；optimizer 跳过
variadic 目标的去虚拟化；parser 在用户模块的单值上下文（操作数/实参、if test、set!/
define RHS、main 返回）插入 `%single-value`（values bundle 命中时 trap exit 20），受信
`(scheme control)` 模块豁免；`dynamic-wind` 多值 thunk 通过受信 `%dynamic-wind` 包装。


只做确定性、高收益规则：

1. tagged fixnum 常量折叠（溢出保守不折叠）；
2. 常量分支折叠、不可达块裁剪；
3. 同块 copy/mov 传播（不跨 call/alloc/asm/可能 trap 边界）；
4. 死纯 def 删除（非 pure/trap/alloc/读写内存保留）；
5. 直接调用去虚拟化（未被 `set!` 的模块全局绑定/已知 `closure-alloc` 目标）；
6. 简单 `if` 简化（两支同值、常真/常假）。

不做 CSE/LICM/逃逸分析/跨函数内联/remat；保持 pass 小且可测。

---

## 3. 精确 GC 与栈运行时

实现职责：

- `backend/scheme/{pre-frame,pre-emit,pre-compile}.rkt`：24B frame header、
  safepoint pre-frame、固定尺寸 pcode、per-site alloc slow stub、栈 overflow/underflow、
  最终 `gc_info`/`live_mask`、栈快照捕获/恢复原语调用；
- `runtime/srt/*.srt`：精确 semispace GC、对象/continuation/snapshot 扫描、stack arena
  辅助原语；srt 与 scheme 共用 24B frame header 与固定寄存器，srt 帧不参与 GC 扫描；
- `compiler-scheme/abi/scheme.rkt`：唯一 ABI 常量来源；
- GC 算法、root 顺序、active scan、snapshot 捕获/恢复/扫描、不变量见
  `design/scheme-gc.md`；运行时入口约定见 `design/scheme-srt.md`。

---

## 4. 完整定界延续

基础 ABI 见 `design/scheme-abi.md §10`；S4 完整设计（动态状态对象、prompt barrier、
切片/composable、marks/winders、call/cc、多值）见 `design/scheme-continuation.md`；
实现拆成可测子步骤：

1. **marks/winders**：frame-indexed mark-map/frame-id 隐藏槽与 `with-continuation-mark`
   语义、`dynamic-wind` 链对象（type=winder）与可重入转移；对象字段按 GC 显式扫描。
2. **prompt/abort**：`prompt` 对象记录 `(seg, sfp)` 边界、handler、parent、marks/winders；
   abort 截断活动栈到边界并执行 winder post/pre 转移。
3. **capture/snapshot**：在 safepoint 把目标边界到当前段顶的帧切片复制为新的
   `stack-snapshot` 链（堆对象，64B 头 + 帧区，边界帧 `parent_offset=0`，链底 link=0/
   bottom）；continuation 记录 `resume-pc`/`resume_gc_info`/`top_snapshot`/`top_sfp_offset`；
   原活动栈不修改。
4. **resume/multi-shot**：每次 resume 从 arena free list/新段分配全新活动段链并复制
   snapshot 帧区，重建 link；**active 与 snapshot 不共享字节**；原 snapshot 不改、无 consumed
   状态；underflow/abort 后的 dead segment 回收进 free list；non-composable 中止当前上下文；
   composable 与当前上下文组合；escape continuation 用 fresh prompt+abort 构造。
   当前已落地（S4.1）：`%capture-continuation` / `%resume-continuation` 全栈
   capture/resume + snapshot 扫描；context 160B prompt/winders 动态根；continuation 80B
   四动态字段；typed prompt(10)/winder(13)/mark(14) 对象、显式 GC scanner 与低层构造/访问
   原语；`(scheme control)` 已迁移到 typed prompt 对象实现
   `call-with-continuation-prompt` / `abort-current-continuation`（default tag、嵌套
   prompt、跨段 abort）。S4.2 前半已落地：frame hidden `mark_map`/`frame_id` 槽
   （原始槽布局后移、call/overflow 初始化、tailcall 搬运、boot 初始化、live_mask root、
   `gc_info+32 aux_slot_base`）、frame-indexed continuation marks
   （`with-continuation-mark` tail/非 tail、`%current-mark-set-first`、`%mark-map-set`）、
   `dynamic-wind` 宏与 abort 的可重入 `%wind-step` 转移、`%continuation-winders`。
   S4.2 已落地：`%call-with-prompt` 专用 LIR/发射模板（barrier frame + prompt-boundary
   gc_info）、`%capture-delimited-continuation`、`flags.cut`/`cut_sfp_offset`、相对
   prompt/winder 克隆链与 GC cut 扫描停止；`%abort-to-prompt` 内联发射调用 srt
   `sc_stack_abort` 直接截断到匹配 barrier 并回收旧段。后续已落地：delimited
   apply/splice、composable continuation、公开 call/cc/call-with-composable-continuation/
   call/ec、root default prompt/默认 handler、可选 tag、多值 values/call-with-values
   与 mark set API；另加入 dotted/rest lambda（最多 8 个余下实参）与 variadic closure
   code-desc arity flags/min-nparam；编译器为入口合成 `sc_root_thunk`/`sc_start`，在默认
   模块初始化后以 `(scheme control)` 的 `%run-under-root-prompt` 包裹 `main`。
5. **GC 协作**：snapshot 是普通可搬堆对象，随 continuation 对象图可达；不可达后由 GC 正常
   回收；active 段链由 GC 显式入口原地扫描；多 shot 在 GC 下反复 resume 正确。

验收：call/cc、call/ec、composable continuation、multi-shot、dynamic-wind + continuation、
with-continuation-mark 传递、GC 压力下 snapshot 存活与回收。

---

## 5. 标准库与数值

- 初始范围：`(scheme base)` + 运行测试必需的 `write`/`read`/字符/列表库；
  `file/process/time/eval/load/repl` 后置；当前 `(scheme base)` 仍为 facade 占位，
  `(scheme control)` 已提供控制/多值/mark API，默认语法提供 `append`（经 `%append2`）
  与 `list` 等，未实现的 `case-lambda`/`vector`/`define-struct` 占位宏已清理；
- 核心原语保持最小：对象/算术/控制/IO；
- R7RS 子集以 scheme 源码库分层实现（类比 chibi 的分层库），默认语法模块只保留必要宏；
- 数值塔分阶段：先 fixnum + flonum + bignum，rational/complex 后置；
  算术原语按类型分派到 runtime helper；
- 字符/字符串 UTF-8 + Unicode 表数据放 rodata（不可变、无堆指针）；
- 端口/异常/参数对象字段纳入 GC root/type-desc；
- 测试以 R7RS 子集语义用例 + QEMU 结果码/内存断言覆盖。

---

## 6. scheme → rt FFI

- 消费 `rt-interface`（已有 `lang/scheme/rt-import.rkt` 解析/init 拓扑）；
- scheme 侧声明 FFI 绑定与显式转换策略（固定签名/值转换，不做隐式推断）；
- wrapper 生成：
  1. 求值 scheme 实参并按声明转成 raw 值；
  2. 保存 scheme 现场：固定角色 `ctx/ap/lim/seg/slim/sfp` 与当前段状态到
     scheme 侧 context/稳定内存（scheme 堆对象由 pin/复制策略保证 rt 可访问）；
  3. 按 `rt-abi` 准备 raw 参数槽/建 rt 帧（必要时切换 rt 栈/arena）；调用 rt `link-label`；
  4. 返回后读取 raw 结果并转回 scheme 值；恢复 scheme 现场；
  5. 模块 init 按 `rt-interface.dependencies` provider-first 调用；
- rt 不回调 scheme；wrapper 是唯一跨世界边界；GC root 保存由 scheme wrapper 负责，rt 调用期间
  不触发 scheme GC；
- 验收：rt-interface 文件往返、导出函数/global 解析、简单标量互调、模块 init 顺序、固定
  寄存器/段恢复正确。

---

## 7. 测试与文档门禁

每个阶段必须同时加：

1. 纯宿主单元测试（struct/分析/优化/分配/metadata 确定性）；
2. QEMU 垂直行为测试（正例 + 负例 trap/错误路径）；
3. 失败诊断测试（非法语法/类型/元数/越界）；
4. 文档同步：`design/scheme-abi.md`（ABI 改动）、`design/scheme-gc.md`
   （GC/根/元数据改动）、`design/scheme-compiler.md`（流水线/pass 改动）；
5. `racket compiler/tests/run.rkt` 全绿。
