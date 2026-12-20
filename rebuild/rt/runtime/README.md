# rebuild/rt/runtime

rt 低层 runtime 源文件（`.rt`，已包含 rt/mem/object/boot 基础模块）。

计划内容：

- raw mem：memcpy/memmove/memset/memcmp；
- raw object header/type code/untyped scan helpers；
- raw trap/exit/boot/world init 辅助；
- rt 固定栈/raw arena/raw bump 分配原语。

不包含：

- scheme 对象/GC 根/控制状态；
- continuation/prompt/winder/mark/snapshot 语义；
- scheme 专属 type code/布局。
