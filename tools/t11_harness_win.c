/*
 * Standalone Windows T11 / T12 probe harness for libmpv-2.dll.
 * Loads ONLY the explicitly passed DLL path via LoadLibraryA (never searches PATH
 * for another FFmpeg) and prints the resolved module path via GetModuleFileNameA.
 *
 * Usage:
 *   t11_harness.exe <path\to\libmpv-2.dll> transcode <input> <output.mp4> [ovc] [oac]
 *   t11_harness.exe <path\to\libmpv-2.dll> record    <input> <output>
 *   t11_harness.exe <path\to\libmpv-2.dll> probe     <input>
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

typedef struct mpv_handle mpv_handle;
typedef enum mpv_event_id {
    MPV_EVENT_NONE = 0,
    MPV_EVENT_SHUTDOWN = 1,
    MPV_EVENT_LOG_MESSAGE = 2,
    MPV_EVENT_START_FILE = 6,
    MPV_EVENT_END_FILE = 7,
    MPV_EVENT_FILE_LOADED = 8
} mpv_event_id;

typedef struct mpv_event_log_message {
    const char *prefix;
    const char *level;
    const char *text;
    int log_level;
} mpv_event_log_message;

typedef struct mpv_event_end_file {
    int reason;
    int error;
    int64_t playlist_entry_id;
    int64_t playlist_insert_id;
    int playlist_insert_num_entries;
} mpv_event_end_file;

typedef struct mpv_event {
    mpv_event_id event_id;
    int error;
    uint64_t reply_userdata;
    void *data;
} mpv_event;

typedef mpv_handle *(*fn_create)(void);
typedef int (*fn_init)(mpv_handle *);
typedef void (*fn_destroy)(mpv_handle *);
typedef int (*fn_set_opt)(mpv_handle *, const char *, const char *);
typedef char *(*fn_get_prop)(mpv_handle *, const char *);
typedef void (*fn_free)(void *);
typedef int (*fn_cmd)(mpv_handle *, const char **);
typedef mpv_event *(*fn_wait)(mpv_handle *, double);
typedef int (*fn_req_log)(mpv_handle *, const char *);

static int set_opt_checked(fn_set_opt f, mpv_handle *ctx, const char *k, const char *v) {
    int rc = f(ctx, k, v);
    if (rc < 0) fprintf(stderr, "WARN: set_option(%s=%s) -> %d\n", k, v, rc);
    return rc;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "Usage:\n  %s <libmpv-2.dll> transcode <in> <out.mp4> [ovc] [oac]\n  %s <libmpv-2.dll> record <in> <out>\n  %s <libmpv-2.dll> probe <in>\n", argv[0], argv[0], argv[0]);
        return 2;
    }
    const char *dll_path = argv[1];
    const char *mode = argv[2];
    const char *input = argv[3];
    const char *output = (argc >= 5) ? argv[4] : NULL;
    const char *ovc = (argc >= 6) ? argv[5] : "libx264";
    const char *oac = (argc >= 7) ? argv[6] : "aac";

    HMODULE h = LoadLibraryA(dll_path);
    if (!h) {
        fprintf(stderr, "ERROR: LoadLibraryA(%s) failed: %lu\n", dll_path, GetLastError());
        return 3;
    }
    char loaded[MAX_PATH] = {0};
    GetModuleFileNameA(h, loaded, MAX_PATH);
    printf("LOADED_LIB=%s\n", loaded);

    fn_create mpv_create = (fn_create)GetProcAddress(h, "mpv_create");
    fn_init mpv_initialize = (fn_init)GetProcAddress(h, "mpv_initialize");
    fn_destroy mpv_terminate_destroy = (fn_destroy)GetProcAddress(h, "mpv_terminate_destroy");
    fn_set_opt mpv_set_option_string = (fn_set_opt)GetProcAddress(h, "mpv_set_option_string");
    fn_set_opt mpv_set_property_string = (fn_set_opt)GetProcAddress(h, "mpv_set_property_string");
    fn_get_prop mpv_get_property_string = (fn_get_prop)GetProcAddress(h, "mpv_get_property_string");
    fn_free mpv_free = (fn_free)GetProcAddress(h, "mpv_free");
    fn_cmd mpv_command = (fn_cmd)GetProcAddress(h, "mpv_command");
    fn_wait mpv_wait_event = (fn_wait)GetProcAddress(h, "mpv_wait_event");
    fn_req_log mpv_request_log_messages = (fn_req_log)GetProcAddress(h, "mpv_request_log_messages");

    if (!mpv_create || !mpv_initialize || !mpv_terminate_destroy || !mpv_set_option_string || !mpv_command || !mpv_wait_event) {
        fprintf(stderr, "ERROR: missing required mpv_* exports in %s\n", loaded);
        return 4;
    }

    mpv_handle *ctx = mpv_create();
    if (!ctx) { fprintf(stderr, "ERROR: mpv_create failed\n"); return 4; }
    if (mpv_request_log_messages) mpv_request_log_messages(ctx, "info");
    set_opt_checked(mpv_set_option_string, ctx, "config", "no");
    set_opt_checked(mpv_set_option_string, ctx, "terminal", "no");
    set_opt_checked(mpv_set_option_string, ctx, "idle", "no");
    set_opt_checked(mpv_set_option_string, ctx, "keep-open", "no");

    int is_transcode = strcmp(mode, "transcode") == 0;
    int is_record = strcmp(mode, "record") == 0;
    int is_probe = strcmp(mode, "probe") == 0;
    if (!is_transcode && !is_record && !is_probe) {
        fprintf(stderr, "Unknown mode: %s\n", mode);
        mpv_terminate_destroy(ctx);
        return 2;
    }

    if (is_transcode) {
        if (!output) { fprintf(stderr, "ERROR: missing output path\n"); mpv_terminate_destroy(ctx); return 2; }
        DeleteFileA(output);
        set_opt_checked(mpv_set_option_string, ctx, "o", output);
        set_opt_checked(mpv_set_option_string, ctx, "of", "mp4");
        set_opt_checked(mpv_set_option_string, ctx, "ofopts", "movflags=+faststart");
        set_opt_checked(mpv_set_option_string, ctx, "ovc", ovc);
        set_opt_checked(mpv_set_option_string, ctx, "ovcopts", "preset=veryfast,crf=23");
        set_opt_checked(mpv_set_option_string, ctx, "vf", "format=yuv420p");
        set_opt_checked(mpv_set_option_string, ctx, "oac", oac);
        set_opt_checked(mpv_set_option_string, ctx, "oacopts", "b=128k");
        set_opt_checked(mpv_set_option_string, ctx, "oautofps", "yes");
        set_opt_checked(mpv_set_option_string, ctx, "oharddup", "yes");
        set_opt_checked(mpv_set_option_string, ctx, "ao", "null");
        set_opt_checked(mpv_set_option_string, ctx, "vo", "null");
        set_opt_checked(mpv_set_option_string, ctx, "hwdec", "no");
    } else if (is_record) {
        if (!output) { fprintf(stderr, "ERROR: missing output path\n"); mpv_terminate_destroy(ctx); return 2; }
        DeleteFileA(output);
        set_opt_checked(mpv_set_option_string, ctx, "stream-record", output);
        set_opt_checked(mpv_set_option_string, ctx, "ao", "null");
        set_opt_checked(mpv_set_option_string, ctx, "vo", "null");
    } else {
        set_opt_checked(mpv_set_option_string, ctx, "ao", "null");
        set_opt_checked(mpv_set_option_string, ctx, "vo", "null");
    }

    int init_rc = mpv_initialize(ctx);
    if (init_rc < 0) {
        fprintf(stderr, "ERROR: mpv_initialize failed: %d\n", init_rc);
        mpv_terminate_destroy(ctx);
        return 5;
    }
    if (mpv_get_property_string && mpv_free) {
        const char *props[] = {"mpv-version", "ffmpeg-version", "options/load-stats-overlay", NULL};
        for (int i = 0; props[i]; i++) {
            char *v = mpv_get_property_string(ctx, props[i]);
            printf("PROP %s=%s\n", props[i], v ? v : "");
            if (v) mpv_free(v);
        }
    }

    LARGE_INTEGER freq, t0, t1;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&t0);

    const char *cmd[] = {"loadfile", input, NULL};
    int cmd_rc = mpv_command(ctx, cmd);
    if (cmd_rc < 0) {
        fprintf(stderr, "ERROR: loadfile failed: %d\n", cmd_rc);
        mpv_terminate_destroy(ctx);
        return 6;
    }

    int eof_reason = -1, eof_error = 0, file_loaded = 0, encode_error = 0;
    for (;;) {
        mpv_event *ev = mpv_wait_event(ctx, 1.0);
        if (!ev) continue;
        if (ev->event_id == MPV_EVENT_LOG_MESSAGE && ev->data) {
            mpv_event_log_message *m = (mpv_event_log_message *)ev->data;
            if (m->level && (strcmp(m->level, "error") == 0 || strcmp(m->level, "fatal") == 0 || strcmp(m->level, "warn") == 0 || strcmp(m->prefix, "encode") == 0 || strcmp(m->prefix, "vo/lavc") == 0 || strcmp(m->prefix, "ao/lavc") == 0)) {
                printf("[%s][%s] %s", m->level, m->prefix ? m->prefix : "", m->text ? m->text : "");
                if (m->text && m->text[0] && m->text[strlen(m->text) - 1] != '\n') printf("\n");
                if (m->prefix && strcmp(m->prefix, "encode") == 0 && (strcmp(m->level, "error") == 0 || strcmp(m->level, "fatal") == 0)) encode_error = 1;
            }
        } else if (ev->event_id == MPV_EVENT_FILE_LOADED) {
            file_loaded = 1;
            if (mpv_get_property_string && mpv_free) {
                char *vc = mpv_get_property_string(ctx, "video-codec");
                char *ac = mpv_get_property_string(ctx, "audio-codec");
                printf("PROP video-codec=%s\nPROP audio-codec=%s\n", vc ? vc : "", ac ? ac : "");
                if (vc) mpv_free(vc);
                if (ac) mpv_free(ac);
            }
        } else if (ev->event_id == MPV_EVENT_END_FILE && ev->data) {
            mpv_event_end_file *ef = (mpv_event_end_file *)ev->data;
            eof_reason = ef->reason;
            eof_error = ef->error;
            printf("END_FILE reason=%d error=%d\n", eof_reason, eof_error);
            break;
        } else if (ev->event_id == MPV_EVENT_SHUTDOWN) {
            break;
        }
    }

    if (is_record && mpv_set_property_string) {
        mpv_set_property_string(ctx, "stream-record", "");
    }
    mpv_terminate_destroy(ctx);
    QueryPerformanceCounter(&t1);
    double elapsed = (double)(t1.QuadPart - t0.QuadPart) / (double)freq.QuadPart;

    long long out_size = -1;
    if (output) {
        WIN32_FILE_ATTRIBUTE_DATA fad;
        if (GetFileAttributesExA(output, GetFileExInfoStandard, &fad)) {
            out_size = ((long long)fad.nFileSizeHigh << 32) | fad.nFileSizeLow;
        }
    }
    printf("RESULT elapsed=%.3fs output_size=%lld eof_reason=%d eof_error=%d loaded=%d encode_error=%d\n",
           elapsed, out_size, eof_reason, eof_error, file_loaded, encode_error);
    if (!file_loaded || eof_error < 0 || encode_error) return 7;
    if ((is_transcode || is_record) && out_size <= 0) return 8;
    return 0;
}
