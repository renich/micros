    .global _start
    .type _start, @function
_start:
    xorq %rbp, %rbp
    andq $-16, %rsp
    call micros_main
1:  ud2
    jmp 1b
