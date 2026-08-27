; gkey.asm -- command-line recall and editing for PC-DOS 3.30.
;
; DOSKEY arrived with MS-DOS 5 and will not load on 3.30: it checks the version
; and leans on DOS 5 internals. This does the same job by intercepting the call
; COMMAND.COM actually uses to read a line.
;
;   gkey        install
;   gkey /u     remove
;
; Put it in AUTOEXEC.BAT.
;
; HOW IT WORKS
;
;   INT 21h function 0Ah is "buffered input": DS:DX points at a buffer whose
;   first byte is the maximum length, and DOS fills in the second byte with the
;   length it read and the rest with the text, terminated by a carriage return
;   that is NOT counted in the length. COMMAND.COM calls it for every prompt.
;
;   So this hooks INT 21h, handles 0Ah itself with its own editor, and passes
;   everything else straight through. DOS never sees the call at all, which is
;   why nothing here has to care about DOS reentrancy.
;
;   All screen output goes through INT 10h rather than INT 21h. Calling DOS
;   from inside a hooked DOS vector is the kind of thing that works until the
;   day something else is also hooked; the BIOS has no such problem.
;
; KEYS
;
;   Up / Down      walk the history
;   Left / Right   move within the line
;   Home / End     ends of the line
;   Insert         toggle insert and overwrite
;   Delete         delete at the cursor
;   Backspace      delete before it
;   Esc            clear the line
;   Enter          accept

CPU 8086
org 0x100

NHIST   equ 16                  ; lines remembered
HLEN    equ 128                 ; longest line kept
BDASEG  equ 0x0040

start:
        jmp  install

; ============================================================================
;  RESIDENT PART
; ============================================================================
        db   'GKEY'             ; found by the install check at new21-4
new21:
        cmp  ah, 0x0A
        je   .ours
        jmp  far [cs:old21]
.ours:
        call editline
        iret

old21   dd   0

; ---- editor state (all CS-relative; DS belongs to the caller) --------------
linebuf times HLEN+2 db 0       ; the line being edited
llen    dw   0                  ; characters in it
lcur    dw   0                  ; cursor position within it
lprev   dw   0                  ; how long it was last drawn, to erase the tail
lmax    dw   0                  ; caller's limit
srow    db   0                  ; where the line starts on screen
scol    db   0
scrw    dw   80
insmode db   1                  ; 1 = insert, 0 = overwrite

hist    times NHIST*HLEN db 0
hcount  dw   0                  ; how many are stored
hnext   dw   0                  ; where the next one goes
hview   dw   0                  ; how far back we are looking, 0 = not looking

; ----------------------------------------------------------------------------
;  editline -- entered with the caller's DS:DX pointing at the DOS 0Ah buffer
; ----------------------------------------------------------------------------
editline:
        push ax
        push bx
        push cx
        push dx
        push si
        push di
        push bp
        push ds
        push es

        push ds
        pop  es                         ; ES:DX = the caller's buffer
        mov  bp, dx
        push cs
        pop  ds                         ; DS = ours from here on

        mov  al, [es:bp]                ; maximum, including the CR
        xor  ah, ah
        dec  ax                         ; so llen never leaves room for it
        cmp  ax, HLEN
        jbe  .maxok
        mov  ax, HLEN
.maxok:
        mov  [lmax], ax

        mov  word [llen], 0
        mov  word [lcur], 0
        mov  word [lprev], 0
        mov  word [hview], 0

        ; where the prompt left the cursor, and how wide the screen is
        mov  ah, 0x03
        xor  bh, bh
        int  0x10
        mov  [srow], dh
        mov  [scol], dl
        push es
        mov  ax, BDASEG
        mov  es, ax
        mov  ax, [es:0x4A]
        pop  es
        test ax, ax
        jz   .w80
        cmp  ax, 200
        ja   .w80
        mov  [scrw], ax
        jmp  .wok
.w80:   mov  word [scrw], 80
.wok:

.key:
        mov  ah, 0x00
        int  0x16
        test al, al
        jz   .ext                       ; 00 = an extended key follows in AH

        cmp  al, 13
        je   .done
        cmp  al, 8
        je   .bs
        cmp  al, 27
        je   .esc
        cmp  al, 32
        jb   .key                       ; ignore other control characters
        call insch
        jmp  .redraw

.ext:
        cmp  ah, 0x48
        je   .up
        cmp  ah, 0x50
        je   .down
        cmp  ah, 0x4B
        je   .left
        cmp  ah, 0x4D
        je   .right
        cmp  ah, 0x47
        je   .home
        cmp  ah, 0x4F
        je   .end
        cmp  ah, 0x53
        je   .del
        cmp  ah, 0x52
        je   .ins
        jmp  .key

.left:  cmp  word [lcur], 0
        je   .key
        dec  word [lcur]
        jmp  .place
.right: mov  ax, [lcur]
        cmp  ax, [llen]
        jae  .key
        inc  word [lcur]
        jmp  .place
