# scheme 精确 GC 与 live-map 设计（S3）

> 状态：设计基线；S0 目前只有 bump 分配与 fatal 慢路径，`code-map` 为空。
> scheme ABI 见 `design/scheme-abi.md` §4-§10；编译器/LIR 见
> `design/scheme-compiler.md`。

## 0. 目标与不变量

- stop-the-world、精确、**双 semispace stop-and-copy（Cheney）**；
- 活动栈帧按 code-map 精确扫描 value/ptr 槽；raw 槽永不扫描；
- 对象按 type-desc 的 `kind/ptr-off/n-ptr` 扫描；
- GC 只在显式 safepoint 发生；safepoint 上所有仍存活的 scheme 值必须在被
  live-map 标记的帧槽/根位置，寄存器不承载 GC root；
- 分段栈段 immobile 不搬移；活动段链是根；
- 生成结果与 GC 顺序确定（除 runtime 地址外无随机性）。

硬不变量：

1. **半初始化对象不可见**：对象分配后必须在下一个 safepoint 前完成 header 与
   所有字段初始化；GC 不会看到未初始化 header/字段。
2. **指针分类**：`value` 槽仅当 tag=`000` 且落在 from/to semispace 时视为堆指针；
   `ptr` 槽无条件视为堆指针；tag `100` foreign pointer 不追踪；tag `101..111`
   在 value/ptr 槽出现即 fatal；
3. **转发不改槽位**：对象搬移只改堆指针槽的值，不改变槽位地址/帧偏移；
4. **raw 隔离**：返回地址、code/layout 指针、size/offset 等 raw 值只出现在
   帧头/raw 槽或 raw 寄存器路径，不进入 GC 扫描。

---

## 1. 堆与上下文布局

### 1.1 双 semispace（当前 16 MiB heap 区）

`backend/rv64/target.rkt` 当前 heap 区 `0x80700000..0x81700000` 拆成两半：

```text
space A : 0x80700000 .. 0x80F00000   (8 MiB)
space B : 0x80F00000 .. 0x81700000   (8 MiB)
```

新增单一来源常量（`target.rkt` / `abi/scheme.rkt`）：

```text
rv64-scheme-heap-a-start / end
rv64-scheme-heap-b-start / end
```

- 运行期 `R-ap` = 当前 from-space 分配指针，`R-lim` = 当前 from-space 末尾；
- 启动时 from-space=A，to-space=B；`R-ap=from-start`，`R-lim=from-end`；
- 大对象/分代/弱引用/guardian 是第一版之后的扩展；单个对象 size 必须能放入
  semispace，否则 fatal（后续大对象空间再扩展 ABI）。

### 1.2 scheme context（`R-ctx` 指向 data/bss 静态结构）

固定字段（偏移常量加入 `abi/scheme.rkt`，禁止手写魔数）：

```text
ctx+0    from-start      raw
ctx+8    from-end        raw
ctx+16   to-start        raw
ctx+24   to-end          raw
ctx+32   globals-start   raw  (data 中 global value 槽表起始地址)
ctx+40   globals-end     raw
ctx+48   constants-start raw  (data 中常量 root value 槽表起始地址)
ctx+56   constants-end   raw
ctx+64   extra-roots-start raw (context 显式 root 数组，value 槽)
ctx+72   extra-roots-end raw
ctx+80   symbol-table     value (intern 表对象或 immediate)
ctx+88   current-exception value
ctx+96   current-parameters value
ctx+104  gc-count         raw
ctx+112  reserved...
```

- boot 用 `la-pcrel` 初始化 ctx 的区间指针（globals/constants/roots 由 emitter
  在整个 data 段前后放 `sc_globals_start/end`、`sc_constants_start/end` 标签）；
- 初始 `ctx+80..96` 为 `undefined` immediate（合法 scheme 值，不产生 root）；
- 所有 global 槽和常量 root 槽必须连续、8B 对齐、class=`value`（raw global
  不进入 globals 表，另放 raw 区，不扫描）；
- `R-ctx` 在 boot 中设为 `sc_context` 地址并保持固定角色。

### 1.3 全局/常量 root 表

