/* Realistic RE fixture: protocol parser, constructor marker, fortify/stack
 * protector use, hidden/exported symbols, PLT calls and an indirect handler.
 * It is compiled into debug, stripped, non-PIE and shared-library variants by
 * tools/reverse/build-fixtures.sh. */
#define _GNU_SOURCE
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

volatile unsigned fixture_sink;
volatile double fixture_fp_sink;

typedef struct {
    uint16_t magic;
    uint16_t length;
    uint32_t crc;
} packet_header;

typedef int (*packet_handler)(const unsigned char *, size_t);

__attribute__((noinline, used)) static uint32_t crc32_update(uint32_t crc, const unsigned char *data, size_t length) {
    for (size_t i = 0; i < length; i++) {
        crc ^= data[i];
        for (unsigned bit = 0; bit < 8; bit++) crc = (crc >> 1) ^ (0xEDB88320u & (uint32_t)-(int32_t)(crc & 1));
    }
    return crc;
}

__attribute__((noinline, used)) static int parse_header(const unsigned char *buffer, size_t length, packet_header *out) {
    if (length < sizeof(*out)) return -1;
    memcpy(out, buffer, sizeof(*out));
    if (out->magic != 0x4E49) return -2;
    if (out->length > length - sizeof(*out)) return -3;
    return 0;
}

__attribute__((noinline, used)) int packet_parse(const unsigned char *buffer, size_t length) {
    packet_header header;
    if (parse_header(buffer, length, &header) != 0) return -1;
    const unsigned char *payload = buffer + sizeof(header);
    uint32_t crc = crc32_update(0xFFFFFFFFu, payload, header.length) ^ 0xFFFFFFFFu;
    fixture_sink += crc;
    return (int)header.length;
}

__attribute__((noinline, used)) static int decode_packet(const unsigned char *buffer, size_t length) {
    if (length == 0) return 0;
    return packet_parse(buffer, length) + (int)buffer[0];
}

__attribute__((noinline, used)) int encode_packet(unsigned char *out, size_t capacity, const char *text) {
    if (capacity < sizeof(packet_header) + 1 || text == NULL) return -1;
    packet_header header = { .magic = 0x4E49, .length = (uint16_t)strlen(text), .crc = 0 };
    memcpy(out, &header, sizeof(header));
    size_t n = strlen(text);
    if (n > capacity - sizeof(header)) n = capacity - sizeof(header);
    memcpy(out + sizeof(header), text, n);
    return (int)(sizeof(header) + n);
}

__attribute__((noinline, used)) int handle_client(const char *name) {
    char message[96];
    /* snprintf with a formatted path is the fortify/stack-protector surface. */
    int written = snprintf(message, sizeof(message), "client:%s:packet=%d", name ? name : "anonymous", 7);
    if (written < 0) return -1;
    fixture_sink += (unsigned)written;
    return written;
}

__attribute__((noinline, visibility("hidden"), used)) int hidden_api(int value) {
    return value * 3 + 1;
}

__attribute__((noinline, used)) int exported_add(int a, int b) {
    return a + b;
}

static packet_handler handlers[] = { decode_packet, packet_parse };

static void run_handler(const unsigned char *buffer, size_t length) {
    for (size_t i = 0; i < sizeof(handlers) / sizeof(handlers[0]); i++)
        fixture_sink += (unsigned)handlers[i](buffer, length);
}

__attribute__((constructor)) static void fixture_constructor(void) {
    const char *marker = getenv("NITRO_RE_EXEC_MARKER");
    if (marker != NULL) {
        FILE *file = fopen(marker, "w");
        if (file != NULL) {
            fputs("executed\n", file);
            fclose(file);
        }
    }
}

__attribute__((destructor)) static void fixture_destructor(void) {
    fixture_sink++;
}

int main(int argc, char **argv) {
    unsigned char packet[128];
    const char *text = argc > 1 ? argv[1] : "hello-world";
    int encoded = encode_packet(packet, sizeof(packet), text);
    if (encoded > 0) run_handler(packet, (size_t)encoded);
    fixture_sink += (unsigned)handle_client(text);
    fixture_sink += (unsigned)hidden_api(encoded);
    fixture_sink += (unsigned)exported_add(argc, encoded);
    /* Runtime sin keeps a real libm NEEDED entry in the fixture. */
    fixture_fp_sink += sin((double)argc + fixture_sink);
    return fixture_sink == 0xFFFFFFFFu ? 1 : 0;
}
