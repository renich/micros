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
    # CF|PF|AF|ZF|SF|OF (0x8D5) only, force IF=0. Ring 3 runs with local
    # interrupts masked (no async delivery yet; XMM state is not saved
    # across preemption). %rdi is dead here.
    movq (%rsp), %rdi
    andq $0x8D5, %rdi
    orq $0x2, %rdi
    movq %rdi, (%rsp)
    popq %r11
    popq %rcx
    # Lower-half canonicality check on the return RIP: bits 47..63 must
    # all be zero (CVE-2012-0217 class). Higher-half RIPs are rejected:
    # Ring-3 sysretq targets are userland addresses only. %rdi is dead
    # scratch here; %rax still holds the syscall return value.
    movq %rcx, %rdi
    shrq $47, %rdi
    testq %rdi, %rdi
    je .Lok_return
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
