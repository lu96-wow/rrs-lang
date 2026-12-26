# Scheme 完整定界延续设计（S4）

> 目标语义：**Racket 风格定界延续**（prompt/abort、普通与 composable
> continuation、frame-indexed continuation marks、`dynamic-wind`），在其上实现
> R7RS-small 的 `call/cc`、`call/ec`、`call-with-values`。
>
> 本文定义 S4 的目标对象布局、动态状态、捕获/恢复模式、GC 契约和分阶段落地顺序。
> 当前已落地的基础实现（全栈 snapshot capture/resume、独立 runtime/GC stack、
> prompt/abort MVP）仍是兼容起点。相关文档：`scheme-abi.md`、`scheme-gc.md`、
> `scheme-compiler.md`、`scheme-srt.md`。

## 0. 固定前提与兼容边界

- 不改变已冻结 ABI：24B frame header、`code_desc`、`gc_info`、`live_mask`、
  分段活动栈、stack-snapshot 帧区布局；
- 继续遵循 **9A 不共享**：active 段与 snapshot 禁止共享字节；每次 resume/compose
  复制到新的活动段；
- 继续遵循 **11B free list**：死段优先复用；静态 boot 段位于 arena 外，不进入 free list；
- GC、capture、restore、abort helper 继续运行在独立 **runtime/GC stack** 上；
  scheme 活动栈只通过显式 `(caller_seg, caller_sfp, gc_info)` 访问；
- 语言级控制错误最终抛 Scheme condition；当前条件系统未落地前可走明确 fatal exit，
  堆/栈/tag 损坏仍保持 fatal；
- 低层 `%capture-*` / `%resume-*` / `%make-*` 只作内部原语，公开 API 全部由
  `(scheme control)` 组合；
- **Racket 语义边界**：
  - `call/cc` 不是无边界的全栈跳转；它是**按 prompt tag 定界、不可组合**的
    continuation，应用时从**当前** continuation 上删到最近的同 tag prompt
    或最近的共享 continuation frame（两者取先到者），不调用 prompt handler；
  - `call-with-composable-continuation` 始终把捕获片段**拼接**到当前 continuation，
    不删除当前上下文；
  - continuation marks 是**按 continuation frame 索引**的（同一 frame 上同 key
    替换，不同 frame 可叠加），不是全局动态 extent 链；尾调用复用同一 frame，
    非尾位置表达式产生独立 continuation frame 语义；
  - `dynamic-wind` 的 before/after 在切换到/离开对应 extent 时执行，且转移必须可重入；
  - 每个线程/程序起始处存在 default prompt tag 的 root prompt，`call/cc` 和
    `abort-current-continuation` 的 default tag 不因“没有用户 prompt”而失败。

## 1. 分阶段总览

| 阶段 | 内容 | 验收重点 |
|---|---|---|
| S4.1 动态状态与对象 | ctx 扩展、typed prompt/mark/winder 对象与 GC scanner、continuation 动态状态字段、低层构造/访问原语、`(scheme control)` typed prompt 迁移 | GC 正确扫描/搬移；对象字段/动态根跨 GC；typed prompt 通过现有 prompt/abort 测试 |
| S4.2 frame marks / winders / barrier | 每帧 mark-map/frame-id 隐藏槽、`with-continuation-mark`/`dynamic-wind` 语义、prompt barrier 帧、delimited slice capture、abort 截断与 splice、shared-frame cutoff | marks 尾调用/非尾调用/捕获恢复；winders 转移；跨 prompt 捕获与恢复；跨段/GC/深栈复用（frame marks/winders、prompt barrier、delimited slice capture、abort 截断与 frame splice/cutoff 已落地；相对动态链拼接与公开包装继续） |
| S4.3 公开控制 API | `call/cc`、`call-with-composable-continuation`、`call/ec`、多值 bundle、`call-with-values`、根 default prompt/默认 handler、可选 tag、mark set API（已落地） | Racket prompt/continuation/marks/winders 用例；R7RS 语义用例；负例 trap 路径 |

prompt barrier 帧已落地（`%call-with-prompt` 建立 barrier 并由 mark/查询/capture/abort 使用）；
abort 已由 `%abort-to-prompt` 直接截断到匹配 barrier frame 并回收其上旧段，不再在 prompt
入口保存 `outer-k` 全栈 continuation。delimited apply 已通过 `sc_stack_apply` 落地
prompt barrier 截断、按 interned symbol `frame_id` 的 shared-frame cutoff、slice frame
splice、旧段回收与 composable 结果返回调用者；相对 prompt/winder 克隆链的完整拼接与
winder 转移与公开包装层已接入；S4.3 公开 API（root default prompt/默认 handler、
可选 tag、`values`/`call-with-values`、mark set 查询）及负例路径测试已落地。

## 2. 动态状态与核心对象

### 2.1 context 扩展

context 从 144B 扩展到 160B（S4.1 已落地）：

```text
+136 current_prompt      value：最内层 prompt 对象或 null
+144 current_winders     value：winder 对象链头或 null
+152 reserved_root       value：保留 value 根（固定初始化为 null）
```

- GC 在所有固定根之后按 `current_prompt`、`current_winders`、`reserved_root`
  顺序 `copy-or-forward`；
- continuation 捕获/恢复与 abort 必须同时保存/恢复 prompt/winder 相关状态；
- **没有** `current_marks` 动态根：continuation marks 是 frame-indexed，存在帧的
  隐藏 mark-map 槽中，见 §2.4；
- `scheme-srt/abi.srt` 同步镜像偏移；context size 常量改为 160；boot 初始化三个槽为 null。

### 2.2 continuation（type 9）

continuation 固定头 48B，尾部动态状态为 4 个 value 字段（S4.1 已落地）：

```text
+0   object header
+8   kind_flags          raw：bit0 call/cc | bit1 composable | bit2 escape
                              | bit3 full-boundary | bit4 delimited-boundary
+16  resume_pc           raw code label
+24  resume_gc_info      raw rodata ptr
+32  top_snapshot        value -> 顶部 stack-snapshot
+40  top_sfp_offset      raw
+48  prompt_chain        value：捕获 slice 内部的 prompt 链（相对链）
+56  winders             value：捕获 slice 内部的 winder 链（相对链）
+64  boundary_tag        value：定界 prompt tag；full 捕获为 null
+72  reserved_state      value：保留（当前为 null）
```

