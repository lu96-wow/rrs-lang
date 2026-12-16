#lang racket/base

;; Precise stop-the-world semispace GC runtime emitted for scheme modules.
;;
;; The collector follows design/scheme-gc.md:
;;   - roots: active segmented stack chain (current safepoint live-map for the
;;     top frame, code-map lookup for caller frames), module global cells
;;     (including control prompt/winder/mark roots), and frozen segment chains
;;     referenced by continuation objects;
;;   - precise liveness: only slots selected by each frame's live-map are
;;     scanned; raw and dead slots are skipped;
;;   - precise pointer identification: value slots only follow low-3-bit tag
;;     000 into the current from-space; ptr slots follow managed pointers;
;;   - Cheney two-space copying; old semispace headers become forwarding
;;     markers (new-address | 1); stack segments stay immobile.
;;
;; Control object layouts (frozen in design/scheme-core-ir.md):
;;   7 closure       : +16.. free value window
;;   8 box           : +8  value
;;   9 continuation  : +8..+40 five value fields, +48.. raw fields;
;;                     +56 frozen segment chain pointer, +64 top-off,
;;                     +72 resume code address (code-map -> live-map)
;;   10 prompt       : +8..+40 five value fields, +48.. raw boundary fields
;;   11 segment      : immobile runtime container (not scanned as heap value)
;;   12 record       : future object window; currently absent in v1
;;   13 winder       : +8..+24 three value fields, +32 raw depth
;;   14 mark         : +8..+24 three value fields
;;
;; Register conventions inside the collector:
;;   x18 from-base, x19 to-space alloc (updated by relocate), x20 from-end,
;;   x21 to-end, x22 Cheney scan pointer; x23-x27 are the mutator fixed roles
;;   and are preserved.  x1 is the return link; gc_relocate and
;;   gc_lookup_live_map use only x1..x9,x11 and preserve x12..x17,x22,x28..x31.
;;   gc_scan_stack saves its caller link in `scheme-gc-subret`.
;;
;; Metadata layouts consumed here are frozen in design/scheme-core-ir.md §5.

(provide scheme-gc-items)

(require "../asm.rkt")

(define (i mnemonic . operands)
  (apply asm-insn mnemonic operands))

(define (sym label)
  (asm-sym label))

(define (lab label)
  (asm-label label))

