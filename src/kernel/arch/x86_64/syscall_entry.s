    .text
    .global micros_syscall_entry
micros_syscall_entry:
    swapgs
    movl $1, %gs:20
    movq %rsp, %gs:0
    movq %gs:8, %rsp
    pushq %rcx
    pushq %r11
    pushq %rbp
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %r8, %r9
    movq %r10, %r8
    movq %rdx, %rcx
    movq %rsi, %rdx
    movq %rdi, %rsi
    movq %rax, %rdi
    movq micros_syscall_dispatch_slot(%rip), %rax
    testq %rax, %rax
    je .Lbad_return
    call *%rax
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
    popq %rbp
    # Sanitize saved RFLAGS (top of stack): keep arithmetic status bits
    # CF|PF|AF|ZF|SF|OF (0x8D5) only, force IF=1. %rdi is dead here.
    movq (%rsp), %rdi
    andq $0x8D5, %rdi
    orq $0x200, %rdi
    movq %rdi, (%rsp)
    popq %r11
    popq %rcx
    # Full canonicality check on the return RIP: bits 47..63 must be a
    # correct sign extension of bit 47 (CVE-2012-0217 class). Acceptance:
    # arithmetic shift-right by 47 yields 0 (positive canonical) or -1
    # with bit 47 set (negative canonical).
    movq %rcx, %rax
    sarq $47, %rax
    je .Lok_return
    cmpq $-1, %rax
    jne .Lbad_return
    btq $47, %rcx
    jc .Lok_return
.Lbad_return:
    # Unrecoverable return state: restore GS and fault in Ring 0 so the
    # supervisor trap contains the actor instead of sysretq to a bad RIP.
    cli
    movl $0, %gs:20
    swapgs
    ud2
.Lok_return:
    cli
    movl $0, %gs:20
    # Zero caller-saved argument registers: never leak Ring-0 values.
    xorq %rdi, %rdi
    xorq %rsi, %rsi
    xorq %rdx, %rdx
    xorq %r8, %r8
    xorq %r9, %r9
    xorq %r10, %r10
    movq %gs:0, %rsp
    swapgs
    sysretq

    .data
    .global micros_syscall_dispatch_slot
micros_syscall_dispatch_slot:
    .quad 0