- `abi-continuation-dynamic-state-offset = 48`；
- `abi-continuation-capture-bytes = 80`；
- 尾部 4 个字段全部为 value，GC 继续扫描 `+48 .. size`；raw 位只在 `kind_flags`；
- **mark 不在 continuation 尾部**：marks 存在 snapshot 各帧的隐藏槽中，随帧复制/恢复；
- **relative prompt/winder chain**：captured prompt 对象只包含 slice 内的 prompt
  （即边界 prompt 之上的、tag 不同的内层 prompt），不含定界 prompt；winder 链截断到
  边界 prompt 的 `entry_winders`。恢复/拼接时把相对链挂到目标上下文的 prompt/winder
  链上，不能把原边界 prompt/原外层链整体写回；
- `boundary_tag` 用于应用时在当前 continuation 中查找最近的同 tag prompt；不要求原
  捕获时的 prompt 对象仍然存在。

### 2.3 prompt（type 10）

```text
+0   object header       type=10；size=64；可搬
+8   tag                 value
+16  handler             value（#f 表示默认 handler，语义见 §4.1）
+24  parent              value -> 父 prompt 或 null
+32  outer_k             value：保留（S4.1 过渡 abort 用；现公开 prompt 固定写 null）
+40  entry_winders       value：prompt 安装时的 winder 链（相对链的底部）
+48  reserved_value      value：保留（当前为 null）
+56  boundary_flags      raw：保留/边界状态位
```

- prompt 链用 typed 对象替代 Scheme list；`parent` 指向外层 prompt；
- GC `sc_gc_scan_prompt` 扫描 `+8..+48` 六个 value 槽，跳过 raw `+56`；
- 移除原设计的 `entry_marks` 字段：marks 是 frame-indexed，abort 截断 barrier 之上
  的帧即自动丢弃 prompt 内 marks，无需在 prompt 对象里保存入口 mark 链；
- `entry_winders` 仍是 abort/定界捕获时目标 winder 链的相对基准；
- S4.2 中 prompt barrier 帧的专用布局保存 prompt 对象，用于从活动栈定位边界；
  prompt 对象本身不保存 raw 段地址，因此 snapshot 恢复/组合后边界自动有效；
- 已落地：`%call-with-prompt` 专用 LIR/发射模板建立固定 32B barrier frame
  （slot0=prompt，`abi-prompt-barrier-frame-bytes=32`/`prompt-offset=24`），正常 wrapper
  safepoint 保留 call-return gc_info 描述 wrapper 帧，另发射 slot_count=1/slot0 live 的
  `prompt-boundary` gc_info 供 proc 帧 `return_gc_info` 使用；支持同段/跨段 overflow、
  GC 扫描与正常返回。

### 2.4 mark（type 14）与 frame-indexed continuation marks

mark 节点本身不可变：

```text
+0   object header       type=14；size=32；可搬
+8   key                 value
+16  val                 value
+24  next                value（同一 frame 的 mark-map 链或查询链）
```

GC `sc_gc_scan_mark` 扫描三个 value 槽。节点链共享尾部，同一 frame 内同 key 查最近节点。

**语义模型（必须按 Racket）**：

- continuation marks 附着在 **continuation frame** 上；`with-continuation-mark`
  修改的是当前 continuation 的 initial frame 的 mark map：
  - 同一 frame 上同 key 替换旧值，不产生重复项；
  - 不同 frame 可以有同 key，查询从内到外按 frame 顺序收集；
- `result-expr` 在 `with-continuation-mark` 的 tail position；
  - 若 `with-continuation-mark` 本身在当前函数/表达式 tail position，尾调用复用同一
    frame，mark 保留到 frame 返回；嵌套 tail `with-continuation-mark` 同 key 替换；
  - 若不在 tail position，必须表现为独立 continuation frame（例如由 compiler lowering
    生成受控的 mark/辅助 frame），使内层 mark 不泄漏到外层后续求值，且外层 mark 在
    mark 列表中仍作为另一 frame 的条目可见；
- 捕获/恢复/拼接时，marks 随 frame 字节一起复制/恢复；
- abort 到 prompt 截断 barrier 之上的帧，marks 随帧丢弃；
- 查询 `current-continuation-marks` / `continuation-mark-set->list` 时沿活动栈或
  snapshot 帧链逐帧读取 mark map，截断在目标 prompt barrier 处；返回不可变 mark set
  （可由 list/vector 表示）。

**ABI/编译器实现方式（S4.2，已落地）**：

- 每个 frame 由 compiler 预留两个隐藏 value 槽，紧跟在 ABI 参数槽之后：
  ```text
  slot 0             hidden closure-self
  slot 1..nparams-1  user params
  slot nparams       mark_map        value：当前 frame 的 mark map 或 null
  slot nparams+1     frame_id        value：interned symbol ID 唯一身份（可读名 `frame-<id>`）
  slot nparams+2 ... home 池（pre-frame 固定在 hidden aux 槽之后）
  ```
  - 24B frame header、`frame_size = align16(24+8*slot_count)` 公式和
    `live_mask` 机制不变；参数槽偏移 0..nparams-1 不变；
  - `mark_map` 是 GC value root，每个 safepoint 的 `live_mask` 都置位该槽；
  - `frame_id` 是 interned symbol ID 立即数（`(id << 3) | 101`，bss `frame_counter`
    存 symbol 编号字并每次 +8 生成），不追堆、不搬移，不需要写入 live_mask；符号编号
    通过 symbol 表映射到人类可读名（frame 编号约定 `frame-<id>`），`eq?` 即编号相等；
- metadata 暴露：
  - 动态调用已从 `code-desc.nparam` 读到目标 `nparams`，可直接算出目标隐藏槽偏移；
  - 栈帧遍历/查询需要每帧的隐藏槽基址：`gc_info` 48B 的保留字 +32 改为
    `aux_slot_base = nparams`（`abi-gc-info-aux-base-offset = 32`；仅启用保留字，
    `gc_info` 大小/偏移不变），当前帧本身由 emitter 编译期知道 `nparams`；