(define (ld dst base off) (i 'ld dst base off))
(define (sd src base off) (i 'sd src base off))
(define (la dst label) (i 'la dst (sym label)))

;; ---------------------------------------------------------------------------
;; code address -> live-map address (exact linear lookup in scheme-code-map)

(define (lookup-live-map-items)
  (append
   (list
    (lab 'gc_lookup_live_map)
    ;; x10 = return/code address; returns live-map address in x10.
    (la 'x2 'scheme-code-map)
    (ld 'x3 'x2 0)                     ; n-entries
    (i 'addi 'x4 'x2 8)                ; entry pointer
    (lab 'gc_lookup_loop)
    (i 'beq 'x3 'x0 (sym 'scheme-trap)) ; corrupted return address
    (ld 'x5 'x4 0)                     ; code offset relative to code-map
    (i 'add 'x6 'x2 'x5)
    (i 'beq 'x6 'x10 (sym 'gc_lookup_found))
    (i 'addi 'x4 'x4 16)
    (i 'addi 'x3 'x3 -1)
    (i 'j (sym 'gc_lookup_loop))
    (lab 'gc_lookup_found)
    (ld 'x5 'x4 8)                     ; live-map offset relative to code-map
    (i 'add 'x10 'x2 'x5)
    (i 'jalr 'x0 'x1 0))))

;; ---------------------------------------------------------------------------
;; relocate a value or raw pointer into to-space

(define (relocate-items)
  (append
   (list
    (lab 'gc_relocate)
    ;; x10 in/out.  Non-pointers and addresses outside from-space pass through.
    (i 'andi 'x2 'x10 7)
    (i 'bne 'x2 'x0 (sym 'gc_reloc_ret))
    (i 'bltu 'x10 'x18 (sym 'gc_reloc_ret))
    (i 'bgeu 'x10 'x20 (sym 'gc_reloc_ret))
    ;; x10 points into from-space: inspect old header.
    (ld 'x2 'x10 0)
    (i 'andi 'x3 'x2 7)
    (i 'bne 'x3 'x0 (sym 'gc_reloc_forwarded))
    ;; original header: size = header[63:40]
    (i 'srli 'x3 'x2 40)
    (i 'li 'x4 #xffffff)
    (i 'and 'x3 'x3 'x4)
    ;; check to-space room
    (i 'add 'x4 'x19 'x3)
    (i 'bltu 'x21 'x4 (sym 'gc_reloc_overflow))
    (i 'addi 'x5 'x19 0)               ; new object
    (sd 'x2 'x5 0)                     ; header copied verbatim
    ;; copy payload words (size - 8 bytes)
    (i 'addi 'x7 'x10 8)
    (i 'addi 'x8 'x5 8)
    (i 'addi 'x9 'x3 -8)
    (lab 'gc_reloc_copy_loop)
    (i 'beq 'x9 'x0 (sym 'gc_reloc_copy_done))
    (ld 'x11 'x7 0)
    (sd 'x11 'x8 0)
    (i 'addi 'x7 'x7 8)
    (i 'addi 'x8 'x8 8)
    (i 'addi 'x9 'x9 -8)
    (i 'j (sym 'gc_reloc_copy_loop))
    (lab 'gc_reloc_copy_done)
    ;; old header becomes forwarding marker: new-address | 1
    (i 'ori 'x6 'x5 1)
    (sd 'x6 'x10 0)
    (i 'add 'x19 'x19 'x3)             ; advance to-space alloc
    (i 'addi 'x10 'x5 0)
    (i 'jalr 'x0 'x1 0)
    (lab 'gc_reloc_forwarded)
    (i 'andi 'x10 'x2 -8)              ; clear forwarding tag
    (i 'jalr 'x0 'x1 0)
    (lab 'gc_reloc_overflow)
    (i 'j (sym 'scheme-trap))
    (lab 'gc_reloc_ret)
    (i 'jalr 'x0 'x1 0))))

;; ---------------------------------------------------------------------------
;; stack scanning subroutine (precise live-map + frame-layout)
;;
;; Entry: x29 = segment containing top frame, x12 = top frame base,
;;        x13 = live-map address for the top frame.
;; Walks parent frames via SFP[0]/SFP[1] and crosses segment underflow records.
;; Returns via saved link when the root bottom frame is reached.

(define (scan-frame-items)
  (append
   (list
    (lab 'gc_scan_stack)
    (la 'x2 'scheme-gc-subret)
    (sd 'x1 'x2 0)
    (lab 'gc_frame_loop)
    (ld 'x14 'x13 0)                   ; frame-layout offset relative to live-map
    (i 'add 'x14 'x13 'x14)            ; x14 = frame-layout address
    (ld 'x17 'x13 16)                  ; n-slots
    ;; slot table = layout + 40 + n-param*32
    (ld 'x2 'x14 24)
    (i 'slli 'x2 'x2 5)
    (i 'addi 'x15 'x14 40)
    (i 'add 'x15 'x15 'x2)
    (i 'addi 'x16 'x0 0)               ; slot index
    (lab 'gc_frame_slot_loop)
    (i 'bgeu 'x16 'x17 (sym 'gc_frame_slots_done))
    ;; mask word index = slot index >> 6, byte offset = word*8
    (i 'srli 'x2 'x16 6)
    (i 'slli 'x2 'x2 3)
    (i 'addi 'x3 'x13 32)
    (i 'add 'x3 'x3 'x2)
    (ld 'x4 'x3 0)
    (i 'andi 'x5 'x16 63)
    (i 'srl 'x4 'x4 'x5)
    (i 'andi 'x4 'x4 1)
    (i 'beq 'x4 'x0 (sym 'gc_frame_slot_next))
    ;; slot entry = slot-table + i*40
    (i 'slli 'x6 'x16 5)
    (i 'slli 'x7 'x16 3)
    (i 'add 'x6 'x6 'x7)
    (i 'add 'x6 'x15 'x6)
    (ld 'x7 'x6 8)                     ; slot offset
    (ld 'x28 'x6 16)                   ; kind-code: 0 raw, 1 value, 2 ptr
    (i 'beq 'x28 'x0 (sym 'gc_frame_slot_next))
    (i 'add 'x30 'x12 'x7)             ; slot address
    (ld 'x10 'x30 0)
    (i 'li 'x2 1)
    (i 'beq 'x28 'x2 (sym 'gc_value_slot))
    ;; ptr slot: must be a tagged low-3-bit-000 managed pointer
    (i 'andi 'x2 'x10 7)
    (i 'bne 'x2 'x0 (sym 'scheme-trap))
    (i 'j (sym 'gc_reloc_slot))
    (lab 'gc_value_slot)
    (i 'andi 'x2 'x10 7)
    (i 'bne 'x2 'x0 (sym 'gc_frame_slot_next))
    (lab 'gc_reloc_slot)
    (la 'x1 'gc_reloc_slot_ret)
    (i 'j (sym 'gc_relocate))
    (lab 'gc_reloc_slot_ret)
    (sd 'x10 'x30 0)
    (lab 'gc_frame_slot_next)
    (i 'addi 'x16 'x16 1)
    (i 'j (sym 'gc_frame_slot_loop))
    (lab 'gc_frame_slots_done)
    ;; Advance to caller frame: SFP[0]=return code addr, SFP[1]=parent offset.
    (ld 'x10 'x12 0)
    (ld 'x2 'x12 8)
    (la 'x3 'underflow_entry)
    (i 'beq 'x10 'x3 (sym 'gc_cross_segment))
    (i 'beq 'x2 'x0 (sym 'gc_scan_stack_done))
    (i 'add 'x12 'x29 'x2)             ; parent frame base
    (la 'x1 'gc_parent_lookup_ret)
    (i 'j (sym 'gc_lookup_live_map))
    (lab 'gc_parent_lookup_ret)
    (i 'addi 'x13 'x10 0)
    (i 'j (sym 'gc_frame_loop))
    (lab 'gc_cross_segment)
    ;; First frame of a child segment; underflow record holds parent info.
    (ld 'x10 'x29 40)                  ; ur.ret-addr
    (ld 'x2 'x29 48)                   ; ur.parent-sfp offset
    (ld 'x3 'x29 0)                    ; segment.link = parent segment
    (i 'beq 'x3 'x0 (sym 'scheme-trap))
    (i 'addi 'x29 'x3 0)
    (i 'add 'x12 'x29 'x2)
    (la 'x1 'gc_cross_lookup_ret)
    (i 'j (sym 'gc_lookup_live_map))
    (lab 'gc_cross_lookup_ret)
    (i 'addi 'x13 'x10 0)
    (i 'j (sym 'gc_frame_loop))
    (lab 'gc_scan_stack_done)
    (la 'x2 'scheme-gc-subret)
    (ld 'x1 'x2 0)
    (i 'jalr 'x0 'x1 0))))

;; ---------------------------------------------------------------------------
;; globals scanning

(define (scan-globals-items)
  (append
   (list
    (lab 'gc_after_stack)
    (la 'x28 'scheme-global-roots)
    (ld 'x13 'x28 0)                   ; count
    (i 'addi 'x14 'x28 8)              ; entry pointer
    (lab 'gc_global_loop)
    (i 'beq 'x13 'x0 (sym 'gc_cheney_start))
    (ld 'x15 'x14 0)                   ; global cell offset relative to table
    (i 'add 'x15 'x28 'x15)            ; global cell address
    (ld 'x10 'x15 0)
    (i 'andi 'x2 'x10 7)
    (i 'bne 'x2 'x0 (sym 'gc_global_next))
    (i 'addi 'x30 'x15 0)              ; preserve cell address over relocate
    (la 'x1 'gc_global_reloc_ret)
    (i 'j (sym 'gc_relocate))
    (lab 'gc_global_reloc_ret)
    (sd 'x10 'x30 0)
    (lab 'gc_global_next)
    (i 'addi 'x14 'x14 8)
    (i 'addi 'x13 'x13 -1)
    (i 'j (sym 'gc_global_loop)))))

;; ---------------------------------------------------------------------------
;; Cheney scan of to-space objects

(define (cheney-items)
  (append
   (list
    (lab 'gc_cheney_start)
    (lab 'gc_cheney_loop)
    (i 'bgeu 'x22 'x19 (sym 'gc_finish))
    (ld 'x12 'x22 0)                   ; object header
    (i 'srli 'x13 'x12 40)
    (i 'li 'x2 #xffffff)
    (i 'and 'x13 'x13 'x2)             ; object size bytes
    (i 'srli 'x15 'x12 16)
    (i 'and 'x15 'x15 'x2)             ; object type
    (i 'addi 'x28 'x0 0)               ; x28 = 0: after fields go cheney_next
    ;; v1 object types (canonical table):
    ;; 7 closure, 8 box, 9 continuation, 10 prompt,
    ;; 13 winder, 14 continuation-mark
    (i 'li 'x2 7)
    (i 'beq 'x15 'x2 (sym 'gc_closure_fields))
    (i 'li 'x2 8)
    (i 'beq 'x15 'x2 (sym 'gc_fields_tail))
    (i 'li 'x2 9)
    (i 'beq 'x15 'x2 (sym 'gc_cont_fields))
    (i 'li 'x2 10)
    (i 'beq 'x15 'x2 (sym 'gc_fields_prefix5))
    (i 'li 'x2 13)
    (i 'beq 'x15 'x2 (sym 'gc_fields_winder))
    (i 'li 'x2 14)
    (i 'beq 'x15 'x2 (sym 'gc_fields_tail))
    (i 'j (sym 'gc_cheney_next))
    (lab 'gc_closure_fields)
    (i 'addi 'x14 'x22 16)
    (i 'add 'x15 'x22 'x13)
    (i 'j (sym 'gc_field_loop))
    (lab 'gc_fields_tail)
    ;; box/mark: value window is +8 .. obj+size
    (i 'addi 'x14 'x22 8)
    (i 'add 'x15 'x22 'x13)
    (i 'j (sym 'gc_field_loop))
    (lab 'gc_fields_winder)
    ;; winder: +8 pre, +16 post, +24 parent; +32 raw depth
    (i 'addi 'x14 'x22 8)
    (i 'addi 'x15 'x22 32)
    (i 'j (sym 'gc_field_loop))
    (lab 'gc_fields_prefix5)
    ;; prompt: +8..+40 contiguous value fields; +48.. raw boundary fields
    (i 'addi 'x14 'x22 8)
    (i 'addi 'x15 'x22 48)
    (i 'j (sym 'gc_field_loop))
    (lab 'gc_cont_fields)
    ;; continuation: +8..+40 value fields, then raw frozen-stack metadata
    (i 'addi 'x14 'x22 8)
    (i 'addi 'x15 'x22 48)
    (i 'addi 'x28 'x0 1)
    (i 'j (sym 'gc_field_loop))
    (lab 'gc_field_loop)
    (i 'bgeu 'x14 'x15 (sym 'gc_fields_done))
    (ld 'x10 'x14 0)
    (i 'andi 'x2 'x10 7)
    (i 'bne 'x2 'x0 (sym 'gc_field_next))
    (la 'x1 'gc_field_reloc_ret)
    (i 'j (sym 'gc_relocate))
    (lab 'gc_field_reloc_ret)
    (sd 'x10 'x14 0)
    (lab 'gc_field_next)
    (i 'addi 'x14 'x14 8)
    (i 'j (sym 'gc_field_loop))
    (lab 'gc_fields_done)
    (i 'beq 'x28 'x0 (sym 'gc_cheney_next))
    ;; continuation raw frozen stack pointer at +56; top-off at +64;
    ;; resume-addr at +72 -> code-map live-map for the frozen top frame.
    (ld 'x29 'x22 56)
    (i 'beq 'x29 'x0 (sym 'gc_cheney_next))
    (ld 'x2 'x22 64)
    (i 'add 'x12 'x29 'x2)             ; frozen top frame base
    (ld 'x10 'x22 72)                  ; resume-addr
    (la 'x1 'gc_cont_lookup_ret)
    (i 'j (sym 'gc_lookup_live_map))
    (lab 'gc_cont_lookup_ret)
    (i 'addi 'x13 'x10 0)
    (la 'x1 'gc_cont_stack_ret)
    (i 'j (sym 'gc_scan_stack))
    (lab 'gc_cont_stack_ret)
    ;; gc_scan_stack clobbered x13; reload size from the current object header.
    (ld 'x2 'x22 0)
    (i 'srli 'x13 'x2 40)
    (i 'li 'x3 #xffffff)
    (i 'and 'x13 'x13 'x3)
    (lab 'gc_cheney_next)
    (i 'add 'x22 'x22 'x13)
    (i 'j (sym 'gc_cheney_loop)))))

;; ---------------------------------------------------------------------------
;; collector entry and semispace flip

(define (gc-entry-items)
  (append
   (list
    (lab 'scheme-gc)
    (la 'x2 'scheme-gc-ret)
    (sd 'x1 'x2 0)                     ; save machine-level return link
    ;; load managed heap extents
    (la 'x2 'scheme-heap-from)
    (ld 'x18 'x2 0)
    (la 'x2 'scheme-heap-from-end)
    (ld 'x20 'x2 0)
    (la 'x2 'scheme-heap-to)
    (ld 'x19 'x2 0)                    ; alloc starts at to-space base
    (i 'addi 'x22 'x19 0)              ; Cheney scan starts there too
    (la 'x2 'scheme-heap-to-end)
    (ld 'x21 'x2 0)
    ;; roots: active stack chain, starting at current top frame/safepoint
    (i 'addi 'x12 'x27 0)              ; current fp
    (la 'x2 'scheme-current-live-map)
    (ld 'x13 'x2 0)
    (i 'addi 'x29 'x23 0))             ; current scanning segment
   (list
    (la 'x1 'gc_root_stack_ret)
    (i 'j (sym 'gc_scan_stack))
    (lab 'gc_root_stack_ret))
   (scan-globals-items)
   (cheney-items)
   (list
    (lab 'gc_finish)
    ;; Flip semispaces: old to-space is the new from-space.
    (la 'x2 'scheme-heap-to)
    (ld 'x3 'x2 0)                     ; old to-space base
    (la 'x4 'scheme-heap-from)
    (sd 'x3 'x4 0)
    (la 'x4 'scheme-heap-from-end)
    (sd 'x21 'x4 0)
    (la 'x4 'scheme-heap-to)
    (sd 'x18 'x4 0)
    (la 'x4 'scheme-heap-to-end)
    (sd 'x20 'x4 0)
    ;; Mutator allocation pointer/limit (x26 ap, x25 lim).
    (i 'addi 'x26 'x19 0)
    (i 'addi 'x25 'x21 0)
    ;; Return to allocation slow path.
    (la 'x2 'scheme-gc-ret)
    (ld 'x1 'x2 0)
    (i 'jalr 'x0 'x1 0))))

(define (scheme-gc-items)
  (append
   (gc-entry-items)
   (scan-frame-items)
   (relocate-items)
   (lookup-live-map-items)))
