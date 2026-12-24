# scheme 编译器后续设计（S1-S6）

> 状态：设计基线；S0、S1.1（box 可变捕获）、S1.2（真尾调用）、S2（scheme LIR/
> 优化/liveness/regalloc/assign/emit + safepoint 表）与 S3（精确 semispace GC
> v1）已实现（见 `design/scheme-backend.md`）。GC metadata v2 设计已定稿于
> `design/scheme-gc.md`：24B frame header 直接携带 `return_gc_info`、每帧 O(1)
> metadata 访问、移除 GC 热路径 PC 查找；代码待按迁移清单更新。
> ABI 见 `design/scheme-abi.md`，GC 见 `design/scheme-gc.md`，
> 模块/宏协议见 `design/module-syntax.md`。

## 0. 总体路线

```text
S0 已完成：Core IR 表达式树 -> 帧槽 emitter；tagged 值/closure/动态调用/分段栈/多模块
S1 语言核心完备：可变捕获 box、letrec/命名 let、真尾调用、对象/字面量扩展
S2 scheme LIR：显式块/指令/analyzer/liveness/regalloc/assign/emit + 小型优化
S3 精确 GC：safepoint + code-map live mask + semispace Cheney + 栈/段/全局 roots
S4 控制：prompt/abort/capture/resume/marks/winders + multi-shot continuation
S5 库与数值：R7RS 子集、字符串/符号/向量/字节向量、数值塔、端口
S6 FFI：消费 rt-interface，生成 scheme→rt wrapper 与 init 依赖调用
```

硬约束：

- Core IR 与 ABI 不因后端实现改变；每次 ABI 修改同步 `abi/scheme.rkt`、文档、消费方与测试；
- 所有 pass 输入输出为确定性 struct/vector/bitset；不把 s-exp/tagged list 作为 pass 间格式；
- scheme 与 rt 语义 IR 不共享；机器层复用 `backend/rv64/` 或抽出的语言无关算法；
- 任何可能触发 GC 的点必须先满足 `design/scheme-gc.md` 的 safepoint 契约。

---

## 1. S1：可变捕获与真尾调用

### 1.1 捕获变量 mutation（box cell）

问题：闭包捕获按值复制，`letrec` 展开为 `let + set!`，递归函数引用的变量在
闭包创建时仍是 `#f`；父函数对参数的 `set!` 也不会反映到已创建的闭包。

方案：在 closure conversion 前做 **mutation/capture 分析**，只对“既被赋值又被
捕获”的 lexical binding 引入 heap box（`type = box`, size 16, 字段 `value` 单槽）：

```text
boxed?(bid) = assigned?(bid) && captured?(bid)

assigned?(bid)    : sc-set! 赋值过的 lexical binding id
captured?(bid)    : 出现在其定义函数之外的函数 free-ids / closure free-ids 中
owner(bid)        : 定义该 bid 的 sc-function（param-ids 包含 bid）
```

只对必要 binding 装箱；非捕获的 mutable 参数仍直接写 local slot，非 mutable 捕获
仍直接复制值。实现步骤：

1. parser 删除 “set! of captured/non-parameter binding” 限制，任何可见 lexical
   binding 都生成 `sc-set! bid`；`set!` 的 place 使用同样调用 free-variable
   记录（只写不读的捕获变量也必须进入 free-ids）。
2. 新增 `backend/scheme/analysis.rkt`：遍历 `sc-program` 计算 `assigned?`、
   `captured?`、`boxed?` 集合（按唯一 binding id）。
3. lowering 的环境项从 `(local slot) / (free idx)` 扩展为四态：

   ```text
   (local slot)       ; 直接值
   (local-box slot)   ; slot 存 box 指针
   (free idx)         ; closure free 槽直接值
   (free-box idx)     ; closure free 槽存 box 指针
   ```

   - boxed 参数入口：原 param slot 收到值后，分配 box，把值写入 box，
     该 slot 改为保存 box 指针（入口只有一次分配，不跨 safepoint 保持半初始化对象）。
   - 捕获创建 closure 时，boxed binding 捕获的是 box 指针，不是当前值。
   - 读取 boxed：先取 box 指针，再读 `+8` 字段；写入：写 `+8`，表达式结果为
     unspecified。
