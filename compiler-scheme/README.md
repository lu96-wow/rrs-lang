# compiler-scheme

独立的 scheme 编译器与 srt（scheme runtime）实现。运行时源模块位于顶层
`runtime/srt/`，使用 srt 模块身份/reader，并由 `compiler-scheme/srt/`
编译桥引用 `compiler/` 既有 raw typed/后端算法函数，并用 srt 自有 24B scheme
帧布局/emitter 编译（不修改 rt）。

目标语言：**R7RS-small 变体**（Racket 风格模块/宏前端 + 定界延续）。
当前低层 `%capture-continuation`/`%resume-continuation` 与 stack-snapshot
仅覆盖捕获/恢复的基础设施，prompt/abort/marks/winders 等定界延续语义尚未完成。

```text
compiler/             rt 项目（独立，不引用 compiler-scheme）
compiler-scheme/      scheme 项目（可单向引用 compiler）
runtime/              srt 运行时源模块（runtime/srt/*.srt，模块语言 srt）
```

## 单向依赖规则

- **允许**：`compiler-scheme -> compiler`，借用宿主机通用基础设施和语言无关的
  机器层算法/文件；
- **禁止**：`compiler -> compiler-scheme`，rt 不理解也不依赖 scheme 的语义、
  ABI 或 GC。

当前借用的 rt 侧文件：

- `compiler/common/`：printable/syntax/scope/路径/模块图/诊断；
- `compiler/macro/`：宏展开、phase 求值与模块协议；
- `compiler/reader/{datum,module,loader,policy,error}.rkt`：共享 datum 词法/
  模块归一化/文件加载，scheme 侧只提供自己的 policy；
- `compiler/abi/{riscv64,raw}.rkt`：平台寄存器 profile 与 raw 分段栈/帧机器常量；
- `compiler/backend/rv64/{target,asm,jump,image}.rkt`：语言无关的 RV64 目标
  内存图、asm 容器、长跳转展开与 flat image 组装；
- `compiler/lang/rt/interface.rkt`（及 `interface-io.rkt`）：scheme FFI 侧消费的
  rt raw 接口产物（只读，不含 scheme 转换/GC 语义）；
- `compiler/lang/rt/{declare,frontend,ast,declarations}.rkt`、
  `compiler/backend/rt/{compile,verify,materialize,ir,assign,frame}.rkt`：
  srt 编译桥只读复用 raw typed/backend 算法函数与 LIR/assign/frame 记录
  （srt 语言身份、reader、24B frame 布局、emitter 与 ABI 全部留在
  `compiler-scheme/srt/`；不修改 `compiler/`）；
- `compiler/backend/rv64/{target,asm,jump,image,metadata}.rkt`：语言无关
  机器层算法/数据结构（rt 默认 16B raw ABI 与编译流不变）。

scheme 自己的语义实现完全留在本目录：

```text
compiler-scheme/
  abi/
    scheme.rkt          scheme tagged value/对象/帧头/GC metadata ABI
    layout.rkt          raw 机器常量 + scheme ABI 聚合 facade（引用 compiler/abi/raw.rkt）
    api.rkt             riscv64 profile + scheme ABI facade
  reader/               scheme policy 与 reader 入口
  frontend/reader.rkt   scheme 模块选择与默认语法模块注入
  lang/scheme/          独立 scheme 前端（binding-resolved AST/parse/frontend）
  lang/scheme/rt-import.rkt  rt-interface 只读索引/init 拓扑（无转换/GC）
  srt/                  srt（scheme runtime）语言边界：srt reader policy、
                        24B frame 布局、srt 自有 emitter、标签重命名、静态栈
                        预算、与 scheme asm 合并（源文件在顶层 runtime/srt/*.srt）
  backend/scheme/       scheme Core IR/LIR/优化/liveness/regalloc/assign/
                        emit（tagged 值/closure/box/尾调用/分段栈/精确 GC
                        metadata）
  backend/rv64/         scheme 专属 target 扩展/metadata/frame/layout；
                        asm/jump/image 通过 facade 单向借用 compiler 实现
  lang-lib/
    scheme-default-syntax.scm
  driver.rkt            scheme source/file -> flat RV64 image
  tests/                scheme ABI/前端/后端/GC/QEMU 与 rt-interface 消费测试
  design/               scheme ABI/compiler/backend/runtime/GC/world 设计文档
```

## 流水线

```text
scheme source/file
  -> frontend reader (scheme 模块)
  -> compiler/macro expand-program
  -> lang/scheme parse（binding-resolved AST）
  -> backend/scheme Core IR -> scheme LIR
  -> optimize -> liveness -> regalloc -> assign -> emit
runtime/srt/*.srt
  -> compiler-scheme/srt: srt reader/macro + 引用 rt raw frontend/backend 算法
     + srt 自有 24B frame/emit + srt_* labels
  -> srt asm artifact
scheme asm + srt asm artifact -> srt merge
  -> compiler/backend/rv64/image -> flat RV64 image
```

## 测试

```sh
cd compiler-scheme
racket tests/run.rkt
racket tests/run.rkt --list
```

需要 `qemu-system-riscv64` 的垂直切片/GC 压力测试在缺失 QEMU 时自动跳过。
