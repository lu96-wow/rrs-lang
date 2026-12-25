# compiler-scheme

独立的 scheme 编译器与 srt（scheme runtime）实现。运行时源模块位于顶层
`runtime/srt/`，使用 srt 模块身份/reader，并由 `compiler-scheme/srt/`
编译桥引用 `compiler/` 既有 raw typed/后端算法函数，并用 srt 自有 24B scheme
帧布局/emitter 编译（不修改 rt）。

目标语言：**R7RS-small 变体**（Racket 风格模块/宏前端 + 定界延续）。
当前已落地底层 `%capture-continuation`/`%resume-continuation`、stack-snapshot，
context 160B（prompt/winders 动态根），continuation 80B 动态状态字段，typed
prompt/winder/mark 对象与显式 GC scanner、低层构造/访问原语，以及基于 typed prompt
对象的 `call-with-continuation-prompt`/`abort-current-continuation`（default prompt
tag、嵌套 prompt、跨栈段 abort、GC 与 continuation 恢复 prompt/winder 链）；
GC/capture/restore 在独立 runtime/GC stack 上运行，resume 先回收旧活动段再恢复并
复用到静态 boot 段。完整定界延续目标（Racket 语义）见 `design/scheme-continuation.md`；
frame-indexed continuation marks（帧 hidden `mark_map`/`frame_id` 槽、`with-continuation-mark`、
`%current-mark-set-first`）、`dynamic-wind` 正常路径与 abort 可重入 winder 转移已落地；
prompt barrier 帧（`%call-with-prompt` 专用模板、`gc_info.site_kind=prompt-boundary`、
mark 查询在 barrier 截断）、delimited slice capture（`%capture-delimited-continuation`、
`flags.cut`/`cut_sfp_offset`、相对 prompt/winder 克隆链、GC cut 截断）、abort 直接
截断（`%abort-to-prompt` + `sc_stack_abort`，回收旧段、支持溢出 barrier）以及 delimited
apply/splice 基础路径（`sc_stack_apply`、barrier/shared-frame cutoff、composable caller
返回重接）已落地；frame identity 采用 interned symbol id 立即数（可读名 `frame-<id>`）；
相对动态链 splice（prompt entry_winders 重映射、winder origin 身份、`%wind-step` origin
比较）与公开 `call/cc`、`call-with-composable-continuation`、`call/ec` 包装已落地；
S4.3 收尾也已落地：编译器合成 entry wrapper 安装 root default prompt/barrier、`#f` 默认
handler、prompt/`call/cc`/composable 的可选 tag、`values`/`call-with-values` 多值 bundle
（type 20，显式 GC scanner）与最多 8 个 rest 实参的可变参数 lambda、
`current-continuation-marks`/`continuation-mark-set-first`/`continuation-mark-set->list`
mark set API（mark set 为独立 type 21 普通单值对象），以及按 Racket 语义在用户模块单值
上下文插入 `%single-value` 检查（let 绑定/实参/if test/set! RHS/main 返回收到多值 bundle
时 trap result-arity exit 20，受信 `(scheme control)` 模块内部豁免）和相应负例测试。
下一步先实现基础数据类型（char/string/symbol/vector/bytevector/hash 等），避免长期依赖
占位对象；随后按 `design/scheme-exceptions.md` 实现 Racket 风格 condition/异常系统与
R7RS 兼容面，再推进 record/数值塔/端口/标准库、裸机平台抽象（PAL）与 scheme→rt FFI。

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
- `compiler/backend/rv64/{target,asm,jump,relax,image}.rkt`：语言无关的 RV64 目标
  内存图、asm 容器、逻辑控制转移 API、分支/跳转松弛层（±2GiB，预留 relax scratch）
  与 flat image 组装；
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
    scheme-base.scm
    scheme-control.scm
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
