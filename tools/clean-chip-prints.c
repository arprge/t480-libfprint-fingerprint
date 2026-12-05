#include <libfprint-2/fprint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    gboolean do_clear = (argc > 1 && strcmp(argv[1], "--clear-storage") == 0);

    g_autoptr(FpContext) ctx = fp_context_new();
    GPtrArray *devices = fp_context_get_devices(ctx);
    if (!devices || devices->len == 0) {
        fprintf(stderr, "No libfprint devices found.\n");
        return 1;
    }

    FpDevice *dev = g_ptr_array_index(devices, 0);
    g_autoptr(GError) err = NULL;

    printf("Opening %s (%s)...\n", fp_device_get_name(dev), fp_device_get_driver(dev));
    if (!fp_device_open_sync(dev, NULL, &err)) {
        fprintf(stderr, "Failed to open device: %s\n", err->message);
        return 1;
    }

    if (do_clear) {
        printf("Clearing DB storage partition...\n");
        if (!fp_device_clear_storage_sync(dev, NULL, &err)) {
            fprintf(stderr, "clear_storage FAILED: %s\n", err ? err->message : "unknown error");
            fp_device_close_sync(dev, NULL, NULL);
            return 1;
        }
        printf("clear_storage OK!\n");
    }

    g_clear_error(&err);
    g_autoptr(GPtrArray) after = fp_device_list_prints_sync(dev, NULL, &err);
    printf("Remaining on-chip records: %u\n", after ? after->len : 0);

    fp_device_close_sync(dev, NULL, NULL);
    return 0;
}
