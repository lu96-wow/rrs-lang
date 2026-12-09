# B1 · 链接、镜像与 boot

> 回答"多个 `code` 块与数据怎么落进一个镜像、怎么起步"。语言语义见 `A-language/`。
> 本文是**已定**的宿主契约；多实例模型见 `10`；待定项见 `T3`/`T4`。

---

## 1. 镜像与 boot

### 1.1 布局

```
[text]    rt 代码 + scheme code（都是 code 块）
[rodata]  常量池、code 描述符、layout 描述符、只读表
[data]    d.* 数据符号、模块全局槽区、运行时状态
[bss]     未初始化数据
```

段不在镜像里，启动时分配。没有重定位。上述区域的基址、对齐、顺序、每模块 `data`/`bss` 的归属由 image-map 描述（`11`）；程序**必须**携带恰好一个 image-map module，缺失即编译错误，不提供隐式默认布局。

### 1.2 初始化顺序

```
_start
  ├─ 建立 d.c-stack-top（sp 的预留值，v1 不使用）
  ├─ rt.init      分配首段、初始化段头、ap/lim、prompt-stack=0
  ├─ scheme.init  为一等原语创建 closure（若被引用）
  ├─ 各 module 初始化：拓扑序，provider 先于 dependent（12 §8）
  └─ rt.exit
```

**R7** 顺序不可交换：`rt.init` 必须先让 `seg`/`slim`/`ap`/`lim` 合法。

### 1.3 运行时状态全局

| 符号 | 内容 |
|---|---|
| `d.c-stack-top` | `sp` 的预留值（v1 不用） |
| `d.prompt-stack` | prompt 链根 |
| `d.globals` | 模块全局槽区；槽的键是 module symbol（`12 §3`） |

模块级值/函数的链接身份是 module symbol；`d.*` / `rt.*` 是运行时内部固定符号，不属于用户模块命名空间。

---

