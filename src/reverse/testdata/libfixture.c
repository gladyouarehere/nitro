#include <stdint.h>

volatile int lib_sink;

__attribute__((noinline, used)) int lib_add(int a, int b) {
    return a + b;
}

__attribute__((noinline, used)) int lib_transform(int value) {
    uint32_t mixed = ((uint32_t)value << 5) ^ (uint32_t)(value >> 3);
    lib_sink += (int)mixed;
    return (int)(mixed & 0x7FFFFFFF);
}

__attribute__((noinline, visibility("hidden"), used)) int lib_internal(int value) {
    return value ^ 0x5A5A;
}
