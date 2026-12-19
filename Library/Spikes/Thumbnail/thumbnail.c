// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

#include <dirent.h>
#include <mpv/client.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

static double monotonic_seconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1e9;
}

static int is_empty_directory(const char *path) {
    DIR *directory = opendir(path);
    if (!directory) return 0;
    struct dirent *entry;
    int empty = 1;
    while ((entry = readdir(directory))) {
        if (strcmp(entry->d_name, ".") && strcmp(entry->d_name, "..")) {
            empty = 0;
            break;
        }
    }
    closedir(directory);
    return empty;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: thumbnail INPUT EXISTING_EMPTY_OUTPUT_DIRECTORY\n");
        return 2;
    }
    char *input = realpath(argv[1], NULL);
    char *directory = realpath(argv[2], NULL);
    struct stat info;
    if (!input || stat(input, &info) || !S_ISREG(info.st_mode) ||
        !directory || !is_empty_directory(directory)) {
        fprintf(stderr, "A local regular file and empty output directory are required.\n");
        free(input);
        free(directory);
        return 2;
    }

    const double started = monotonic_seconds();
    int succeeded = 0;
    mpv_handle *mpv = mpv_create();
    if (!mpv) {
        fprintf(stderr, "Could not create a libmpv handle.\n");
        goto cleanup_paths;
    }
    const char *options[][2] = {
        {"config", "no"}, {"terminal", "no"}, {"input-default-bindings", "no"},
        {"load-scripts", "no"}, {"autoload-files", "no"}, {"ytdl", "no"},
        {"aid", "no"}, {"ao", "null"}, {"audio-display", "no"}, {"sid", "no"},
        {"vo", "image"}, {"vo-image-format", "jpg"}, {"vo-image-outdir", directory},
        {"vf", "lavfi=[scale=480:-2]"}, {"start", "0.25"}, {"frames", "1"}
    };
    for (size_t i = 0; i < sizeof options / sizeof options[0]; ++i) {
        int result = mpv_set_option_string(mpv, options[i][0], options[i][1]);
        if (result < 0) {
            fprintf(stderr, "mpv option %s: %s\n", options[i][0], mpv_error_string(result));
            goto cleanup_handle;
        }
    }
    int result = mpv_initialize(mpv);
    if (result < 0) {
        fprintf(stderr, "mpv_initialize: %s\n", mpv_error_string(result));
        goto cleanup_handle;
    }
    const char *command[] = {"loadfile", input, "replace", NULL};
    result = mpv_command_async(mpv, 1, command);
    if (result < 0) {
        fprintf(stderr, "loadfile: %s\n", mpv_error_string(result));
        goto cleanup_handle;
    }
    const double deadline = monotonic_seconds() + 5;
    for (;;) {
        const double remaining = deadline - monotonic_seconds();
        if (remaining <= 0) {
            fprintf(stderr, "Timed out waiting for a thumbnail.\n");
            break;
        }
        const mpv_event *event = mpv_wait_event(mpv, remaining);
        if (event->event_id == MPV_EVENT_COMMAND_REPLY && event->error < 0) {
            fprintf(stderr, "loadfile: %s\n", mpv_error_string(event->error));
            break;
        }
        if (event->event_id == MPV_EVENT_END_FILE) {
            const mpv_event_end_file *end = event->data;
            if (end && end->reason == MPV_END_FILE_REASON_EOF) succeeded = 1;
            else fprintf(stderr, "No thumbnail: %s\n", end && end->error < 0
                         ? mpv_error_string(end->error) : "unexpected end of media");
            break;
        }
        if (event->event_id == MPV_EVENT_SHUTDOWN) break;
    }

cleanup_handle:
    mpv_terminate_destroy(mpv);
cleanup_paths:
    free(input);
    free(directory);
    if (succeeded) printf("%.3f\n", (monotonic_seconds() - started) * 1000);
    return succeeded ? 0 : 1;
}
