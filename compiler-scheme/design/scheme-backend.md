# scheme 精简后端与参考项目取舍

> 状态：S0/S1 垂直切片、S2 scheme LIR 流水线与 S3 精确 semispace GC v2 已落地
> （`compiler/backend/scheme/`）。GC metadata v2（24B frame header 直接携带
> `return_gc_info`、O(1) 帧扫描、移除 GC 热路径 PC 查找）已按
> `design/scheme-gc.md` 实现。
> scheme 语义 ABI 见 `design/scheme-abi.md`，编译器定位见 `design/scheme-world.md`。

## 0. 从参考项目吸收什么

| 参考 | 吸收 | 不搬 |
|---|---|---|
| Chez | 精确 GC/栈扫描与完整定界延续的语义目标；清晰调用约定；编译期/运行期分层 | nanopass 大规模 pass 框架、庞大运行时、具体实现 |
| Loko | 小 pass 链：resolve/closure conversion → Core IR → 机器产物；显式 closure/freevar；裸机小型 runtime；每层数据都是确定性的 struct | Chez 宿主依赖、整套库与宏实现 |
| chibi-scheme | 小巧核心原语 + 上层库分层；对象模型简单直接；易裁剪扩展 | 字节码 VM（我们已有原生 RV64 后端与分段栈 ABI） |

结论：采用 **原生的 scheme Core IR + 结构化精简 emitter**，语义独立于 rt；
机器层只复用 `backend/rv64/` 的布局、编码、metadata、image 与分段栈协议。
先保证对象/tagged 值/closure/调用/栈协议正确，再接精确 GC 与 continuation。

## 1. 当前流水线（已实现）

```text
scheme source/file
  -> reader/frontend selector + macro/expand-program
  -> lang/scheme (sc AST: binding-resolved, lifted lambdas)
  -> backend/scheme/analysis.rkt (assigned/captured/boxed 绑定集合)
  -> backend/scheme/lower.rkt (scheme Core IR: local/free/box/global + tail 标记)
  -> backend/scheme/lower-lir.rkt (Core IR -> scheme LIR 基本块/vreg)
  -> backend/scheme/optimize.rkt  (常量折叠/分支/死纯 def/同块传播/direct call)
  -> backend/scheme/liveness.rkt -> regalloc.rkt -> assign.rkt
  -> backend/scheme/emit.rkt  (located LIR -> RV64 asm + metadata + entry stubs)
runtime/srt/*.srt
  -> compiler-scheme/srt/compile.rkt (srt reader/macro + 引用 rt raw passes
     + srt 自有 24B frame/emit + srt_* labels) -> srt asm-program
  -> srt/compile.rkt merge with scheme asm
  -> backend/rv64/image.rkt   (flat RV64 image)
```

- `ir.rkt`：`sc-core-program/function/global/module` + 表达式变体；
  `local slot 0` 固定为 hidden closure-self；`free index i` 读取
  closure `+16+8*i`；所有变量引用在 lowering 后不再按源名字查找。
  显式 box 节点为 `sc-box-alloc(init)` / `sc-box-ref(box)` /
  `sc-box-set!(box, value)`；尾位置动态调用为 `sc-tail-app`。
- `analysis.rkt`：遍历 sc AST 计算 `assigned?`（`sc-set!`）、`captured?`
  （出现在非 owner 函数的 free-ids）、`boxed? = assigned? && captured?`。
  只对必要绑定装箱；`set!` 的 lexical place 使用也计入 free-ids。
- `lower.rkt`：lexical → four-state（local/local-box/free/free-box）解析、
  boxed 参数入口分配 box 并以 box 指针替换参数槽、closure 捕获 box 指针、
  closure 捕获值按目标函数 `free-ids` 顺序求值、尾位置应用降为
  `sc-tail-app`、合成模块 `sc_init_<i>` 与 `sc_start`（entry 调用为尾调用）。
- `lir.rkt`：scheme LIR operand（vreg/imm/preg/slot/global/label）、指令、
  terminator、program/function/block/global/module；`nparams` 为含 hidden
  self 的总 ABI 参槽数，`call-direct`/`tailcall-direct` 的 args 以 self 为
  元素 0。`lower-lir.rkt` 把 Core IR 展平为基本块和 dense vreg；参数仍是
  可多次定义的 vreg（`mov` 实现 set!），隐藏 self 为 param vreg 0；cons 降为
  `obj-alloc` + 两次 `store`。
- `analyzer.rkt`：统一 `sl-info`（uses/defs/effects/clobbers/safepoint/site/
  alloc/call/tailcall）；prim 的 pure/trap/read-memory 分类集中在此。
  `liveness.rkt` 为块级整数 bitset fixpoint + 逐 item live 边界；
  `regalloc.rkt` 为干涉图 Chaitin simplify/select + spill cost/move hint；
  `assign.rkt` 分配 preg/slot home、复用 spill 槽、为每个 safepoint site
  生成 `site-info(label, live-slots, save-map, kind)`；所有帧槽 class=value，
  ABI 参槽 0..nparams-1 固定，spill/save 槽在后。
- `optimize.rkt`：tagged fixnum 常量折叠（溢出/非 fixnum 不折叠）、同块
  const/mov 传播与 self-mov 消除、常量分支折叠与不可达块裁剪、
  closure-alloc->call-direct 去虚拟化、死纯 def 删除（只有 pure 可删）。
