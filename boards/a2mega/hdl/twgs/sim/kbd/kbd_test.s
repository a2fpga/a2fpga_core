; kbd_test.s - the keyboard-injection bench's program (tb_gs_kbd.sv)
;
; Built by run_gs_kbd_sim.sh (ca65 / ld65, kbd_rom.cfg) into a 128 KB ROM
; image laid out like a ROM 01 (bank FE, then bank FF); the bench loads it
; into the card's ROM image and into the machine model, and the core runs it
; from bank 00 ($F000 up is ROM there after a reset), in emulation mode, the
; way the Monitor reads the keyboard: poll $C000 until bit 7 is set, take the
; key, clear the strobe at $C010.  What it reads goes to the text page
; ($0400...), which the machine sees in every mode (shadowed writes are
; forwarded), with a marker byte after each phase so the bench can follow.
;
;   phase 1  NKEYS keys from the queue             -> $0400 + 0 .. NKEYS-1
;   phase 2  the queue empty: three reads of $C000 pass the socket's byte
;            through, with a read and a write of $C010 between them that must
;            take nothing                          -> $0400 + NKEYS .. NKEYS+2; $04F0 = $A1
;   phase 3  a key on the real keyboard (the bench sets bit 7 of the socket's
;            byte) is read and taken as ever       -> $0400 + NKEYS+3;        $04F1 = $A2
;   phase 4  one more key from the queue           -> $0400 + NKEYS+4;        $04FF = $A5

        .p816
        .a8
        .i8

RES     = $0400
NKEYS   = 12

.segment "FEDATA"
        .byte $FE

.segment "LOW"
        .byte $FF

.segment "CODE"
start:
        sei
        cld
        ldx #$00
p1:     lda $C000
        bpl p1
        sta RES,x
        bit $C010
        inx
        cpx #NKEYS
        bne p1

        lda $C000               ; phase 2: nothing queued
        sta RES,x
        inx
        lda $C000
        sta RES,x
        inx
        bit $C010               ; a strobe clear with nothing queued
        lda $C000
        sta RES,x
        inx
        sta $C010               ; ... and a write of the strobe
        lda #$A1
        sta $04F0

p3:     lda $C000               ; phase 3: the machine's own key
        bpl p3
        sta RES,x
        bit $C010
        inx
        lda #$A2
        sta $04F1

p4:     lda $C000               ; phase 4: one more from the queue
        bpl p4
        sta RES,x
        bit $C010
        inx
        lda #$A5
        sta $04FF

spin:   jmp spin

.segment "VECTORS"
        .word start, start, start       ; NMI, RESET, IRQ (emulation mode)
