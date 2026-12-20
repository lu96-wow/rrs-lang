;; 通用平台入口：只建立 rt ABI 所需的固定寄存器，然后跳到 bind-rt-entry。
;; 首帧/段头/arena/heap 由编译器的 static boot data 填好；
;; s8/s9 直接取 (layout-label arena-end)/(layout-label heap-end)，
;; 不在 asm 里写死大小，也不暴露内部 label chain。
(module rt.boot asm
  (label start)

  (la   s7  (layout-label arena))
  (addi s11 s7 64)

  (la   s8  (layout-label arena-end))

  (la   s10 (layout-label heap))
  (la   s9  (layout-label heap-end))

  (j rt-entry))
