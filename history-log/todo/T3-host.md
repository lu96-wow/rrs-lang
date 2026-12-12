# T3 · 待定：宿主（syscall、启动、映像细节）

> **大部分已定。** 多模块的**布局**与**映像组织**见 `stable/11-layout.md`；
> 模块符号、`provide`/`require`、`layout-bind` 见 `stable/12-modules.md`。
> 本文只保留 syscall 接口、启动顺序与少量映像边界。
> 见 `10 §6` 第 10 条：这是稳定层唯一的结构性缺口。

---

## 1. 多模块静态链接（已定 → `11` / `12`）

**已定**：

- 每个 `module` 独立 `data` / `bss` 段，由 layout 的 `place` 分配；
- 所有模块共享同一 VA 布局 ⇒ 保持 **R2**（无重定位）；
- `text` / `rodata` 只读共享，`data` / `bss` 每实例私有、同 VA；
- layout module 恰好一个，运行期 module 可多个；
- 模块级绑定是 **module symbol** `(descriptor . (path name))`；
- 跨模块值/函数/类型/宏通过 `provide`/`require` 显式导入，rename/prefix/only/except 只改名字，不改 module symbol；
- `layout-bind` 把当前模块的 value/procedure 钉到 layout 的显式符号。

**仍待定**：

- `rodata` 内指向 `data` 的绝对指针策略：layout 固定了 `data`/`bss` 的 VA，因此指向**模板槽**的指针在所有实例同值；但指向堆对象的指针仍不得进入 `rodata`。这条边界需要在 `05`/`11` 落地时写清。
- 链接器符号表 / 调试 listing 的具体 s-expression 形式（实现自由度，遵守 `11 §4.4` 纯数据）。

## 2. 映像组织（已定 → `11`）

每实例一个地址空间、一个 VA 模板；`text` / `rodata` 可共享物理页，`data` / `bss` 每实例私有但 VA 相同。
详见 `11 §1.1`、`L1`、`L7`。

## 3. syscall 接口

**要定**：`rt` 内部发起内核调用的形状（分配慢路径扩页、段分配、IPC 发送）。`ecall` 由 `07 §5.1` 的 `asm` 块发出；需定参数/返回值约定与"内核侧不透明"的边界。

## 4. 启动顺序

**要定**：`_start` → 特权核 → 各实例的初始化顺序。现有 `09 §1.2` 覆盖单实例与模块拓扑序；多实例/特权核顺序仍待定。

## 5. 语言侧启动细节

见 `T1 §3`。