- 生命周期：
  - 新调用帧（call/call-direct/overflow 新段）：`mark_map=null`、`frame_id=fresh`；
  - 尾调用复用同一 continuation frame：把旧帧的 `mark_map/frame_id` 搬移到目标函数
    的隐藏槽（目标 `nparams` 可能不同；含参数 staging/overlap 与 tailcall overflow
    新段路径），不生成新 id；
  - 普通 return：隐藏槽随帧消失，无需 pop mark map；
  - capture/snapshot 复制 `[64, used)` 帧区自然包含隐藏槽；`mark_map` 指针随
    live_mask 被 GC 更新，`frame_id` 值原样复制，multi-shot/resume 后身份一致；
- `with-continuation-mark` 降低：
  - tail position：直接更新当前 frame 的 `mark_map`（同 key 替换），再 tail-eval body；
  - 非 tail position：调用受控 helper frame（在其 `mark_map` 上设置 mark，再对 body
    做 tail call，使 helper 的 frame_id/mark_map 经尾调用传递到 body），返回后 helper
    frame 消失；这样内层 mark 不泄漏，外层 mark 作为另一 frame 可见；
- 已落地：
  - pre-frame 将 home 池起点固定在 `abi-frame-aux-slot-count=2` 之后；每个
    safepoint 的 `live_mask` 固定包含 `mark_slot = nparams`；`gc_info +32` 写入
    `aux_slot_base = nparams`（`abi-gc-info-aux-base-offset`）；
  - 新调用帧（dynamic/direct call 与 overflow）初始化 `mark_map=null`、fresh
    interned symbol `frame_id`（bss `frame_counter` 每次 +8）；boot 为 `sc_start` 帧
    初始化隐藏槽（symbol id 1）；
  - 尾调用（含动态/直接和 overflow）通过 raw scratch 保存并搬运旧
    `mark_map/frame_id` 到目标 nparams 的隐藏槽，不生成新 id；
  - 原语 `%get-current-frame-marks` / `%set-current-frame-marks!` /
    `%get-current-frame-id` / `%current-mark-set-first`；`with-continuation-mark`
    宏用受控 lambda frame 实现 tail 替换/非 tail 独立 frame；`%mark-map-set` 保持
    per-frame key 唯一；
  - 测试覆盖 mark 可见/缺失、tail 替换、非 tail 不泄漏、尾调用循环保持 mark、
    tailcall 保持 frame_id/非尾调用 fresh id、捕获 continuation 在 GC 后恢复 mark_map；
  - 已落地 prompt barrier 截断（`%current-mark-set-first` 遇 `prompt-boundary` 停止）与
    delimited capture；S4.3 补 `%current-marks-bundle`（按目标 prompt tag 沿活动帧链
    收集 alternating key/val values bundle，可跨其他 tag barrier），其上实现
    `current-continuation-marks` / `continuation-mark-set-first` /
    `continuation-mark-set->list`；非 tail 更多表达式边界仍可继续扩充测试；
- 不能使用原设计中的“全局动态 extent mark 链 + body wrapper push/pop”作为最终语义。

### 2.5 winder（type 13）

```text
+0   object header       type=13；size=48；可搬
+8   before              value closure
+16  after               value closure
+24  parent              value -> 父 winder 或 null
+32  origin              value：clone 的原动态 extent winder；普通节点为 null
+40  depth               raw：链深度（空链为 0，单个 winder 为 1）
```

- winder 链持久共享尾部；`depth` 用于 O(depth diff) 求公共后缀；
- GC `sc_gc_scan_winder` 扫描 `+8/+16/+24/+32`（含 origin），跳过 raw depth(+40)；
- `%make-winder` 由低层原语构造并计算 `depth = parent==null ? 1 : parent.depth+1`；
- `dynamic-wind before thunk after` 正常路径：
  1. 调用 `before`（此时 winder 尚未安装，属于外层 extent）；
  2. 安装 `winder(before, after, current_winders, depth+1)` 到 `ctx.current_winders`；
  3. 调用 thunk；
  4. 弹出 winder（恢复 parent chain），再调用 `after`（此时已不属于该 extent）；
  5. 返回 thunk 的值；
- 控制转移（continuation/abort/compose）在切换栈前执行 winder 转移，且转移是一个
  可重入 loop：
  - 每次按当前 `ctx.current_winders` 与目标链计算公共后缀；
  - 离开：把 `ctx.current_winders` 设为 parent 后调用 `after`；
  - 进入：调用 `before` 成功返回后才把 `ctx.current_winders` 设为该 winder；
  - 若 `before`/`after` 内再次发生控制转移，已更新的 `ctx.current_winders` 让新的
    转移基于最新链重新计算，不会重复执行已离开/未进入的 winder；
- 定界捕获只保存边界 prompt 之上的相对 winder 链（尾部接到
  `P.entry_winders`）；应用时把相对链拼接到当前目标 prompt 的 winder 基准上，再做
  winder 转移；不能把捕获时的完整外层 winder 链直接覆盖目标上下文；
- 已落地 `%make-winder` 深度计算、`dynamic-wind` 宏（正常 before/install/thunk/pop/after）、
  `(scheme control)` 中单状态机 `%wind-step` 可重入转移（找公共后缀 → leave after →
  enter before）；abort 在 resume 前按 prompt `entry_winders` 转移；测试覆盖正常
  1-2-3 顺序与嵌套 winder abort 的 1-2-3-4 after 顺序；
- 已落地 delimited capture 中的相对链：capture helper 在 slice 内克隆内层 prompt 链，并把
  clone prompt 的 `entry_winders` 重映射到相对 winder clone 节点（或 null 基线）
  （底部 parent=null）并克隆 slice winder 节点（parent=null、重算相对 depth），在 GC
  分配后从扫描槽/barrier frame 重新加载被移动的 tag/prompt 指针；
- 转移由 `(scheme control)` 层或 helper 完成，目标 continuation 与链保存在调用者帧槽/
  临时根中受 GC 保护；低层 `%resume-continuation` 只负责最终栈切换，公开
  call/cc/composable 包装层基于 `%continuation-winders` 做转移规划并已落地。

## 3. Prompt barrier、捕获与恢复

### 3.1 Prompt barrier 帧标记

- `%call-with-prompt` 是专用 LIR/发射模板（不是普通 closure 函数），进入时在活动栈上
  建立**专用 barrier frame**（普通 24B scheme frame header，但槽布局由该模板固定）：
  - slot 0 = 当前 prompt 对象（type 10）；
  - 该 frame 不是普通 closure frame，因此 slot 0 不与 hidden closure-self 约定冲突；
  - barrier frame 的 `return_pc` 指向 wrapper 的返回后清理 label，`return_gc_info`
    描述 wrapper 调用者状态（用于 GC 继续回溯）；
