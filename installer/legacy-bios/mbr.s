        .code16
        .section .text
        .globl start

start:
        jmp $0, $.entry
.entry:
        cli
        xorw %ax, %ax
        movw %ax, %ss
        movw %ax, %ds
        movw $0x7c00, %sp
        sti
        cld
        movw $.message, %si
.print:
        lodsb
        testb %al, %al
        je .done
        movb %al, %cl

        # VGA teletype output (AH=0x0E, page 0, light grey).
        pushw %si
        movb $0x0e, %ah
        xorw %bx, %bx
        movb $0x07, %bl
        int $0x10
        popw %si

        # Mirror to COM1 so a serial capture records the message too.
        # A bounded wait avoids hanging if no UART is present.
        movw $0x3fd, %dx
        movw $0xffff, %di
.wait:
        inb %dx, %al
        testb $0x20, %al
        jnz .send
        decw %di
        jnz .wait
        jmp .print
.send:
        movb %cl, %al
        movw $0x3f8, %dx
        outb %al, %dx
        jmp .print

.done:
        cli
        hlt

        .section .data
.message:
        .string "Please boot in EFI mode.\r\n\0"
