# ABI 文档索引

RV64 平台上的 rt raw ABI 与后端机器层设施：

- `design/rt-abi.md`：rt raw ABI（寄存器/帧/分段栈/调用返回/符号链接）；
- `design/rt-interface.md`：rt 编译器输出的 raw 接口产物；
- `design/rt-world.md`：rt 语言与运行时规范。

代码单一来源：

- `compiler/abi/raw.rkt`：rt raw frame/segment/slot-class/raw metadata 常量；
- `compiler/abi/riscv64.rkt`：RV64 profile/寄存器；
- `compiler/abi/layout.rkt`：raw ABI facade 与 summary。
