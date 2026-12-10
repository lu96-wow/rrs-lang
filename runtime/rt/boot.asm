;; 通用平台入口：只建立 rt ABI 所需的固定寄存器，然后跳到 bind-rt-entry。
;; 首帧/段头/arena/heap 由编译器的 static boot data 填好。
(module rt.boot asm
  (label start)

  (la   s7  (d arena))
  (addi s11 s7 64)

  (li   t0  #x4000)
  (add  t1  s7 t0)
  (addi s8  t1 0)

  (la   s10 (d heap))
  (li   t0  #x4000)
  (add  t1  s10 t0)
  (addi s9  t1 0)

  (j rt-entry))