4. Core IR 增加显式 box 节点（或对象 load/store 节点），不使用“隐式 magic slot”：

   ```text
   (sc-box-alloc init)       ; 分配 box 并用 init 初始化 value 字段
   (sc-box-ref box)          ; box 表达式 -> value
   (sc-box-set! box val)     ; 写 value，返回 unspecified
   ```

   `init` 在构造时求值；emitter 必须完成 header/value 写入后才推进 `ap`，
   保证半初始化对象不可见。boxed 参数入口的装箱用 `sc-set-local!` 把
   参数槽内容替换为 box 指针。

   暂不做 write barrier：S3 为 stop-and-copy 全量扫描，无增量/分代屏障。
5. 验证：`letrec`、命名 `let`、互递归、父子共享计数器、闭包捕获后父函数继续
   `set!`、闭包修改被父函数随后读到；均进入 QEMU 测试。

### 1.2 真尾调用（ABI §8.3）

Core IR 增加尾位置标记：lowering 在函数体尾部递归标记 tailexpr（`if` 两支、
`begin` 最后一项、函数体本身）；尾位置的 application 降为：

```text
(sc-tail-app callee args)          ; 动态 closure 尾调用
(sc-tail-direct-app fnid self args) ; 内部合成函数尾调用（如需要）
```

非尾位置仍是普通 `sc-app`。目标函数若在尾位置调用自身/顶层函数，必须走尾调用
路径；不能先普通调用再 return，否则深度尾递归必爆栈。

发射算法（动态尾调用）：

1. 把 callee 与 args 求值到当前帧临时槽（与普通调用相同）。
2. 读 closure/code-desc，检查 arity、取 target-frame-size、target-entry；
   target-frame-size 是运行时值。
3. 计算 staging 基址：`stage = sfp + max(self-frame-size, target-frame-size)`
   （`max` 需要 compare/select）。
4. 栈检查 `stage + (1 + argc)*8 <= slim`（staging 同时放 closure-self 与
   args）；不满足进入 tailcall overflow 路径。
5. 正常路径：
   - 保留当前帧头三个 raw 字：`return_pc`、`parent_offset`、`return_gc_info`；
   - 把 closure-self/args 从当前临时槽写到 `stage` 的 staging 槽；
   - 再从 staging 写到当前帧参数槽 `sfp + 24 + 8*i`（处理任意源/目标重叠）；
   - 保持 `sfp` 不变，跳到 target entry（不新建帧、不读/写返回地址）。
6. 尾调用 overflow 路径（按 `design/scheme-abi.md` §8.4/§8.5 语义）：
   - 申请新段 `S'`，设置 `S'` 的 link/ur 记录为 **当前帧的调用者**：
     `ur.ret-addr = 当前帧.return_pc`、`ur.parent-sfp = 当前帧.parent_offset`
     （若当前帧是段首帧则继承当前段的 ur 记录，见 rt 实现同构逻辑）；
   - 新段目标帧 header 的 `return_pc`/`return_gc_info` 复制当前帧 header，
     `parent_offset = 0`；
   - 在 `S'` 首帧建目标帧并复制参数，`seg/slim/sfp` 切到 `S'`，跳到 target entry；
   - 目标返回时直接 underflow 回当前帧的调用者，不经过已丢弃的当前帧。
7. staging 区域不保存 GC root；staging 仅用于纯值复制，期间无 safepoint，
   复制完成前不会触发 GC。safepoint 的 live 值仍必须满足 S3 的槽位契约。

验收：

- 尾递归 1,000,000 次常数栈空间（不新分配段或段数不增长）；
- 尾调用不同 arity（target-frame-size 大于/小于 self-frame-size）参数正确；
- 尾调用触发 segment overflow 后返回链正确（多层尾调用后回到初始调用者）；
- 参数槽重叠（源临时槽与目标参数槽交错）正确。

### 1.3 语言字面量/对象扩展（S1 可选批次）

按 ABI 类型表补齐最小对象与打印无关的测试面：

- `char` 直接 immediate；`quote` 字符；
- `utf-string` / `utf-string-zero` immutable 常量：第一版按 `design/scheme-gc.md §7.4`
  在 init 期物化到 heap，并在 constants root 表占 value 槽；若后续改为 rodata
  静态对象（无堆指针字段，immutable、不搬移），必须先在 ctx 登记静态对象区间，
  让 `copy_or_forward` 识别 tag000 指向静态对象的合法地址，再更新常量根；
- `symbol`：boot 初始化 intern 表；interned symbol 放堆，context 持有 symbol 表根；
- `vector`/`bytevector`/`box`：堆对象；`vector-ref/set!`、`bytevector-*`；
- 用户 `define-struct`：每个 struct 类型按确定性声明顺序分配 type code
  (`abi-builtin-type-max` 之后)，发射独立 `type-desc`，record 字段全部 value 槽；