- 调用 `proc` 的 call site 使用新的 `gc_info.site_kind`：
  `abi-gc-info-site-kind-prompt-boundary = 6`；
- 从当前 safepoint 沿活动帧链回溯时，每一帧用子帧的 `return_gc_info` 描述父帧；
  当某个 `return_gc_info.site_kind == prompt-boundary` 时，其描述的父帧就是
  barrier frame；通过该 frame 的 slot 0 取得 prompt 对象；
- 同一 metadata 规则同时支持：
  - 找最近匹配 tag 的 prompt 边界（delimited capture / abort）；
  - 按 tag 查找到目标 prompt 对象后，沿活动栈定位对应 barrier frame；
  - snapshot 复制/恢复/拼接后重新定位，不依赖 raw 段地址；
- barrier frame 的 live_mask 必须包含 slot 0，使 prompt 对象是正常 GC root。

### 3.2 捕获模式

1. **full capture**（低层内部能力，保留）：
   - 从当前 safepoint 复制到 boot bottom sentinel，snapshot 链底 `flags.bottom=1`；
   - 用于低层 `%capture-continuation` 和需要完整程序续延的内部场合；
   - `kind_flags` 置 `full-boundary`，`boundary_tag=null`，prompt/winder 动态字段保存
     捕获时完整根（仅作为低层兼容行为；公开 API 不使用 full 捕获）。
2. **delimited capture**（S4.2）：
   - 输入目标 prompt tag；沿帧链按 tag 找到**最近匹配**的 barrier frame，允许跨越
     其他 tag 的 prompt barrier；
   - 只复制匹配 barrier frame **之上**的帧（不包含边界 frame 本身）；
   - 切片只复制边界 barrier 之上的帧（不包含 boundary frame 本身）；最低被复制帧
     （barrier 的直接子帧）在 snapshot 副本中的 `parent_offset` 置 0；底 snapshot：
     `flags.bottom=0`、`flags.cut` 位置位（`abi-snapshot-flag-cut=4`，与 bottom=2 不冲突）、
     `link=0`；
   - 若最低被复制帧位于 boundary segment 本身，则底 snapshot 只复制该段 cut 之上的帧区
     并将下方未用字节清零；若最低帧位于子段，则底 snapshot 为该子段快照且不再包含
     boundary segment；
   - snapshot 头 reserved 字（+56，`abi-snapshot-cut-sfp-offset`）在 `flags.cut` 置位时
     保存 `cut_sfp_offset`（最低被复制帧在底 snapshot 内的偏移），否则为 0；
   - continuation 记录 `boundary_tag`、slice 内相对 prompt 链（内层、tag 不同的
     prompt 对象链）和相对 winder 链（截断到边界 prompt `entry_winders`）；
   - mark 链不单独记录：副本帧的 mark_map 槽已随帧复制；
   - snapshot 与 active 严格不共享字节；原 active 栈不修改；
   - GC 扫描 snapshot 链遇到 `flags.cut` 时在边界帧停止，不沿 `link` 越界。

### 3.3 恢复模式

1. **full replace**（低层底层能力）：
   - restore helper 在 runtime stack 上先回收旧活动段，再恢复完整 snapshot chain；
   - bottom snapshot 恢复进静态 boot 段，free list 优先复用。
2. **delimited / non-composable continuation 应用**（S4.2）：
   - 目标：在当前 continuation 中找到边界：
     - 最近一个 tag 等于 continuation `boundary_tag` 的 prompt（在当前上下文中找，
       **不是**要求捕获时的原 prompt 对象还在）；
     - 或当前与捕获 continuation 的最近共享 continuation frame（按 `frame_id` 比较）；
     - 两者取在栈上先到者；若都没有匹配，走语言级错误/fatal（不再静默回到原边界）；
   - 丢弃当前 continuation 中位于切点之上的帧；回收不再活跃的整段到 free list；
   - 若切点是当前 prompt barrier，则不调用该 prompt handler；若切点是共享 frame，则保留
     该 frame 身份与当前帧状态；
   - 把捕获 slice 中**共享 frame 之上**的帧（unshared portion）恢复/拼接到切点之上：
     - 最低 slice 帧的 `return_pc` 改为恢复点/切点返回 label；
     - 最低段 `ur.ret-addr`/`ur.parent-sfp` 指向切点；
     - 旧调用者之上不再需要的包装帧所在段回收；
     - 若顶帧就是共享 frame，则保持当前共享帧槽并在其上恢复 `resume_pc`/metadata；
   - 先按 winder 链执行 current→target 转移，再安装拼接后的相对 prompt/winder 链；
   - multi-shot：每次应用都从 snapshot 复制到新活动段，snapshot 不变；
   - 已落地：`%resume-delimited-continuation` / `%resume-composable-continuation` 经
     `sc_stack_apply` 完成当前栈扫描（同 tag barrier 或按 symbol frame_id 合并单调链找
     shared frame）、frame 级 splice、fresh segment 恢复、旧段回收与 bottom underflow
     rewiring；4 参数 `%apply-delimited-continuation` / `%apply-composable-continuation`
     由 `(scheme control)` 传入预拼接的动态链；相对 prompt/winder 链通过 Scheme 侧
     `%splice-winders` / `%splice-prompts` 挂接到目标 base，并由 `%wind-step`（按
     winder origin 动态身份比较）完成可重入转移。
3. **abort 到 prompt**（S4.2）：
   - 中止当前 continuation 到最近匹配 tag 的 prompt barrier，保留该 barrier frame 及
     其下方栈；
   - 丢弃/回收 barrier 之上的旧帧所在活动段；
   - 不恢复被 abort 的 slice；
   - 执行 current winders → `P.entry_winders` 转移；
   - 恢复 prompt 链 = `P.parent`，winders = `P.entry_winders`；marks 随截断帧自动丢弃；
   - 在 prompt 外（tail position wrt `call-with-continuation-prompt`）调用 handler；
   - 已落地：`%abort-to-prompt` 内联发射调用 `sc_stack_abort` helper；helper 在 runtime
     stack 上按 `return_gc_info.site_kind=prompt-boundary` + prompt.tag 找最近匹配 barrier，
     直接截断到 barrier 的返回目标并回收其上 arena 段（barrier 在溢出段首帧时经 underflow
     记录返回父段并回收 barrier 所在段）；prompt 入口不再做 full capture；