- 所有模块 value global 连续排在 data 段落 `[globals-start, globals-end)`，
  每槽 8B，初始为 `undefined`；模块 init 写入 closure/对象等；
- 含堆指针的常量在 `[constants-start, constants-end)` 各占一 value 槽，字面量
  复杂对象在 init 期物化到该槽；rodata 不放需要 GC 更新的堆指针字段（纯
  immediate/字符串 raw bytes 例外）；
- 额外 runtime root（异常 handler、参数表、symbol table、端口等）放入
  context 固定字段或 `extra-roots` 数组。

---

## 2. Safepoint 与精确 live-map

### 2.1 Safepoint 点

safepoint 只出现在：

1. 调用点：`call` / `call-direct`（进入 callee 前 caller 返回点）；
2. 分配点：`box-alloc` / `obj-alloc` / `closure-alloc` 的 slow path 恢复点；
3. continuation capture/resume 恢复点（S4）。

每条产生 safepoint 的 LIR 指令带唯一 `site-id`。assign 为每个 site 记录：

```text
site -> {
  resume-pc-label,         ; 绑定的代码标签（最终成为 PC）
  live-slot-set,           ; 需要 GC 扫描的 value 槽下标集合
  save-map?                ; register-home live vreg -> 本 site 临时 save 槽
  result-save-slot?        ; alloc slow path 返回值暂存槽（如需要）
}
```

### 2.2 生成规则（对应 S2 assign）

- `live(site) = live-out(site) - defs(site)`（vreg 活跃性）；
- 永久 slot-home 的 live vreg：其槽进入 `live-slot-set`；
- register-home 的 live vreg：assign 分配 site 专属/复用 save 槽，emitter 在
  进入 safepoint 慢路径前后 save/reload，save 槽进入 `live-slot-set`；
- raw vreg/raw 槽不进 live-set；所有 slot 初始按 `value` class 布局（frame-layout
  value 窗口覆盖参数槽 + spill/save/staging 槽），后续引入 raw 槽时按 class 窗口
  分区，GC 仅扫描 value/ptr 窗口内 live 位；
- alloc fast path 成功时不需要保存/恢复，也不触发 GC；仅 slow stub 内执行 save/
  reload 并进入 helper call（此时 caller 帧的 live 槽映射必须在 `resume-pc-label`
  的 code-map 条目中精确成立）；
- 尾部调用不产生当前帧之后存活的 root；tailcall 完成后当前帧被目标帧复用。

### 2.3 code-map 与 code table

沿用 ABI code-desc/code-map 二进制形状（`abi/scheme.rkt` 单一来源）：

- 每函数 `code-desc+40` 指向 `code_map_<fn>`：首字 count，随后 count 条
  `(pc, live-mask-ptr)`，按 pc 升序；每个 mask 是 `ceil(capacity/64)` 个 b64 字；
- live mask 位下标为 frame slot index；GC 结合 `frame-layout` 的 value/ptr 窗口
  解释（raw 位忽略；本设计默认全部 slot 为 value）；
- 新增 **scheme code table**（rodata，供 PC→code-desc）：

  ```text
  sc_code_table:
    +0 count (b64)
    +8 entries[count] each 32 bytes, sorted by start:
       +0  start_pc   (b64, 首条指令地址)
       +8  end_pc     (b64, 末条指令之后地址)
       +16 code_desc  (b64, -> code_desc_<fn>)
       +24 flags      (b64, 0 保留)
  ```

  先生成确定性顺序 entry（按函数 emission 顺序地址递增），运行时线性/二分查找。
  code-desc 的 entry/name/frame-layout/param-slots 字段继续由现有
  `rv64/metadata.rkt` 发射，scheme emitter 负责填 code-map 的精确 live mask 和
  code table。

### 2.4 栈帧回溯规则

GC 从 runtime helper 栈顶开始：

- GC 入口 helper 的帧头为标准 16B：`SFP[0]` = helper 返回点 PC（落在 caller
  函数 safepoint），`SFP[1]` = caller 帧段内偏移；