- `emit.rkt`：只消费 located LIR；模板使用 scratch `t0..t4`，value 驻留
  分配到的 preg 或 frame slot。call/call-direct 按 assign 的 save-map 在调用
  前后保存/恢复跨调用寄存器存活值；v2 帧头 24B 写入 `return_gc_info = gc_info`；
  每个 safepoint 发射 `gc_info` + `live_mask` rodata；所有 alloc 走 bump fast
  path + per-site slow stub（24B header；helper frame 大小/静态 runtime 调用链
  stack budget 由编译器计算检查）；boot 初始化
  `sc_context`（含 type_desc_table / metadata version）、semispace A/B、root
  表区间与 24B sentinel 帧，以及 fatal 出口；动态尾调用复用当前帧（staging
  复制参数、尾部 overflow 新段复制 header 中 return_pc/return_gc_info + underflow
  返回链）。
- `runtime/srt/*.srt`（srt 语言；独立 srt reader/模块身份，复用 rt 既有 raw
  typed/后端算法函数并用 srt 自有 24B frame 布局/emitter 编译，不修改 rt）实现 GC：scheme alloc slow
  stub 按普通 scheme 直调构造 24B scheme frame
  （raw 参数 `size/caller_sfp/gc_info/caller_seg/ctx` 从 slot0 起，不切换/保存
  world 寄存器）并跳转 srt 编译的 `sc_gc_alloc_raw`；srt 帧不进入 GC 扫描，
  GC 以显式参数为起点按 scheme 24B frame
  header 的 `gc_info` → `live_mask`/`frame_layout` 精确扫描 value/ptr 槽，跨段
  用 `seg.link`/`ur-ret`/`ur-parent` 回溯；扫描 globals/constants/extra-roots/
  context 固定值根；Cheney 扫描 to-space 对象（`ctx.type_desc_table` → 56B
  type_desc 窗口或 object_layout bitmap）；交换 semispace 并返回新对象地址，
  scheme stub 依据 `rv/size/ctx.from-end` 重装 `ap/lim`；fatal 出口走
  `runtime/srt/trap.srt` 的 QEMU finisher。emitter 只保留 alloc slow-stub
  建 24B scheme frame/参数与机器入口 trampoline；`srt/compile.rkt` 负责 srt
  bundle 元数据、静态栈预算与 asm artifact 合并。

## 2. closure / 调用约定（实现选择）

- 所有函数都编译成 closure 代码：调用链统一按动态 closure 协议；
  `code-desc` 在 `closure+8`，free 值从 `+16` 开始。
- 每个函数增加 **hidden self 参数（slot 0）**，用户参数从 slot 1 起；
  `code-desc.nparam = 1 + user-arity`，动态调用检查 `nparam == argc + 1`，
  从 `code-desc+8` 读 callee frame-size，从 `code-desc+0` 读 entry。
- `code-desc+16` 的 nparam、`+8` 的 frame-size 直接驱动动态调用建帧，
  不引入额外 call-descriptor；后续可在此扩展多值与泛型调用缓存。
- 调用者建帧、返回/尾调用/分段栈 overflow/underflow 严格遵循
  `design/scheme-abi.md` 的帧头、段头与 `seg/slim/sfp` 固定寄存器角色；当前
  当前代码/测试使用 scheme 独立 24B 帧头（`abi-scheme-frame-header-bytes`，
  增加 `return_gc_info`），rt 仍保持 raw 16B 帧头。

## 3. 值与对象基线

- fixnum/char/immediate/foreign-pointer 编码来自 `abi/scheme.rkt`；
  `#f` 是唯一假值（`if` 只比较 `#f` immediate）。
- closure/pair 对象按 `abi-make-object-header` 写头：
  closure size `16+8*nfree`、type 7；pair size 24、type 1。
- 分配走 `ap/lim` bump 快路径；耗尽进入 per-site slow stub 调
  `sc_gc_alloc_raw` 触发 semispace GC 后重试，GC 后仍不足/堆损坏/非法 tag/
  类型/元数/算术溢出分别进入明确 fatal 出口（16/17/18/12/13/14）。
- 模块 global 位于 data segment，初始值为 `undefined` immediate；
  provider-first 拓扑顺序由前端的模块图决定，`sc_start` 依次调用 init 后进入 `main`。
- 已发射 ABI metadata（v2）：每函数 64B `code-desc`（reserved/+40，无 code-map）、
  112B `frame_layout`、`param_slots`、56B `type-desc`/`type_desc_table`（带
  layout_ptr/reserved）、每 safepoint 48B `gc_info` + 精确 `live_mask`；
  不再发射 GC 依赖的 `code_table`/`code_map`。

## 4. 原语（当前最小可用集）

`+ - * = < <= > >= eq? not null? pair? cons car cdr`，
以及 `if/begin/lambda/define/set!`（经默认语法宏支持 `let/let*/cond/when/unless/and/or/list` 等可展开部分）。
算术做 fixnum tag 检查与 61-bit 溢出检查；`car/cdr` 做 pair 类型检查；
`pair?` 检查堆指针 tag 与对象头 type。

后续完整设计见 `design/scheme-compiler.md` 与 `design/scheme-gc.md`。
下面仅记录 S0 当前实现边界。

## 5. 已知边界与下一阶段

1. **语言字面量/对象扩展（S1.3）**：char/string/symbol/vector/bytevector/
   record/equal? 等按设计补齐；GC 扫描器已支持 pair/symbol/vector/closure/
   box/record 的 type-desc 窗口与 string/bytevector 跳过，S1.3 接入对象构造与
   常量根物化即可复用。
2. **完整定界延续（S4）**：prompt/abort/capture/resume/marks/winders；冻结段
   与 continuation 对象显式扫描协作（当前 explicit descriptor fatal）。
3. **标准库与数值（S5）**：R7RS 子集/数值塔/字符串/向量/端口。
4. **FFI（S6）**：消费 `rt-interface`，生成 scheme→rt 参数转换/frame/栈切换
   wrapper 与 init 依赖调用。
