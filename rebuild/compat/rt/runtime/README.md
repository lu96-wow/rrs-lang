# rebuild/rt/runtime

rt 低层 runtime 源文件（`.rt`），由 rt 前端/后端编译。

## 内容

- `mem.rt`：raw memcpy/memmove/memset/memcmp；
- `object.rt`：raw object header/type code/untyped scan helpers；
- `rt.rt`：raw trap/exit/IO/boot 辅助；
- `boot.asm`：boot stub/初始化入口辅助。

## 边界

- 只实现 raw 内存、对象头、扫描、trap/allocator/boot 等机制；
- 不包含 scheme 对象/GC 根/控制状态；
- 不包含 continuation/prompt/winder/mark/snapshot 语义；
- 不硬编码 scheme 专属 type code/布局。
