/* Worker-only notebook PNG decoding. No file IO or other image formats. */
#include <stdlib.h>

/* stb's inflate/chunk buffers need a ceiling independent of IHDR dimensions.
   One capped allocation also bounds doubling before malformed PNG rejection. */
#define NITRO_PNG_ALLOCATION_LIMIT (32u * 1024u * 1024u)
static void *nitro_png_alloc(size_t size) {
    return size <= NITRO_PNG_ALLOCATION_LIMIT ? malloc(size) : NULL;
}
static void nitro_png_release(void *pointer) {
    free(pointer);
}
static void *nitro_png_resize(void *pointer, size_t size) {
    return size <= NITRO_PNG_ALLOCATION_LIMIT ? realloc(pointer, size) : NULL;
}
#define STBI_MALLOC(size) nitro_png_alloc(size)
#define STBI_REALLOC(pointer, size) nitro_png_resize(pointer, size)
#define STBI_FREE(pointer) nitro_png_release(pointer)
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_PNG
#define STBI_NO_STDIO
#define STBI_NO_HDR
#define STBI_NO_LINEAR
#define STBI_MAX_DIMENSIONS 4096
#include "stb_image.h"

unsigned char *nitro_png_decode(const unsigned char *data, int length,
                               int *width, int *height) {
    static const unsigned char signature[8] = {137, 80, 78, 71, 13, 10, 26, 10};
    int components;
    if (!data || !width || !height || length < 8 || length > 16 * 1024 * 1024)
        return NULL;
    if (memcmp(data, signature, sizeof(signature)) != 0)
        return NULL;
    if (!stbi_info_from_memory(data, length, width, height, &components))
        return NULL;
    if (*width <= 0 || *height <= 0 || *width > 4096 || *height > 4096 ||
        (unsigned long long)*width * (unsigned long long)*height > 4 * 1024 * 1024)
        return NULL;
    return stbi_load_from_memory(data, length, width, height, &components, 4);
}

void nitro_png_free(void *pixels) {
    stbi_image_free(pixels);
}