- GC 从 `(parent_frame = seg + helper.SFP[1], return_pc = helper.SFP[0])`
  开始扫描 caller，**helper 自身帧不扫描**（内部 runtime helper 帧为 raw/no-root；
  其代码不长期持有 scheme 值）；
- 对任意 caller 帧 `F` 与返回 PC `pc`：
  1. `cd = code_table_lookup(pc)` 得函数 code-desc；
  2. `mask = code_map_lookup(cd, pc)` 得该帧 live value 槽位图；
  3. 按 `frame-layout` 窗口扫描 `mask` 置位的 value 槽，转发/更新指针；
  4. 取下一层：`next_pc = mem[F+0]`、`next_parent_off = mem[F+8]`；
     若 `next_parent_off != 0`，`F = seg + next_parent_off` 继续步骤 1；
     若 `next_parent_off == 0` 且 segment 不是栈底，则进入段链回溯（§3.2）。
- 帧槽地址：slot `i` 在 `F + 16 + 8*i`（`frame-slot-offset`）；
- 对每个 live value 槽读字 `v`：
  - tag=`000` 且地址在 from-space → 视为堆指针，经转发/更新；若指向 to-space
    说明已转发/已在新空间（更新后写回）；
  - tag=`100`/`001`/`010`/`011` 跳过；
  - tag=`101..111` → fatal（堆损坏）。
- `ptr` 槽无条件按堆指针处理（若后续 frame-layout 区分）；本设计默认 slot class
  全 value。

---

## 3. 根集合

GC 根是封闭且精确的：

1. **活动栈**：当前段链上的全部帧，按 §2.4 回溯扫描；
2. **全局**：`[ctx+globals-start, ctx+globals-end)` 每个 value 槽；
3. **常量 root 表**：`[ctx+constants-start, ctx+constants-end)`；
4. **context 固定 value 字段与 extra-roots 数组**；
5. **冻结段/continuation/prompt/mark/winder 对象图**（S4 加入；对象字段按 type-desc
   扫描；segment 对象 immobile，mark 后不搬移）；
6. **runtime 显式登记 roots**（当前异常/参数/symbol 表/端口等）。

### 3.1 活动段链

- 当前活动段链 = 根：`seg` 寄存器指向当前段；段头 `seg+0 link` 指向父段；
- 段头 GC 字段 `link`、`owner` 在扫描段时按值处理（owner 通常 0/immediate 或
  continuation）；
- 活动段本身在 immobile segment arena，不搬移，不需 forwarding。

### 3.2 跨段回溯（overflow 段）

当帧 `F` 的 `parent-off` 为 0：

- 当前段 `S` 不是栈底（`flags.bottom` 未置）：
  - 父段 `P = S.link`；
  - 父段中调用者帧偏移 `p_off = S.ur.parent-sfp`；
  - 调用点返回 PC `p_pc = S.ur.ret-addr`；
  - 以 `F' = P + p_off`、`pc = p_pc` 继续 §2.4 的扫描（该 PC 是父段 caller
    的 safepoint 返回点，code-map 描述父帧 live 槽）；
- 栈底段：扫描结束。

### 3.3 冻结段（S4 协作）

- 冻结段 `flags.frozen`、`owner` 指向 continuation；GC 标记阶段从
  continuation/prompt/mark/winder 可达图标记冻结段，清扫回收不可达冻结段；
- 冻结段的帧扫描使用其保存的 `resume-pc`/帧头 PC 链，与活动段同一 code-map；
- 冻结段只读，GC 不修改其帧槽？——不，若 continuation 被后续恢复前仍持有堆
  指针，from-space 对象会被搬移，因此**冻结段内的 value 槽必须被扫描并更新**
  （段 immobile 但槽内容可更新）；multi-shot resume 每次复制已更新的段内容。

---

## 4. Cheney 算法

### 4.1 触发与入口

- 分配快路径（每个 alloc 模板内联）：

  ```text
  ap + size <= lim ?  ; 无符号比较
    -> 成功：obj = ap; ap += size; 初始化 header/字段
    -> 失败：跳 per-function/per-site slow stub
  ```