- `equal?` 深比较按 type-desc/kind 分派；`eqv?` 对 fixnum/char/immediate/指针
  身份；`eq?` 指针/立即字身份。

字面量常量池规则：任何含堆指针的常量必须在 data/bss 的常量根表中占一个 value
槽并在 init 期物化，GC 扫描常量根表；不得在 rodata 放需要重定位的堆指针字段。

---

## 2. S2：scheme LIR 与优化/分配

### 2.1 目标

S0 emitter 用表达式树 + 帧槽临时量，正确但慢；S2 引入机器级 LIR，使：

- 精确 liveness 直接生成 S3 safepoint live set（gc_info.live_mask）；
- 寄存器分配/优化有单一分析源；
- emitter 只消费 located LIR；Core IR 与前端不变。

### 2.2 LIR 形状

```text
program(entry, functions, globals, constants, modules)

function(id, nparams, free-count, nvregs, blocks)   ; nparams 含 hidden self
block(label, instrs, term)

operand ::= vreg(id) | imm(tagged raw word) | preg(name) | slot(i)
          | global(gid) | label(sym) | code-desc(fnid)
```

实现约定：`nparams` 是含 closure-self（slot 0）的总参槽数；
`call-direct`/`tailcall-direct` 的 args vector 以 self 为元素 0；lexical
参数/局部变量用可多次定义的 param vreg + `mov` 表示；`local-load/store`
保留给固定帧槽访问；`cons` 在 lowering 降为 `obj-alloc` + 两次 `store`；
所有 alloc/call/tailcall 指令带 per-function site id。

指令（少而明确）：

```text
param(dst, index)                  ; slot 0=self, 1..n=user params
const(dst, word)                   ; 已编码 scheme 值字
mov(dst, src)
local-load(dst, slot) / local-store(slot, src)
free-load(dst, self, free-index) / free-store(self, free-index, src) ; closure free 槽
box-alloc(dst, init)               ; safepoint（alloc）
box-ref(dst, box) / box-set!(box, src)
obj-alloc(dst, type, size)         ; safepoint（alloc）；size 为 imm 或 vreg(raw)
load(type, dst, addr, offset)      ; type = value|ptr|raw|按宽度的 byte 访问
store(type, value, addr, offset)
global-load(dst, gid) / global-store(gid, src)
prim(op, dst, args...)             ; tagged 原语（算术/比较/car/cdr/...）
closure-alloc(dst, fnid, free...)  ; safepoint（alloc）
call(dst?, callee, args..., site)  ; 动态调用，site 关联 safepoint
call-direct(dst?, fnid, args..., site)
tailcall(callee, args...)          ; 动态尾调用
tailcall-direct(fnid, args...)
asm(asm-desc)                      ; 复用 rd inline asm 分析形状（如需要）

terminator:
  jump(target)
  branch(op, a, b, then-label, else-label)
  ret(value)
```

约定：

- 所有 vreg 都是 scheme value（tagged word），除非 `obj-alloc` 的 raw size 或
  显式 raw load/store 的地址 vreg（用类型标注/独立 operand 类区分，不混入 GC root）；
- `alloc`/`call`/`call-direct`/`tailcall` 带 `site` id；每个 site 在 assign 后
  记录 site-info（label、live value 槽集合、register save-map、kind）；
  每个 safepoint 生成 `gc_info`，frame header 直接携带 `return_gc_info`，GC 不再
  按 PC 查 code-map/code-table；
- `tailcall*` 是 terminator；不产生返回 safepoint；
- 一个 block 恰好一个 terminator；vreg dense `0..nvregs-1`；block label 唯一。

### 2.3 统一 analyzer

新增 `backend/scheme/analyzer.rkt`：`analyze-instr`/`analyze-term` 产出与 rt 同形
`inst-info(uses, defs, all-vregs, effects, clobbers, safepoint?, alloc-size-raw?, ...)`。
liveness、优化、干涉图、assign、gc_info/live_mask 生成只消费这一份分析结果，不各自写 case。
`prim` 的纯/可能 trap 分类集中在此（算术溢出检查是 trap effect，不阻止死代码
删除仅在结果未被使用且无副作用时；trap 语义按语言策略检查）。

说明：S2 先由 scheme 自己维护 LIR/analyzer/assign 接口；机器层通用位集不动点、
干涉图/Chaitin 选择、slot coloring、caller-save 槽划分按 `design/rt-backend.md`
的同一算法实现，后续可把纯算法抽到共享机器层，不共享语言语义 IR。

### 2.4 liveness 与分配