4. **composable splice**（S4.2）：
   - 不删除当前 continuation；保留调用 `(k v)` 时当前活动栈中调用者帧及其下方栈；
   - 在当前调用者之上恢复 captured slice 的全部帧：
     - 最低 slice 帧的 `return_pc` 改为 continuation 应用点的返回 label；
     - 最低段 `ur.ret-addr` = 该返回 label，`ur.parent-sfp` = 调用者帧偏移；
     - 最低段 `link` = 调用者所在段，而不是 boot/0；
     - 调用者之上不再需要的旧帧（invoke 包装帧）所在段回收进 free list；
   - slice 正常返回时通过 underflow/splice link 回到调用者 continuation，结果作为
     `(k v)` 的返回值；
   - 动态状态：按 current→captured 相对链执行 winder 转移；prompt/winder 链把 slice
     内的相对链挂到当前上下文，不覆盖当前外层；marks 随拼接帧携带；
   - multi-shot：每次 compose 都从 snapshot 复制到新的活动段，snapshot 不变。

## 4. Prompt / marks / winders 与控制操作语义

### 4.1 prompt 与 abort

- prompt 安装（`call-with-continuation-prompt proc [tag handler args...]`）：
  - 默认 tag 为 `default-continuation-prompt-tag`；
  - `handler` 为 `#f`/省略时使用默认 handler：接受单个 abort thunk 参数，并
    **重新安装同一 tag 的 prompt 后调用该 thunk**（即默认 handler 等价于
    `(call-with-continuation-prompt thunk tag #f)`）；
  - 保存旧 `current_prompt`、旧 winders 到新 prompt 对象；
  - 修改 `ctx.current_prompt` 为 `prompt(tag, handler, parent=old, outer_k=null, entry_winders)`；
  - 建立 prompt barrier frame 后调用 `proc`；abort 直接截断到该 barrier，不依赖 `outer_k`；
  - `proc` 正常返回：恢复 `ctx.current_prompt = parent`，返回结果（多值阶段返回全部值）；
- `abort-current-continuation tag v ...`：
  1. 从 `ctx.current_prompt` 链找第一个 `eq?` tag 匹配的 prompt P；无匹配走
     `%no-matching-prompt`（当前 fatal exit 19，条件系统落地后改 Scheme 异常）；
  2. 目标状态：prompt 链 = P.parent，winders = P.entry_winders；marks 由 barrier 截断
     自动丢弃；
  3. 执行 current winders → P.entry_winders 的离开转移（post thunks），再通过
     `%abort-to-prompt` 截断到 P 的 barrier 并把 abort 值送到 `%call-with-prompt`
     返回点；截断同时回收被丢弃的 arena 段并收缩当前段 `used`；
  4. 在 P 之外（tail position wrt `call-with-continuation-prompt`）调用 `P.handler`；
     `handler` 为 #f 时按默认 handler 规则；
  5. 参数按多值规则交付（S4.3）；handler 的结果作为 `call-with-continuation-prompt`
     的结果返回；
- root prompt：编译器为入口合成 `sc_root_thunk`/`sc_start` 包装，默认模块初始化完成后
  以 `(scheme control)` 的 `%run-under-root-prompt` 安装 default tag 的 root
  prompt/barrier 再运行 `main`；abort/call/cc/composable 的 default tag 总能找到该
  prompt；对未安装过的其他 tag 才走无匹配错误（`abi-exit-no-prompt = 19`）。

### 4.2 marks 操作

- `with-continuation-mark key val result-expr`：
  - key/val 先在旧 mark 状态下求值（其内部 marks 不会泄漏到后续求值）；
  - result-expr 在当前 continuation frame 的标记下求值；同 frame 同 key 替换；
  - tail position 的 `with-continuation-mark` 直接更新/复用当前 continuation frame；
  - 非 tail position 的 `with-continuation-mark` 必须拥有独立 continuation frame 语义
    （编译为受控 frame/辅助调用或等价 mark layer + 正确 tail/frame 边界），使内层 mark
    在离开后消失、外层 mark 仍作为另一 frame 可见；
- `current-continuation-marks [tag]`：返回当前 continuation 到指定 prompt tag（默认
  default-continuation-prompt-tag）的 mark set；实现用 `%current-marks-bundle` 按目标
  tag 遍历活动帧链（遇到匹配 tag 的 prompt barrier 停止，其他 tag barrier 跳过继续），
  返回 **type 21 `mark-set` 普通单值对象**（payload alternating `key val ...`，size=16+8*count，
  GC 复用 values 显式 scanner 扫描 +16..size）；它不是 values bundle；
- `continuation-mark-set-first mark-set key [none]`：沿 mark set 从内到外找第一个匹配，
  缺省返回 `none`（默认 `#f`）；
- `continuation-mark-set->list mark-set key`：按 frame 从内到外返回同 key 的所有值列表；
- continuation capture/resume/compose 按帧携带 mark_map；abort 丢弃 barrier 之上的帧
  与 marks；marks 不需要 continuation 动态状态字段。

### 4.3 winders / `dynamic-wind`

- `dynamic-wind before thunk after`：按 §2.5 正常路径实现；
- continuation/abort/compose 应用前统一调用 winder 转移函数：
  - 非可组合 continuation 应用：current → 拼接后的目标 winders（截断/拼接相对链）；
  - abort：current → `P.entry_winders`；
  - composable continuation 应用：current → 当前 + captured 相对 winder 链；
- 转移 thunk 抛出的 abort/continuation 会基于当前已更新链递归/重新进入转移循环；
- 捕获 continuation 时只保存边界内的相对 winder 链，不复制 winder 节点外层尾部。

## 5. call/cc、escape continuation 与多值

### 5.1 call/cc（Racket 定界、不可组合）

- 公开 `call/cc` / `call-with-current-continuation` 已落地；支持 `(call/cc proc)` 与
  `(call/cc proc tag)`（默认 `default-continuation-prompt-tag`）；有匹配 prompt（含 root
  prompt）时走 delimited capture/apply，只有自定义 default 路径缺少 root prompt 时才保留
  full capture/resume fallback；捕获调用通过 identity 包装非尾调用，保证立即调用捕获的
  continuation 仍落到原 capture frame；
