    .text
    .global micros_syscall_entry
micros_syscall_entry:
    swapgs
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
    call *micros_syscall_dispatch_slot(%rip)
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
    popq %rbp
    orq $0x200, (%rsp)
    popq %r11
    popq %rcx
    btq $47, %rcx
    jnc 1f
    xorq %rcx, %rcx
1:
    movq %gs:0, %rsp
    swapgs
    sysretq

    .data
    .global micros_syscall_dispatch_slot
micros_syscall_dispatch_slot:
    .quad 0
