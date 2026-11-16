#include <stdlib.h>

extern int lib_add(int a, int b);
extern int lib_transform(int value);

int main(int argc, char **argv) {
    int seed = argc + (argv[0] != NULL ? 1 : 0);
    int result = lib_transform(seed) + lib_add(seed, 3);
    return result == 0 ? 0 : (result & 1);
}
