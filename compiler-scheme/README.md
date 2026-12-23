# compiler-scheme

独立的 scheme / scheme-runtime 编译器与运行时实现。它从 `temp/` 中上一轮
scheme 实验迁移而来，但按新的项目边界重新组织：

```text
compiler/             rt 项目（独立，不引用 compiler-scheme）
compiler-scheme/      scheme 项目（可单向引用 compiler）
```

## 单向依赖规则

- **允许**：`compiler-scheme -> compiler`，借用宿主机通用基础设施和语言无关的
  机器层算法/文件；
- **禁止**：`compiler -> compiler-scheme`，rt 不理解也不依赖 scheme 的语义、
  ABI、GC 或 scheme-runtime。

当前借用的 rt 侧文件：

- `compiler/common/`：printable/syntax/scope/路径/模块图/诊断；
- `compiler/macro/`：宏展开、phase 求值与模块协议；
- `compiler/reader/{datum,module,loader,policy,error}.rkt`：共享 datum 词法/
  模块归一化/文件加载，scheme 侧只提供自己的 policy；
- `compiler/abi/{riscv64,raw}.rkt`：平台寄存器 profile 与 raw 分段栈/帧机器常量；
- `compiler/backend/rv64/{target,asm,jump,image}.rkt`：语言无关的 RV64 目标
  内存图、asm 容器、长跳转展开与 flat image 组装；
- `compiler/lang/rt/interface.rkt`（及 `interface-io.rkt`）：scheme FFI 侧消费的
  rt raw 接口产物（只读，不含 scheme 转换/GC 语义）。

scheme 自己的语义实现完全留在本目录：

```text
compiler-scheme/
  abi/
    scheme.rkt          scheme tagged value/对象/帧头/GC metadata v2 ABI
    layout.rkt          raw 机器常量 + scheme ABI 聚合 facade（引用 compiler/abi/raw.rkt）
    api.rkt             riscv64 profile + scheme ABI facade
  reader/               scheme / scheme-runtime 独立 policy 与 reader 入口
  frontend/reader.rkt   scheme/scheme-runtime 模块选择与默认语法模块注入
  lang/scheme/          独立 scheme 前端（binding-resolved AST/parse/frontend）
  lang/scheme/rt-import.rkt  rt-interface 只读索引/init 拓扑（无转换/GC）
  lang/scheme-runtime/  scheme-runtime 低层方言 AST/parser（raw u64/显式内存）
  backend/scheme/       scheme Core IR/LIR/优化/liveness/regalloc/assign/
                        runtime-lower/emit（tagged 值/closure/box/尾调用/
                        分段栈/精确 GC metadata v2）
  backend/rv64/         scheme 专属 target 扩展/metadata/frame/layout；
                        asm/jump/image 通过 facade 单向借用 compiler 实现
  lang-lib/
    scheme-default-syntax.scm
    scheme-runtime/gc.sr  scheme-runtime 自举精确 semispace/Cheney GC
  driver.rkt            scheme source/file -> flat RV64 image
  tests/                scheme ABI/前端/后端/GC/QEMU 与 rt-interface 消费测试
  design/               scheme ABI/compiler/backend/runtime/GC/world 设计文档
```

## 流水线

```text
scheme source/file
  -> frontend reader (scheme + scheme-runtime 模块分区)
  -> compiler/macro expand-program（仅 scheme 用户模块）
  -> lang/scheme parse（binding-resolved AST）
  -> backend/scheme Core IR -> scheme LIR
  +  lang-lib/scheme-runtime/*.sr -> runtime-lower.rkt -> raw LIR
  -> optimize -> liveness -> regalloc -> assign -> emit
  -> compiler/backend/rv64/image -> flat RV64 image
```

## 测试

```sh
cd compiler-scheme
racket tests/run.rkt
racket tests/run.rkt --list
```

需要 `qemu-system-riscv64` 的垂直切片/GC 压力测试在缺失 QEMU 时自动跳过。
