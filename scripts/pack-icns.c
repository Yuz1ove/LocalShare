#include <arpa/inet.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct icon_entry {
    const char type[5];
    const char *filename;
};

static const struct icon_entry entries[] = {
    {"icp4", "icon_16x16.png"},
    {"icp5", "icon_32x32.png"},
    {"icp6", "icon_32x32@2x.png"},
    {"ic07", "icon_128x128.png"},
    {"ic08", "icon_256x256.png"},
    {"ic09", "icon_512x512.png"},
    {"ic10", "icon_512x512@2x.png"},
    {"ic11", "icon_16x16@2x.png"},
    {"ic12", "icon_32x32@2x.png"},
    {"ic13", "icon_128x128@2x.png"},
    {"ic14", "icon_256x256@2x.png"},
};

static long file_size(FILE *file) {
    if (fseek(file, 0, SEEK_END) != 0) return -1;
    long size = ftell(file);
    rewind(file);
    return size;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: pack-icns <iconset-dir> <output.icns>\n");
        return 2;
    }

    uint64_t total = 8;
    for (size_t i = 0; i < sizeof(entries) / sizeof(entries[0]); i++) {
        char path[4096];
        snprintf(path, sizeof(path), "%s/%s", argv[1], entries[i].filename);
        FILE *input = fopen(path, "rb");
        if (!input) { perror(path); return 1; }
        long size = file_size(input);
        fclose(input);
        if (size < 0) return 1;
        total += 8 + (uint64_t)size;
    }
    if (total > UINT32_MAX) {
        fprintf(stderr, "icon file is too large\n");
        return 1;
    }

    FILE *output = fopen(argv[2], "wb");
    if (!output) { perror(argv[2]); return 1; }
    fwrite("icns", 1, 4, output);
    uint32_t total_be = htonl((uint32_t)total);
    fwrite(&total_be, sizeof(total_be), 1, output);

    for (size_t i = 0; i < sizeof(entries) / sizeof(entries[0]); i++) {
        char path[4096];
        snprintf(path, sizeof(path), "%s/%s", argv[1], entries[i].filename);
        FILE *input = fopen(path, "rb");
        if (!input) { fclose(output); return 1; }
        long size = file_size(input);
        unsigned char *bytes = malloc((size_t)size);
        if (!bytes || fread(bytes, 1, (size_t)size, input) != (size_t)size) {
            free(bytes);
            fclose(input);
            fclose(output);
            return 1;
        }
        fclose(input);
        fwrite(entries[i].type, 1, 4, output);
        uint32_t entry_size_be = htonl((uint32_t)size + 8);
        fwrite(&entry_size_be, sizeof(entry_size_be), 1, output);
        fwrite(bytes, 1, (size_t)size, output);
        free(bytes);
    }

    fclose(output);
    return 0;
}