- 捕获：用 `%capture-delimited-continuation` 按 tag 找最近匹配 prompt barrier，捕获
  到该 barrier 之上（已落地底层原语与 slice/cut/相对链）；`proc` 经非尾 identity 包装
  调用；返回 Scheme closure 包装低层 continuation 对象（kind_flags 置 callcc，非
  composable），closure 是 rest lambda，可接受零/单/多值（最多 8 个余下实参）并打包为
  values 交付；公开包装/应用 splice 已落地；
- 应用闭包时（多值参数 S4.3 已落地）：
  1. 在当前 continuation 中找最近同 tag prompt，或最近共享 continuation frame
     （按 `frame_id`），取先到者；没有则语言级错误；
  2. 执行 current winders → 目标 winders 转移；
  3. 不调用任何 prompt handler；丢弃切点之上的当前帧，把捕获 slice 的 unshared 部分
     拼接到切点之上（§3.3.2）；
  4. 以提供的值恢复 `resume_pc`；
- 不要求捕获时边界 prompt 对象仍存在；捕获的 boundary_tag 可与当前同 tag prompt
  匹配（Racket `in-other-prompt` 语义）；
- 闭包身份是普通 closure；低层 continuation 对象仅由 closure 持有。

### 5.2 composable continuation 与 escape continuation

- `call-with-composable-continuation proc [tag]`：
  - 已落地 1/2 参数版本；按 tag 捕获并拼接相对动态链；
  - 应用时始终把 captured slice 拼接到当前 continuation（§3.3.4），不删除当前帧；
  - 支持 multi-shot；若 barrier 位于当前到目标 prompt 之间且无法拼接则语言级错误
    （continuation barrier 机制后续如需再引入）；
- `call/ec` / `call-with-escape-continuation`（已落地，支持零/单/多值交付）：
  - 实现为 fresh unique prompt tag + abort；
  - handler 直接返回 abort 值给 `call/ec` 调用者；proc 不在 tail position；
  - 不捕获、不持有 snapshot chain；应用时只执行 winder 转移 + 栈截断 + abort 交付；
  - 离开 `call/ec` 动态 extent 后调用 escape continuation 因无匹配 prompt 走错误。

### 5.3 多值与 call-with-values

- S4.3 已落地 `values` 类型对象（type code 20，显式 scanner 路由；type_desc_table 为
  1-based 连续表，并为保留的 15..19 类型码补占位 descriptor，mark-set 为 21）：
  ```text
  +0  header（size=16+8*count words，type=20）
  +8  count raw：payload value 个数（即 bundle 的 values-count）
  +16 values...（全 value 槽，按 payload count 个 word）
  ```
- 约定（已落地）：
  - 单值继续直接使用 `R-rv`；
  - 多值用 `values` bundle 对象传递；`(values x)` 归一化为 `x`；
    `(values)` 为零值 bundle（count=0）；`(values a b ...)` 最多 8 个参数
    （由 rest lambda 上限决定）构造 `%make-values-2..8`；
  - continuation 应用、abort handler、prompt handler 与普通返回值保持一致：
    bundle 原样交付，由接收方经 `%invoke-with-value` 按 count 解包调用；
  - `call-with-values producer consumer`：调用 producer，若结果为 bundle 则按 count
    展开调用 consumer（0..8），否则作为单值调用；arity 不匹配走 runtime arity trap；
  - 可变参数 lambda 上限 `abi-max-extra-args = 8`：函数布局为 self + required +
    extra-args(8) + argc(tagged fixnum) + rest list，`code-desc +32` 存 arity flags、
    `+40` 存最小 nparam；公开 `values`、continuation closure、`abort-current-continuation`
    等都用 rest lambda 实现；
- 多值 bundle 是普通可搬堆对象；GC 显式扫描 `+16..size` payload value 槽；
- 多值不影响 24B frame header/调用约定；只在返回/交付边界解释；
- **单值上下文语义（按 Racket）**：`values` 不是普通数据对象。parser 在源语言单值上下文
  ——函数/原语 callee 与实参、`if` test、`set!` RHS、`#%define-values` RHS、程序入口
  `main` 返回——插入 `%single-value` 检查；若结果落到 count=0 或多值 bundle，走
  `sc_trap_result_arity`（`abi-exit-result-arity = 20`）。`(values x)` 归一化为 `x` 可正常
  通过；`begin` 非末表达式按 Racket 语义允许丢弃任意值数；lambda 体/producer 体/if 分支/
  `dynamic-wind` thunk/prompt proc/handler 返回继承外层上下文 arity；
  `call-with-values`、`dynamic-wind`、`call/cc`/composable/abort/prompt handler 的 bundle
  内部传输只在受信的 `(scheme control)` 模块内进行，该模块不插入单值检查；其他用户模块
  不能把 `(values 1 2)` 绑定到 let、作为单实参或 if test 而不 trap。

## 6. 编译器 / 运行时落地接口

### 6.1 低层原语（全部内部 `%`）

已落地（S4.1）：

- 动态状态：`%get-current-prompt` / `%set-current-prompt!`、
  `%get-current-winders` / `%set-current-winders!`；
- 对象构造/访问（emitter/lower-lir 按固定布局分配，带 alloc safepoint metadata）：
  `%make-prompt`、`%prompt-tag/handler/parent/outer-k/entry-winders`、
  `%make-mark`、`%mark-key/val/next`、
  `%make-winder`/`%make-winder-clone`、`%winder-before/after/parent/origin/depth`；
- continuation：`%capture-continuation`（full）、`%capture-delimited-continuation`（tag
  定界 slice）、`%resume-continuation`、`%continuation-winders`、
  `%continuation-prompt-chain`、`%continuation-boundary-tag`（只读动态状态，供转移规划）；
- frame marks：`%get-current-frame-marks` / `%set-current-frame-marks!`、
  `%get-current-frame-id`、`%current-mark-set-first`（当前 continuation 上首个 key，
  沿帧 metadata `aux_base` 回溯，遇到 zero gc_info、栈底或 prompt-boundary 即停止）；
- winders：`%make-winder` 深度计算、`%winder-parent`/`%winder-depth` 对 null 返回
  null/0、`dynamic-wind`/`with-continuation-mark` 默认语法宏；