- vreg liveness 使用块级整数 bitset fixpoint + 逐指令 live-in/out；
- 干涉图规则与 rt 一致：def × (live-out ∪ defs)、call/asm barrier；
- **safepoint 约束**：任何在 `call/call-direct/alloc` 之后仍存的 vreg，不能只以
  寄存器 home 存活到 safepoint 之后；assign 对每个 safepoint 计算
  `live = live-out - defs`：
  - 永久 slot-home 的 vreg 直接在其 slot（class=value）中；
  - register-home 的 vreg 分配该 site 的 save 槽，emitter 在进入 safepoint
    慢路径前保存、恢复后重载；
  - live 槽集合 = 永久 value 槽 ∪ 本 site save 槽；写入 site 的 live_mask，
    v2 写入 `gc_info.live_mask`（由 frame header 的 `return_gc_info` 直接取得）；
- 普通寄存器可分配集合沿用 scheme ABI：全部 scratch 去掉 emitter 保留寄存器
  （`rv64-emitter-scratch-registers`）；固定角色 `rv/ctx/seg/slim/lim/ap/sfp`
  永不分配；
- 帧槽布局先全部 `value` class（参数槽 0..nparams-1 固定，其后 spill 槽、
  safepoint save 槽、staging 槽），保证 frame-layout class 窗口连续；若后续引入
  raw 槽，assign 按 class 分区连续布局并更新 `frame-desc` 窗口。

### 2.5 emitter

- 只消费 located LIR（无 vreg）；
- 每条 LIR op 一个明确 RV64 模板；prim 模板含 tag/type/overflow 检查；
- alloc 模板：fast path bump `ap/lim`；失败跳 per-site slow stub（见 GC 文档）；
- call 模板：标准 caller 建帧/分段栈 overflow/underflow；
- tailcall 模板：S1 staging/overflow 算法；
- metadata（已实现 v2）：
  - 每函数 64B code-desc + 112B frame-layout + param_slots + 56B type-desc；
  - 每个 safepoint 独立 48B `gc_info` + `live_mask`，frame header（24B）直接
    携带 `return_gc_info`；不发射 GC 依赖的 code-table/code-map。

### 2.6 小型优化（pass 顺序：lower -> optimize -> liveness -> regalloc -> assign -> emit）

只做确定性、高收益规则：

1. tagged fixnum 常量折叠（算术/比较，溢出保守不折叠）；
2. 常量分支折叠、不可达块裁剪；
3. 同块 copy/mov 传播（不跨 call/alloc/asm/可能 trap 边界）；
4. 死纯 def 删除（非 pure/trap/alloc/读写内存保留）；
5. 直接调用去虚拟化（仅对未被 `set!` 的模块全局绑定函数 closure / 直接
   `closure-alloc` 已知目标，转为 `call-direct`）；
6. 简单 `if` 简化（两支同值、常真/常假）。

不做 CSE/LICM/逃逸分析/跨函数内联/remat；保持 pass 小且可测。

### 2.7 验收（当前已实现）

- `tests/backend/scheme-lir-test.rkt`：analyzer、liveness、regalloc、spill、
  safepoint site table/save-map、优化规则正反例、pipeline 确定性、gc_info/live_mask
  metadata；
- QEMU：S0/S1 全部行为测试经 LIR 路径回归通过，另加高寄存器压力
  spill/caller-save 测试；
- 优化已实现：fixnum 常量折叠（溢出不折叠）、常量分支+不可达裁剪、
  同块 const/mov 传播、closure-alloc->call-direct 去虚拟化、死纯 def 删除；
  两支同值的 if 简化留待后续。

---

## 3. S3 精确 GC（v2 已实现）

已落地（v2）：semispace A/B + ctx/root 表；24B frame header 直接携带
`return_gc_info` → `gc_info` → `live_mask`/`frame_layout`，无 PC 查表；
alloc slow-stub 24B helper frame + 48B gc_info/live_mask；Cheney copy +
type-desc 扫描；活动段链/跨段 ur 回溯、globals/constants/extra-roots/context 根；
alloc slow path 按普通 scheme 直调构造 24B scheme frame（无 hidden self，
调用链 budget 由 srt 编译桥的 located program 计算，栈不足可 overflow 新段）调
`runtime/srt/gc.srt` 实现并由 srt 编译桥用 srt 自有 24B scheme 帧布局/emitter 编译的
`sc_gc_alloc_raw`；runtime 帧不被 GC 扫描；fatal 出口区分 alloc-exhausted(16)/heap-corrupt(17)/
invalid-tag(18)。
`tests/backend/scheme-gc-test.rkt` 通过 `current-scheme-semispace-bytes` 强制
小半空间覆盖 pair 链/closure+box/全局/分段栈/高压力与分配耗尽负例。