- slow stub 满足 safepoint 契约后调用 runtime helper `sc_gc_alloc_raw`（内部 raw
  调用约定）：
  - helper 帧为 raw/no-root 帧（code-table 中同样有范围与 code-desc，§2.4 不扫描
    其槽）；
  - 传参：申请字节数 `size`（raw b64，8 字节对齐）放在 helper 帧 raw 参数槽；
  - 返回：新分配对象指针（raw heap pointer，tag 000）在 `rv`；
  - helper 内先尝试 GC 后分配：`gc_collect()` 后若 to-space 剩余不足则 fatal
    （退出码保留：scheme 分配失败使用独立 fatal code，例如 16）；
- slow stub 在调用 helper 前保存 live register-home vreg 到 site save 槽
  （若有），helper 返回后先把结果指针存入 result-save 槽/目标，再重载寄存器，
  继续初始化对象字段；期间 `ap/lim` 已更新到新空间。

### 4.2 collect 步骤

```text
1. helper 使用 raw 帧；scheme 无 callee-saved scratch，GC 自身只用 t0..t6 临时
   寄存器（R-ap/R-lim/R-ctx/R-seg/R-slim/R-sfp 固定角色在 helper 内保持不被破坏，
   rv 最终放返回值）
2. to_ap = ctx.to-start
3. Cheney 根扫描：
   - 按 §2.4 扫描活动栈帧调用 copy_or_forward_slot!
   - 扫描 globals/constants/extra-roots/context 固定 value 字段
   - S4：扫描 continuation/prompt/mark/winder 可达图（segment 不移动，
     只更新其中槽）
4. Cheney 扫描 to-space：
   - 从 scan = ctx.to-start 到 to_ap：
     obj = scan; header = mem[obj]; size = header[63:40]; type = header[39:16];
     desc = type_desc_table[type]; 按 kind/ptr-off/n-ptr 窗口逐 value 槽
     调用 copy_or_forward_slot!；
     scan += size;
5. 交换空间：
   ctx.from-start <-> ctx.to-start, from-end <-> to-end；
   R-ap = to_ap; R-lim = ctx.from-end(新 from-space 末尾)；
   ctx.gc-count += 1；
```

注意第 4 步扫描对象时，对象已在新空间；其 value 槽可能仍指向 from-space，需要
转发/更新。对象类型扫描：

- `header.size` 含 8B 头，按 8 字节对齐；`type` 查 `type-desc`（rodata）；
- `ptr-off` 是 payload 内 **word 下标**（0 对应 +8）；`n-ptr` 规则：
  非负固定 count；`-1` 动态由 size 推导；`-2` closure n-free=(size-16)/8；
  `-3` record fields=(size-8)/8；`-4` explicit 特殊类型（continuation/prompt/
  segment/winder/mark 等由显式扫描函数处理）；
- `value` 槽逐字读 tag 判定；`ptr` 槽无条件处理；raw 数据/bytes 跳过；
- `utf-string`/`utf-string-zero`/`bytevector` 不扫描；
- `symbol`: 扫描 name 字段（若 name 为堆字符串指针）；
- `closure`: 从 payload word 1 (`+16`) 扫 `n-free` 个 value；
- `vector`: 从 payload word 0 扫 `(size-8)/8` 个 value；
- `box`/`record`: 全字段 value；
- `segment`: immobile；不复制，只扫描段头 GC 字段与帧槽，或作为 continuation
  图的一部分单独处理。

### 4.3 转发/复制

`copy_or_forward(addr)`：

```text
若 addr 不在 [from-start, from-end)：非堆指针（例如已在 to-space）返回 addr
header_word = mem[addr]
若 (header_word & 1) == 1:              ; STOP-AND-COPY 临时转发标记
    return header_word & ~7             ; to-space 地址 8 对齐
size = header_word[63:40]
assert to_ap + size <= to-end
dst = to_ap; to_ap += size
memcpy(dst, addr, size)
mem[addr] = dst | 1                     ; 旧对象头改写为 forwarding 标记
return dst
```

- forwarding 标记低 3 位 `001` 只在 GC 期间的 from-space 头部字出现；GC 期间
  from-space 不再解释为正常对象头；GC 结束前 from-space 被废弃，下一轮 GC 时
  原 from-space 变 to-space 会被覆写，因此无需清理标记；