- prompt barrier：`%call-with-prompt`（专用 LIR/发射模板，建立 32B barrier frame
  slot0=prompt，并发射 slot_count=1 的 `prompt-boundary` gc_info）；
- abort：`%abort-to-prompt`（发射模板调用 `sc_stack_abort` helper，直接截断到匹配
  barrier frame、回收旧段并通过 barrier 返回点交付值）；
- delimited apply：`%resume-delimited-continuation` / `%resume-composable-continuation`
  （发射模板调用 `sc_stack_apply` helper，切点扫描、slice 复制 splice、旧段回收、
  composable caller 返回重接）；
- 错误：`%no-matching-prompt`（trap exit 19）、`%arity-error`（trap exit 13）。
- S4.3 低层原语：`%make-values-0` / `%make-values-2..8`、`%values?`、`%values-count`、
  `%values-ref`（越界 trap type）、`%single-value`（单值上下文 result-arity 检查）、
  `%mark-set?`/`%mark-set-count`/`%mark-set-ref`、`%current-marks-bundle`（LIR
  `sl-marks-bundle`，分配 type 21 mark-set + 动态 size + GC safepoint）。

已无 S4.3 剩余原语；Scheme condition/异常系统（`raise`/`guard`/条件对象）按 §0 兼容
边界仍是独立后续项，控制错误当前统一走确定 fatal exit。

### 6.2 编译器/后端

- `parse.rkt`：加入核心形式/原语 arity（values/mark-set/single-value/arity-error）；
  `lambda` 支持 dotted/rest 形参（共享 macro phase-expand 同步支持）；在用户模块单值
  上下文自动插入 `%single-value`（受信 `(scheme control)` 模块豁免）；
- `lower-lir.rkt`：构造/访问原语走 `sl-obj-alloc`/`sl-prim`；对象分配复用
  safepoint/live-mask；`%make-values-*` 降为 values object alloc+field stores；
  `%current-marks-bundle` 降为 `sl-marks-bundle`（alloc safepoint 动态 size）；
  `with-continuation-mark` 按 tail/非 tail 语义降为 frame mark ops；
- `analyzer.rkt`：新原语 effects（读写动态状态/trap/alloc/读写 frame marks）；
- `pre-frame.rkt` / `pre-emit.rkt` / `pre-compile.rkt`：为构造 prompt/winder/mark/
  values/marks-bundle 的 alloc site 生成精确 live 集合与最终 live mask；新 site kind
  进入 `gc_info`；variadic closure code-desc
  arity flags/min-nparam 与 argc slot、call/tailcall arity 检查/传参路径已实现；
- 入口包装：`parse.rkt` 识别 `(scheme control)` 的 `%run-under-root-prompt` 并记录在
  `sc-program-entry-wrapper`；`lower.rkt` 合成 `sc_root_thunk` 并在模块 init 之后由
  `sc_start` 以 root prompt/barrier 包裹 `main`；
- S4.2 帧隐藏槽：为每帧分配 mark_map/frame_id 隐藏 value 槽并纳入 metadata/搬运
  模板（call/tailcall/overflow），不改 24B frame header；
- `srt/gc.srt`：
  - prompt/winder/mark 显式 scanner（已落地）；
  - continuation 扫描四个动态 value 字段（已落地）；
  - context 三个 value 根扫描（已落地）；
  - snapshot `flags.cut` 扫描停止条件（S4.2）；
  - restore helper full/delimited/composable 参数化、shared-frame/splice、旧段回收（S4.2）；
  - abort helper `sc_stack_abort` 定位 barrier、截断帧、回收旧段并返回目标返回点（S4.2 已落地）；
  - apply helper `sc_stack_apply` 参数化支持 delimited barrier/shared-frame cutoff 与
    composable splice（S4.2 基础路径已落地）；
  - capture helper 帧链回溯到 prompt boundary 的扫描（使用显式 gc_info）（S4.2）；
- 保持 srt helper 在 runtime/GC stack 上运行，静态预算继续编译期校验。

## 7. GC / 资源不变量

1. prompt/winder/mark/continuation/stack-snapshot 都是普通可搬堆对象；显式 scanner
   按各自 value 字段清单扫描，raw 字段永不扫描；
2. `ctx.current_prompt/current_winders/reserved_root` 是固定 value 根，GC 后更新；
3. continuation 动态状态与 snapshot 帧槽（含 frame-hidden mark_map）中的堆指针在 GC 时
   全部更新；
4. active/snapshot 禁止共享字节；composable splice 也只从 snapshot 复制；
5. restore/compose 在 runtime stack 上先回收可回收旧段，再从 free list 复用；
   静态 boot 段永不进入 free list；
6. winder 转移、marks 链和 prompt 对象不得依赖 raw 栈地址持久化；boundary 由
   metadata + barrier frame slot 定位；shared-frame 用 `frame_id` 值；
7. continuation 应用/abort 不触发 GC 的最终切换段保持无分配、无 GC；此前需要分配的
   包装/值对象（包括 spliced 相对 prompt/winder 节点）必须在 Scheme 栈/帧槽中保持可达。

## 8. 测试与验收矩阵

- 对象/GC host + QEMU：
  - prompt/winder/mark 对象分配、显式 scanner、GC 搬移更新（S4.1 已覆盖）；
  - ctx 三个根与 continuation 四个动态字段跨 GC 存活；
  - snapshot `flags.cut` 不越界扫描（S4.2）；
- marks：
  - 嵌套 key 覆盖/多 key/退出恢复；tail 与非 tail `with-continuation-mark`；
  - 同 key 同 frame 替换与不同 frame 叠加；body 内尾调用可见；
  - capture/resume 恢复 frame mark；abort 丢弃 prompt 内 marks；composable 拼接 frame mark；
- winders：
  - 正常 before/thunk/after 顺序；嵌套退出/进入顺序；
  - abort/call-cc/composable 跨界转移；before/after 内再次控制转移；
  - 与 GC、深栈、跨段组合；相对链拼接而非覆盖；
- prompt/abort：
  - typed prompt、同 tag 取最内层、嵌套 handler、无匹配错误、默认 handler/root prompt；
  - prompt barrier 切片不包含边界以下帧；abort 后 handler 在 prompt 外；
