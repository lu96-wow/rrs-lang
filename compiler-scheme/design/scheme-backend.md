# scheme 后端设计

> scheme ABI 见 `design/scheme-abi.md`；GC/栈/延长运行时见
> `design/scheme-gc.md`；编译器见 `design/scheme-compiler.md`；
> 运行时边界见 `design/scheme-srt.md`。

## 0. 参考取舍

| 参考 | 吸收 | 不搬 |
|---|---|---|
| Chez | 精确 GC/栈扫描与完整定界延续的语义目标；清晰调用约定；编译期/运行期分层 | nanopass 大规模 pass 框架、庞大运行时、具体实现 |
| Loko | 小 pass 链：resolve/closure conversion → Core IR → 机器产物；显式 closure/freevar；裸机小型 runtime；确定性 struct | Chez 宿主依赖、整套库与宏实现 |
| chibi-scheme | 小巧核心原语 + 上层库分层；对象模型简单直接；易裁剪扩展 | 字节码 VM（已有原生 RV64 后端与分段栈 ABI） |

结论：采用原生 scheme Core IR + 结构化精简 emitter，语义独立于 rt；机器层复用
`compiler/backend/rv64/` 的布局、编码、metadata、image 与分段栈协议。

## 1. 后端流水线

```text
scheme source/file
  -> reader/frontend selector + macro/expand-program
  -> lang/scheme (sc AST: binding-resolved, lifted lambdas)
  -> backend/scheme/analysis.rkt (assigned/captured/boxed 绑定集合)
  -> backend/scheme/lower.rkt (scheme Core IR: local/free/box/global + tail 标记)
  -> backend/scheme/lower-lir.rkt (Core IR -> scheme LIR 基本块/vreg)
  -> backend/scheme/optimize.rkt  (常量折叠/分支/死纯 def/传播/direct call)
  -> backend/scheme/liveness.rkt -> regalloc.rkt -> assign.rkt
  -> backend/scheme/emit.rkt  (located LIR -> RV64 asm + metadata + entry stubs)
runtime/srt/*.srt
  -> compiler-scheme/srt/compile.rkt (srt reader/macro + 引用 rt raw passes
     + srt 自有 24B frame/emit + srt_* labels) -> srt asm-program
  -> srt/compile.rkt merge with scheme asm
  -> backend/rv64/relax.rkt (合并后统一短/中/长分支跳转松弛，±2GiB)
  -> backend/rv64/image.rkt
```

- `ir.rkt`：`sc-core-program/function/global/module` + 表达式变体；`local slot 0` 固定 hidden
  closure-self；`free index i` 读取 closure `+16+8*i`；所有变量引用 lowering 后不再按源名字查。
  显式 box 节点 `sc-box-alloc/ref/set!`；尾位置动态调用 `sc-tail-app`。
- `analysis.rkt`：遍历 sc AST 计算 `assigned?`/`captured?`/`boxed?`；只对必要绑定装箱。
- `lower.rkt`：四态环境解析、boxed 参数入口装箱、closure 捕获、尾位置降为 `sc-tail-app`、
  合成模块 `sc_init_<i>` 与 `sc_start`。
- `lir.rkt`：scheme LIR operand/指令/terminator/program/function/block/global/module；
  `nparams` 含 hidden self；`call-direct`/`tailcall-direct` args 元素 0 为 self。
- `lower-lir.rkt`：Core IR 展平为基本块和 dense vreg；参数是可多次定义 vreg；cons 降为
  `obj-alloc` + 两次 `store`。
- `analyzer.rkt`：统一 `sl-info`（uses/defs/effects/clobbers/safepoint/site/alloc/call/tailcall）；
  prim 的 pure/trap/read-memory 分类集中在此。
- `liveness.rkt`：块级整数 bitset fixpoint + 逐 item live 边界。
- `regalloc.rkt`：干涉图 Chaitin simplify/select + spill cost/move hint；可分配集排除
  emitter scratch `t0..t4` 与松弛预留 scratch `t5`。