- 指针槽更新：`mem[slot_addr] = copy_or_forward(value)`；
- 所有根与对象字段扫描都使用同一 `copy_or_forward`，保证每个对象只复制一次；
- `ptr` 槽若值不在 from-space 且不在 to-space → fatal（堆损坏检测）。

### 4.4 静态常量策略（第一版简化）

- 第一版规定：**所有含指针/compound 常量都物化到 heap 并登记在常量 root 表**；
  rodata 只放 raw 数据/描述符/无 tag000 指针的 immediate 表。这样 `value` 槽中
  tag=`000` 的指针判定只需检查 `[from-start, from-end)` / `[to-start, to-end)`：
  落在 from-space 则转发复制，落在 to-space 或非 semispace 的 tag000 地址视为
  堆损坏（fatal）；
- 后续若引入只读静态字符串/符号对象（其地址在 rodata 且不在 semispace），
  再在 target/metadata 登记静态对象区间，并允许 `value` 槽 tag000 命中该区间时
  跳过复制且不报错。

---

## 5. 内存/对象布局与 ABI 增量

需要在 `compiler/abi/scheme.rkt` 新增并在文档同步：

```text
ctx 字段偏移常量（§1.2）
semispace A/B 常量（target.rkt + abi/scheme.rkt 登记）
code table 布局常量：entry bytes=32, start/end/code-desc/flags 偏移
safepoint/fatal 退出码：alloc-exhausted / heap-corrupt / invalid-tag
```

metadata 增量：

- `code_desc->rich-data` 已发射 code-map/code-desc/frame-layout；scheme emitter
  需从 S2 assign 的 safepoint 表填 `code-map-entry`（每个 site 一条，pc label =
  resume-pc-label，live-slots = assign 的 live slot 集合）；
- 新增 `scheme-code-table->rich-data`（rodata 表）与 label 列表；`code_desc`
  条目本身保持现有 64B 形状不变；
- code table 需覆盖所有 scheme 函数（含 runtime raw helper）以便 GC 从任意
  `SFP[0]` PC 查 code-desc/范围；如果从 helper 起步只扫描 caller，也要求 helper
  帧有合法 code-desc 供调试/验证，但扫描顺序可跳过 helper 槽。

---

## 6. 验收与压力测试

1. **强制小半空间**：测试模式/启动参数或编译期常量把 semispace 设为极小
   （如 16 KiB/64 KiB），运行分配循环触发上百次 GC，最后结果正确；
2. **存活对象图**：构造深层 pair 链/嵌套 closure/box 计数器，跨多次 GC 检查
   `car/cdr`、自由变量、box 读写值不变；对象地址变化但引用/字段全部更新；
3. **分段栈 + GC**：深递归跨多个段，且递归过程中分配触发 GC；每段帧/跨段 ur
   回溯扫描正确，返回结果正确；
4. **多模块/全局/常量 root**：模块 init 创建的 closure/global 对象在 GC 后仍
   可调用/读取；
5. **负例**：value 槽出现 tag 101..111、ptr 槽指向非法地址、分配耗尽均走
   明确 fatal 退出码；不得静默覆盖/挂死；
6. **确定性**：同一程序、同一 GC 触发序列（固定半空间/固定分配模式）产生相同
   live mask/code table 输出（runtime 地址除外）；
7. **性能基线记录**：记录分配/GC 次数与代码大小（不设硬阈值，防退化）。

## 7. 实现顺序（建议提交粒度）

1. ABI/context/semispace 常量 + boot 初始化 ctx/ap/lim + 全局/常量连续 root 表；
2. LIR/assign safepoint 表 + code-map/code-table 发射（无 GC，先校验元数据）；
3. GC 扫描器（栈回溯/code table lookup/对象 type-desc 扫描/Cheney）作为
   runtime helper，先用单元/宿主测试验证地址计算与 mask；
4. alloc slow path 接 GC + 强制小半空间 QEMU 压力测试；
5. S4 冻结段扫描/continuation 协作接入。