.home:  mov  word [lcur], 0
        jmp  .place
.end:   mov  ax, [llen]
        mov  [lcur], ax
        jmp  .place
.ins:   xor  byte [insmode], 1
        jmp  .key

.bs:    cmp  word [lcur], 0
        je   .key
        dec  word [lcur]
        call delch
        jmp  .redraw
.del:   mov  ax, [lcur]
        cmp  ax, [llen]
        jae  .key
        call delch
        jmp  .redraw
.esc:   mov  word [llen], 0
        mov  word [lcur], 0
        jmp  .redraw

.up:    call histprev
        jmp  .redraw
.down:  call histnext
        jmp  .redraw

.redraw:
        call draw
        jmp  .key
.place:
        call setcur
        jmp  .key

.done:
        ; move past the line before handing it back, so the CR/LF the caller
        ; expects lands after whatever the cursor was sitting in the middle of
        mov  ax, [llen]
        mov  [lcur], ax
        call setcur
        mov  ax, 0x0E0D
        xor  bx, bx
        int  0x10
        mov  ax, 0x0E0A
        xor  bx, bx
        int  0x10

        call histadd

        ; hand it back in the shape DOS promises: length at +1, text at +2,
        ; and a CR that is stored but not counted
        mov  cx, [llen]
        mov  [es:bp+1], cl
        mov  si, linebuf
        lea  di, [bp+2]
        jcxz .nocopy
.cp:    mov  al, [si]
        mov  [es:di], al
        inc  si
        inc  di
        loop .cp
.nocopy:
        mov  byte [es:di], 13

        pop  es
        pop  ds
        pop  bp
        pop  di
        pop  si
        pop  dx
        pop  cx
        pop  bx
        pop  ax
        ret

; ----------------------------------------------------------------------------
;  insch -- put AL at the cursor, honouring insert or overwrite
; ----------------------------------------------------------------------------
insch:
        push si
        push di
        push cx
        push ax
        cmp  byte [insmode], 0
        jne  .ins
        ; overwrite: only grows the line when sitting at its end
        mov  di, [lcur]
        cmp  di, [llen]
        jb   .put
.ins:
        mov  ax, [llen]
        cmp  ax, [lmax]
        jae  .out                       ; no room
        ; shift the tail up one
        mov  cx, [llen]
        sub  cx, [lcur]
        mov  si, linebuf
        add  si, [llen]
        dec  si
        mov  di, si
        inc  di
        jcxz .noshift
.sh:    mov  al, [si]
        mov  [di], al
        dec  si
        dec  di
        loop .sh
.noshift:
        inc  word [llen]
        mov  di, [lcur]
.put:
        pop  ax
        push ax
        mov  si, linebuf
        add  si, di
        mov  [si], al
        inc  word [lcur]
        mov  ax, [lcur]
        cmp  ax, [llen]
        jbe  .out
        mov  [llen], ax
.out:
        pop  ax
        pop  cx
        pop  di
        pop  si
        ret

; ----------------------------------------------------------------------------
;  delch -- remove the character at the cursor
; ----------------------------------------------------------------------------
delch:
        push si
        push di
        push cx
        mov  cx, [llen]
        sub  cx, [lcur]
        jcxz .shrink
        mov  di, linebuf
        add  di, [lcur]
        mov  si, di
        inc  si
.dl:    mov  al, [si]
        mov  [di], al
        inc  si
        inc  di
        loop .dl
.shrink:
        cmp  word [llen], 0
        je   .out
        dec  word [llen]
.out:
        pop  cx
        pop  di
        pop  si
        ret

; ----------------------------------------------------------------------------
;  draw -- repaint the line and put the cursor back
;
;  The whole line every time. A line is at most 127 characters and a person
;  types at human speed, so the cost is invisible -- and repainting wholly is
;  the one approach that cannot leave a stale character behind after an insert,
;  a delete or a recall of a shorter line.
; ----------------------------------------------------------------------------
draw:
        push ax
        push bx
        push cx
        push si
        mov  dh, [srow]
        mov  dl, [scol]
        mov  ah, 0x02
        xor  bh, bh
        int  0x10

        mov  si, linebuf
        mov  cx, [llen]
        jcxz .tail
.ch:    mov  al, [si]
        inc  si
        mov  ah, 0x0E
        xor  bx, bx
        int  0x10
        loop .ch
.tail:
        ; erase whatever the previous, longer line left behind
        mov  cx, [lprev]
        sub  cx, [llen]
        jbe  .tdone
.sp:    mov  ax, 0x0E20
        xor  bx, bx
        int  0x10
        loop .sp
.tdone:
        mov  ax, [llen]
        mov  [lprev], ax
        call setcur
        pop  si
        pop  cx
        pop  bx
        pop  ax
        ret

