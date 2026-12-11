# compiler/

RISC-V 编译器当前实现。前端是 0019 三流前端：

```text
read
  -> common expander
       -> syntax-stream
       -> interface-stream
       -> protocol-stream
  -> scheme / rt / asm / layout consumers
  -> BIR
  -> machine view
  -> vasm / asm-region
  -> backend
  -> flat image
```

`compiler/` 不依赖旧的 `archive/pre-three-stream` 实现。

## 目录

```text
common/     syntax / scope / type / key / module-symbol / BIR / source
syntax/     reader + 通用宏展开器 + phase-1
modules/    interface / require-spec / protocol
driver/     expand-program / analyze-program / image / CLI
lang/
  rt/       rt consumer：declare / scope / parse / typecheck / flow / optimize
  asm/      asm module consumer
  layout/   layout consumer（待迁移）
  scheme/   scheme consumer（待迁移）
bir/        lower / verify / CFG / slot-regs
machine/    BIR -> 扁平 SlotIndex / CFG liveness / live interval
vasm/       i-asm -> asm-region 接入
asm-region/ 内嵌 asm 的 region 局部校验/分配
layout/     region / place / symbol / link
backend/    section / measure / emit / source marks
tests/      测试入口
```

## 当前状态

- 通用展开器、模块协议、三路数据；
- `rt` declaration / bind / parse / typecheck / optimize / flow / BIR；
- BIR 槽分配：CFG liveness（upward-exposed use、逐指令反向活跃集）、live interval、图着色、局部 interval spill、call/asm clobber spill；
- 物理寄存器分区集中在 `common/registers.rkt`（槽 home / asm-region / emitter scratch / 固定角色）；
- 内嵌 asm：region 局部 vreg、fixed 约束、A 扩展 / Zicsr / effects 校验；
- layout / link / asm section / flat image / QEMU 样例；
- source provenance：core-expr、flow、BIR、machine、`code-position`、native asm listing；
- runtime 自动链接：`rt.mem`、`rt`、按需 `alloc`、`rt.boot`。

## 未完成

- `scheme` consumer（parse/static）；
- 独立 `asm` module 的完整指令集与 source mapping；
- 向量 V；
- address → source 查询和稳定输出入口。

## 跑

```sh
# 全部测试（manifest 分类，raco make 预编译，多进程）
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c ir,backend -j 4
racket compiler/tests/run.rkt -j 4 rt-cond image machine srcloc

# 编译 + QEMU
racket compiler/driver/cli-rt.rkt -o /tmp/app.bin \
  examples/rt/app.rt examples/rt/lib.rt examples/rt/uart-map.rt
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel /tmp/app.bin
```

## 规则

1. phase-0 展开器不得 require `scheme/`、`rt/`、`asm/` 或 `layout/`。
2. `syntax-stream` 不含宏调用和模块协议形式。
3. 语言 binder 由语言声明阶段建立，不由通用展开器建立。
4. `require` / `provide` 可由宏生成；宏图与运行期图分开。
5. 跨层只传纯数据或“记录 + s-expression 形式”，不传闭包/AST/编译期对象。
