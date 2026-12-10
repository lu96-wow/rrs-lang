;; 通用平台入口：只建立 rt ABI 所需的固定寄存器，然后跳到 bind-rt-entry。
;; 首帧/段头/arena/heap 由编译器的 static boot data 填好；
;; s8/s9 直接取 (d arena-end)/(d heap-end)，不在 asm 里写死大小。
(module rt.boot asm
  (label start)

  (la   s7  (d arena))
  (addi s11 s7 64)

  (la   s8  (d arena-end))

  (la   s10 (d heap))
  (la   s9  (d heap-end))

  (j rt-entry))