; ----------------------------------------------------------------------------
;  setcur -- cursor to start + lcur, wrapping at the screen edge
; ----------------------------------------------------------------------------
setcur:
        push ax
        push bx
        push dx
        mov  al, [scol]
        xor  ah, ah
        add  ax, [lcur]
        xor  dx, dx
        div  word [scrw]                ; AX = rows down, DX = column
        mov  bl, [srow]
        add  al, bl
        mov  dh, al
        mov  ah, 0x02
        xor  bh, bh
        int  0x10
        pop  dx
        pop  bx
        pop  ax
        ret

; ----------------------------------------------------------------------------
;  history
; ----------------------------------------------------------------------------
histadd:
        push ax
        push cx
        push si
        push di
        cmp  word [llen], 0
        je   .out                       ; never store an empty line
        mov  ax, [hnext]
        mov  cl, 7
        shl  ax, cl                     ; * HLEN
        mov  di, hist
        add  di, ax
        mov  si, linebuf
        mov  cx, [llen]
        mov  [di], cl                   ; length in the first byte
        inc  di
        jcxz .stored
.st:    mov  al, [si]
        mov  [di], al
        inc  si
        inc  di
        loop .st
.stored:
        inc  word [hnext]
        cmp  word [hnext], NHIST
        jb   .cnt
        mov  word [hnext], 0
.cnt:
        cmp  word [hcount], NHIST
        jae  .out
        inc  word [hcount]
.out:
        pop  di
        pop  si
        pop  cx
        pop  ax
        ret

; hview counts BACK from the newest: 0 means "not looking at history".
histprev:
        mov  ax, [hview]
        cmp  ax, [hcount]
        jae  .out                       ; already at the oldest
        inc  word [hview]
        call histload
.out:   ret

histnext:
        cmp  word [hview], 0
        je   .out
        dec  word [hview]
        cmp  word [hview], 0
        jne  .load
        mov  word [llen], 0             ; back past the newest = a fresh line
        mov  word [lcur], 0
        ret
.load:  call histload
.out:   ret

histload:
        push ax
        push cx
        push si
        push di
        mov  ax, [hnext]
        sub  ax, [hview]
        cmp  ax, 0
        jge  .idx
        add  ax, NHIST                  ; wrapped round the ring
.idx:
        mov  cl, 7
        shl  ax, cl
        mov  si, hist
        add  si, ax
        mov  cl, [si]
        xor  ch, ch
        inc  si
        cmp  cx, [lmax]
        jbe  .fits
        mov  cx, [lmax]
.fits:
        mov  [llen], cx
        mov  [lcur], cx
        mov  di, linebuf
        jcxz .done
.ld:    mov  al, [si]
        mov  [di], al
        inc  si
        inc  di
        loop .ld
.done:
        pop  di
        pop  si
        pop  cx
        pop  ax
        ret

resend:                                 ; everything above stays resident

; ============================================================================
;  INSTALLER -- discarded once resident
; ============================================================================
install:
        mov  dx, msg_hdr
        call puts

        ; already there? The signature sits four bytes before the handler.
        mov  ax, 0x3521
        int  0x21
        mov  ax, es
        mov  [inseg], ax
        mov  [insoff], bx
        cmp  word [es:bx-4], 'GK'
        jne  .notyet
        cmp  word [es:bx-2], 'EY'
        jne  .notyet

        ; installed: /u removes it
        mov  si, 0x81
.scan:  lodsb
        cmp  al, 13
        je   .already
        cmp  al, 'u'
        je   .remove
        cmp  al, 'U'
        je   .remove
        jmp  .scan
.already:
        mov  dx, msg_already
        call puts
        mov  ax, 0x4C01
        int  0x21
.remove:
        ; put back whatever the resident copy saved, then free its block
        push ds
        mov  ds, [inseg]
        mov  bx, [cs:insoff]
        mov  dx, [bx+old21-new21]
        mov  ax, [bx+old21-new21+2]
        pop  ds
        push ds
        mov  ds, ax
        mov  ax, 0x2521
        int  0x21
        pop  ds
        mov  es, [inseg]
        mov  ah, 0x49
        int  0x21
        mov  dx, msg_removed
        call puts
        mov  ax, 0x4C00
        int  0x21

.notyet:
        ; save the old vector into the resident copy
        mov  word [old21], bx
        mov  word [old21+2], es

        mov  dx, new21
        mov  ax, 0x2521
        int  0x21

        mov  dx, msg_ok
        call puts

        ; stay resident: everything from the PSP to resend
        mov  dx, resend
        add  dx, 15
        mov  cl, 4
        shr  dx, cl
        mov  ax, 0x3100
        int  0x21

puts:
        push ax
        mov  ah, 9
        int  0x21
        pop  ax
        ret

inseg   dw 0
insoff  dw 0

msg_hdr     db 'GKEY - command recall and line editing for DOS 3.3',13,10,'$'
msg_ok      db 'installed. Up/Down recall, Left/Right/Home/End/Ins/Del edit.',13,10
            db 'GKEY /U removes it.',13,10,'$'
msg_already db 'already installed - GKEY /U to remove',13,10,'$'
msg_removed db 'removed.',13,10,'$'