- `assign.rkt`：分配 preg/slot home、复用 spill 槽、为每个 safepoint site 生成
  `site-info(label, live-slots, save-map, kind)`；所有帧槽 class=value，ABI 参槽 0..nparams-1
  固定，spill/save 槽在后。
- `optimize.rkt`：tagged fixnum 常量折叠、同块 const/mov 传播、常量分支折叠、不可达块裁剪、
  closure-alloc->call-direct 去虚拟化、死纯 def 删除。
- `emit.rkt`：只消费 located LIR；模板 scratch `t0..t4`；控制转移只发逻辑短分支/`jal zero`，
  不传 scratch；call/call-direct 按 save-map 保存/恢复；
  24B 帧头带 `return_gc_info`；每 safepoint 发射 48B `gc_info` + 精确 `live_mask`；
  alloc bump fast path + per-site slow stub（24B helper 帧调 srt GC）；boot 初始化
  `sc_context`（type_desc_table、globals/constants/extra/runtime root 区间）、semispace A/B、
  stack arena 与 24B sentinel 帧；动态尾调用复用当前帧，overflow 从 arena 分配新段并保留返回链。

## 2. closure / 调用约定

- 所有函数编译成 closure 代码：`code-desc` 在 `closure+8`，free 值从 `+16` 开始；
- hidden self 参数 slot 0，用户参数从 slot 1 起；`code-desc.nparam = 1 + user-arity`；
- 动态调用检查 `nparam == argc + 1`，从 `code-desc+8` 读 callee frame-size，从 `+0` 读 entry；
- 调用者建帧、返回/尾调用/栈 overflow/underflow 严格遵循 `design/scheme-abi.md`；
- 活动栈段在固定 arena，不搬移；continuation snapshot 是普通堆对象，不共享活动段。

## 3. 值与对象

- fixnum/char/immediate/foreign-pointer 编码来自 `abi/scheme.rkt`；`#f` 是唯一假值；
- closure/pair/box/record 等对象按 ABI 对象头写 header；
- 分配走 `ap/lim` bump 快路径；耗尽进入 per-site slow stub 调 srt GC 后重试；GC 后仍不足/
  堆损坏/非法 tag/类型/元数/算术溢出走明确 fatal；
- module global 位于 data segment，初始为 `undefined` immediate；provider-first 拓扑由前端
  模块图决定；`sc_start` 依次调用 init 后进入 `main`；
- metadata：每函数 64B `code-desc`、`param_slots`、56B `type-desc` / `type_desc_table`、
  每 safepoint 48B `gc_info`（live_mask_ptr/slot_count/site_kind/resume_pc）+ `live_mask`；
  无 frame_layout、code-table/code-map、metadata version。

## 4. 原语

最小集：`+ - * = < <= > >= eq? not null? pair? cons car cdr`，以及
`if/begin/lambda/define/set!`（经默认语法宏支持 `let/let*/cond/when/unless/and/or/list` 等
可展开部分）。算术做 fixnum tag 检查与 61-bit 溢出检查；`car/cdr` 做 pair 类型检查；
`pair?` 检查堆指针 tag 与对象头 type。

## 5. 实现边界与后续

1. **语言字面量/对象**：char/string/symbol/vector/bytevector/record/equal? 按设计补齐；
   GC 扫描器已覆盖 pair/symbol/vector/closure/box/record 的 type-desc 窗口与
   string/bytevector 跳过；S4.3 新增 values(20) 显式 scanner 与占位保留类型 descriptor；
   常量根物化即可复用。
2. **完整定界延续（S4 已落地）**：prompt/abort/capture/resume/marks/winders、prompt
   barrier、相对动态链 splice、root default prompt/默认 handler、公开 call/cc/
   composable/call/ec、多值 values/call-with-values 与 mark set API；variadic rest lambda
   由后端统一支持（code-desc arity flags/min-nparam、argc slot）。
3. **标准库与数值**：R7RS 子集/数值塔/字符串/向量/端口。
4. **FFI**：消费 `rt-interface`，生成 scheme→rt 参数转换/frame/栈切换 wrapper 与 init 依赖
   调用。