- composable continuation / call/cc / call/ec：
  - call/cc 跨不同 prompt 应用、shared-frame cutoff、escape、reentry；
  - composable 应用后结果回到调用者、multi-shot、跨段/GC/深栈；
  - winders/marks/prompt 组合；多值交付与消费、非法边界/单值上下文错误；
- 负例：非法 continuation kind、失效/无匹配 prompt、非法动态状态对象均走确定错误/fatal
  路径，不能误扫或继续执行。

## 9. 当前实现状态与迁移顺序

已落地：

1. context 扩展为 160B（prompt/winders/reserved value 根）与 srt/boot/GC 根扫描；
2. continuation 动态尾部扩展为 4 个 value 字段（prompt/winders/boundary_tag/reserved，
   capture 80B），full capture 写 `full-boundary` flag，resume 恢复 prompt/winders；
3. prompt(10)/winder(13)/mark(14) ABI 布局、GC 显式 scanner、`abi-gc-info-site-kind-prompt-boundary=6`；
4. 低层构造/访问原语和动态状态原语；`(scheme control)` 已从 Scheme list prompt 迁移到
   typed prompt 对象；QEMU 覆盖对象/字段跨 GC 与既有 prompt/abort；
5. **frame hidden `mark_map`/`frame_id` 槽**：原始 frame 槽布局、call/direct-call/overflow
   初始化、tailcall/tail-overflow 搬运、boot 初始化、`gc_info+32 aux_slot_base`、
   隐藏槽 live_mask root；
6. **frame-indexed continuation marks**：per-frame mark map、`with-continuation-mark`
   tail/非 tail 语义、`%current-mark-set-first`、`%mark-map-set`、`%get/set-current-frame-marks!`、
   `%get-current-frame-id`；capture/GC 后 mark 恢复；
7. **winder 动态语义**：`dynamic-wind` 宏、`%wind-step` 单状态机可重入转移、abort
   after/before 转移、`%continuation-winders` 只读访问器；
8. **prompt barrier 与 delimited slice capture**：`%call-with-prompt` 专用 LIR 与
   barrier frame、prompt-boundary gc_info、`%capture-delimited-continuation`（统一 9 参数
   capture helper：mode/tag_value/tag_slot 跨 GC 保活）、`flags.cut`/`cut_sfp_offset`、
   GC 扫描 cut 停止、相对 prompt/winder 克隆链、`%continuation-prompt-chain`/
   `%continuation-boundary-tag` 访问器、mark 查询在 barrier 截断；测试覆盖 barrier GC/
   跨段、mark 截断、嵌套 prompt/winder 相对链跨 GC 与无匹配 prompt trap；
9. **abort barrier 直接截断**：`%abort-to-prompt` + srt `sc_stack_abort` helper；沿帧 metadata
   找最近匹配 tag 的 barrier，同段/跨段回收被丢弃段、收缩 barrier 所在段 `used`，
   barrier 在溢出段首帧时经 underflow 记录返回父段；`(scheme control)` 不再在 prompt
   入口做 full capture；测试覆盖同段/跨段/溢出 barrier 截断、旧段回收、marks 丢弃、
   winder after 内重入 abort 与无匹配 trap；
10. **delimited apply / composable splice 基础路径**：`sc_stack_apply`（13 参数）实现
    当前 continuation 扫描、同 tag prompt barrier 截断、按 interned symbol `frame_id`
    单调链合并的 shared-frame cutoff、仅复制 unshared slice 到 fresh segments、旧段回收、
    bottom segment underflow 重接；`%resume-delimited-continuation` /
    `%resume-composable-continuation` 发射模板接入；测试覆盖跨 prompt apply、shared top
    frame 保留与 composable splice 返回调用者；
11. **相对动态链 splice 与公开控制基础包装**：winder size 48 + origin 动态身份、capture
    prompt `entry_winders` 相对链重映射、Scheme `%splice-winders`/`%splice-prompts`/
    `%wind-step` origin 比较、4 参数 apply 原语；公开 `call/cc`（有 prompt 走 delimited，
    无 prompt 走 full fallback）、`call-with-composable-continuation` 两参版、`call/ec`/
    `call-with-escape-continuation`；测试覆盖公开 call/cc、composable、call/ec 以及嵌套
    prompt/winder 相对链 splice + 转移。
12. **S4.3 可变参数与多值**：dotted/rest lambda（`abi-max-extra-args=8`）与 code-desc
    arity flags/min-nparam、variadic call/tailcall/direct-call/overflow 传参；`values`
    type 20（GC 显式 scanner、占位 descriptor 保持 type_desc_table 连续）、
    `%make-values-0/2..8`、`%values?`/`%values-count`/`%values-ref`；公开
    `values`/`call-with-values`、continuation/abort/handler 多值交付。
13. **root default prompt/默认 handler 与可选 tag**：compiler-synthesized entry wrapper
    在模块初始化后安装 root prompt/barrier；handler=#f 默认 handler；公开
    `call-with-continuation-prompt` 1/2/3 参数、`call/cc`/`call-with-current-continuation`
    可选 tag、`call-with-composable-continuation` 1/2 参数、`call/ec` 多值交付；立即调用
    捕获 continuation 使用非尾 capture frame 保护。
14. **mark set API**：`%current-marks-bundle` LIR/template（按目标 prompt tag 收集活动帧
    mark map，跳过其他 tag barrier，动态 size **type 21 mark-set** 分配 + GC safepoint）；
    公开 `current-continuation-marks`、`continuation-mark-set-first`、
    `continuation-mark-set->list`；mark set 不是 values bundle。
15. **单值上下文与负例**：`%single-value` 检查在用户模块 call 操作数/实参、`if` test、
    `set!`/define RHS 与 main 返回生效（exit 20）；`dynamic-wind` 多值 thunk 走受信
    `%dynamic-wind` 包装；`begin` 非末表达式保持 Racket 的任意值数丢弃语义；负例覆盖
    let 绑定多值/零值、if test 多值、实参多值、main 返回多值、无匹配 prompt tag、错误
    consumer arity、未知 tag call/cc；QEMU 覆盖多值/mark-set 跨 GC；文档同步完成。

S4.3 收尾后仍属独立后续项（非延续阻塞项）：基础数据类型（string/symbol/vector/
bytevector/hash 等，先行）、Scheme condition/异常系统（`raise`/`guard`/条件对象，设计见
`design/scheme-exceptions.md`）、对象类型/标准库/数值塔/端口、`scheme -> rt` FFI。
