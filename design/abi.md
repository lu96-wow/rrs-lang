# ABI 文档索引（已拆分）

旧的统一 `design/abi.md` 已拆分为两个独立语言 ABI，机器平台共享但不共享语义：

- `design/rt-abi.md`：rt raw ABI（寄存器/帧/分段栈/调用返回/符号链接）；
- `design/scheme-abi.md`：scheme ABI（tagged value/对象布局/GC/live-map/
  continuation/帧元数据/scheme 侧 FFI 调用约定）；
- `design/rt-interface.md`：rt 编译器向 scheme 编译器输出的 raw 接口产物；
- `design/scheme-world.md`：scheme 独立编译器设计。

代码单一来源：

- `compiler/abi/raw.rkt`：rt raw frame/segment 等常量；
- `compiler/abi/scheme.rkt`：scheme value/object/metadata ABI 常量与编码 helper；
- `compiler/abi/riscv64.rkt`：RV64 profile/寄存器；
- `compiler/abi/layout.rkt`：旧代码兼容聚合层。