v2 设计见 `design/scheme-gc.md`：24B frame header 直接携带
`return_gc_info`，`gc_info`/`live_mask`/112B frame_layout、56B type_desc +
object_layout，GC 热路径每帧 O(1) metadata 访问，不做 PC 查找；S4 冻结段协作
（同一 24B 帧头/gc_info 扫描规则）留给下一阶段。

---

## 4. S4 完整定界延续

语义/对象字段按 `design/scheme-abi.md` §10；实现拆成可测子步骤：

1. **marks/winders**：`with-continuation-mark` / `dynamic-wind` 链对象
   (`type=mark/winder`) 插入 Core IR/runtime；对象字段按 GC 窗口扫描。
2. **prompt/abort**：`prompt` 对象记录 `(seg, sfp)` 边界、handler、parent、
   marks/winders；abort 截断活动段到边界并执行 winder post/pre 转移。
3. **capture/freeze**：把 prompt 边界到当前段顶的帧切片复制为冻结段
   （段对象 `flags.frozen`，`owner=continuation`），不从段中间撕开帧；
   continuation 记录 `resume-pc`、`resume_gc_info`、top-off、prompt 边界、
   marks/winders；冻结段帧保留各自 24B header（含 `return_gc_info`）。
4. **resume/multi-shot**：frozen 段只读；每次 resume 从最老到最新复制回活动栈
   并按目标边界 re-link；non-composable 中止当前上下文；composable 与当前上下文
   组合；escape continuation 用 fresh prompt+abort 构造。
5. **GC 协作**：冻结段在 immobile arena 不搬移；活动段链是根；continuation/
   prompt/owner 字段作为 GC 指针保持冻结段存活；不可达冻结段 mark/sweep 回收。

验收：call/cc、call/ec、composable continuation、multi-shot 重复恢复、
dynamic-wind + continuation、with-continuation-mark 传递、GC 压力下冻结段存活。

---

## 5. S5 标准库与数值

- 核心原语保持最小：对象/算术/控制/IO；
- R7RS 子集以 scheme 源码库分层实现（类比 chibi 的分层库），默认语法模块只保留
  必要宏；
- 数值塔分阶段：fixnum 快速路径 → bignum(15) → flonum(19) → rational/complex；
  算术原语按类型分派到 runtime helper；
- 字符/字符串 UTF-8 + Unicode 表数据放 rodata（不可变、无堆指针）；
- 端口/异常/参数对象字段纳入 GC root/type-desc；
- 测试以 R7RS 子集语义用例 + QEMU 结果码/内存断言覆盖。

---

## 6. S6 scheme→rt FFI

- 消费 `rt-interface`（已有 `lang/scheme/rt-import.rkt` 解析/init 拓扑）；
- scheme 侧声明 FFI 绑定与显式转换策略（固定签名/值转换，不做隐式推断）；
- wrapper 生成：
  1. 求值 scheme 实参并按声明转成 raw 值；
  2. 保存 scheme 现场：固定角色 `ctx/ap/lim/seg/slim/sfp` 与当前段状态到
     scheme 侧 context/稳定内存（scheme 堆对象由 pin/复制策略保证 rt 可访问）；
  3. 按 `rt-abi` 准备 raw 参数槽/建 rt 帧（必要时切换 rt 栈/arena）；调用
     rt `link-label`；
  4. 返回后读取 raw 结果并转回 scheme 值；恢复 scheme 现场；
  5. 模块 init 按 `rt-interface.dependencies` provider-first 调用；
- rt 不回调 scheme；wrapper 是唯一跨世界边界；GC root 保存由 scheme wrapper
  负责，rt 调用期间不触发 scheme GC；
- 验收：rt-interface 文件往返、导出函数/global 解析、简单标量互调、模块 init
  顺序、固定寄存器/段恢复正确。

---

## 7. 测试与文档门禁

每个阶段必须同时加：

1. 纯宿主单元测试（struct/分析/优化/分配/metadata 确定性）；
2. QEMU 垂直行为测试（正例 + 负例 trap/错误路径）；
3. 失败诊断测试（非法语法/类型/元数/越界）；
4. 文档同步：`design/scheme-abi.md`（ABI 改动）、`design/scheme-gc.md`
   （GC/根/元数据改动）、`design/scheme-compiler.md`（流水线/pass 改动）；
5. `racket compiler/tests/run.rkt` 全绿。
