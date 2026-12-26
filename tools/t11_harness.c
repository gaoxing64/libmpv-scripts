/* Standalone ARM64 T11 transcode & T12/T13 probe harness.
 * Dynamically loads ONLY the specified libmpv.so via dlopen (no fallback!),
 * verifies its real loaded path via dladdr, runs mpv encode mode to transcode
 * HEVC + non-AAC audio -> H.264 + AAC MP4 (or runs stream-record / probe),
 * cleanly terminates mpv to flush the muxer trailer, and reports elapsed time
 * and peak RSS.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

typedef struct mpv_handle mpv_handle;
typedef enum mpv_event_id {
    MPV_EVENT_NONE = 0,
    MPV_EVENT_SHUTDOWN = 1,
    MPV_EVENT_LOG_MESSAGE = 2,
    MPV_EVENT_END_FILE = 7,
    MPV_EVENT_FILE_LOADED = 8,
} mpv_event_id;

typedef struct mpv_event_log_message {
    const char *prefix;
    const char *level;
    const char *text;
    int log_level;
} mpv_event_log_message;

typedef struct mpv_event_end_file {
    int reason; /* 0=EOF, 2=STOP, 3=QUIT, 4=ERROR, 5=REDIRECT */
    int error;
    long long playlist_entry_id;
    long long playlist_insert_id;
    int playlist_insert_num_entries;
} mpv_event_end_file;

typedef struct mpv_event {
    mpv_event_id event_id;
    int error;
    unsigned long long reply_userdata;
    void *data;
} mpv_event;

static int (*p_mpv_initialize)(mpv_handle *);
static mpv_handle *(*p_mpv_create)(void);
static void (*p_mpv_terminate_destroy)(mpv_handle *);
static int (*p_mpv_set_option_string)(mpv_handle *, const char *, const char *);
static int (*p_mpv_set_property_string)(mpv_handle *, const char *, const char *);
static char *(*p_mpv_get_property_string)(mpv_handle *, const char *);
static void (*p_mpv_free)(void *);
static int (*p_mpv_command)(mpv_handle *, const char **);
static int (*p_mpv_request_log_messages)(mpv_handle *, const char *);
static mpv_event *(*p_mpv_wait_event)(mpv_handle *, double);
static const char *(*p_mpv_error_string)(int);

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static int load_mpv(const char *lib_path) {
    void *h = dlopen(lib_path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        fprintf(stderr, "ERROR: dlopen(%s) failed: %s\n", lib_path, dlerror());
        return -1;
    }
    p_mpv_create = dlsym(h, "mpv_create");
    p_mpv_initialize = dlsym(h, "mpv_initialize");
    p_mpv_terminate_destroy = dlsym(h, "mpv_terminate_destroy");
    p_mpv_set_option_string = dlsym(h, "mpv_set_option_string");
    p_mpv_set_property_string = dlsym(h, "mpv_set_property_string");
    p_mpv_get_property_string = dlsym(h, "mpv_get_property_string");
    p_mpv_free = dlsym(h, "mpv_free");
    p_mpv_command = dlsym(h, "mpv_command");
    p_mpv_request_log_messages = dlsym(h, "mpv_request_log_messages");
    p_mpv_wait_event = dlsym(h, "mpv_wait_event");
    p_mpv_error_string = dlsym(h, "mpv_error_string");

    if (!p_mpv_create || !p_mpv_initialize || !p_mpv_terminate_destroy ||
        !p_mpv_set_option_string || !p_mpv_set_property_string ||
        !p_mpv_get_property_string || !p_mpv_free || !p_mpv_command ||
        !p_mpv_request_log_messages || !p_mpv_wait_event || !p_mpv_error_string) {
        fprintf(stderr, "ERROR: missing required mpv_* symbol(s)\n");
        return -1;
    }
    Dl_info info;
    if (dladdr((void *)p_mpv_create, &info) && info.dli_fname) {
        printf("LOADED_LIB=%s BASE=%p\n", info.dli_fname, info.dli_fbase);
    } else {
        fprintf(stderr, "ERROR: dladdr failed for mpv_create\n");
        return -1;
    }
    return 0;
}

static void print_prop(mpv_handle *ctx, const char *name) {
    char *v = p_mpv_get_property_string(ctx, name);
    printf("PROP %s=%s\n", name, v ? v : "<null>");
    if (v) p_mpv_free(v);
}

static int run_transcode(const char *input, const char *output, const char *ovc, const char *oac) {
    unlink(output);
    mpv_handle *ctx = p_mpv_create();
    if (!ctx) { fprintf(stderr, "mpv_create failed\n"); return 2; }

    p_mpv_request_log_messages(ctx, getenv("T11_DEBUG") ? "v" : "info");
    p_mpv_set_option_string(ctx, "config", "no");
    p_mpv_set_option_string(ctx, "load-scripts", "no");
    p_mpv_set_option_string(ctx, "terminal", "no");
    p_mpv_set_option_string(ctx, "keep-open", "no");
    p_mpv_set_option_string(ctx, "o", output);
    p_mpv_set_option_string(ctx, "of", "mp4");
    p_mpv_set_option_string(ctx, "ovc", ovc);
    p_mpv_set_option_string(ctx, "ovcopts", "preset=veryfast,crf=23");
    p_mpv_set_option_string(ctx, "vf", "format=yuv420p");
    p_mpv_set_option_string(ctx, "oac", oac);
    p_mpv_set_option_string(ctx, "oacopts", "b=96k");
    p_mpv_set_option_string(ctx, "ofopts", "movflags=+faststart");

    fprintf(stderr, "STEP: mpv_initialize\n");
    int rc = p_mpv_initialize(ctx);
    fprintf(stderr, "STEP: mpv_initialize rc=%d\n", rc);
    if (rc < 0) {
        fprintf(stderr, "ERROR: mpv_initialize failed: %d (%s)\n", rc, p_mpv_error_string(rc));
        p_mpv_terminate_destroy(ctx);
        return 3;
    }

    print_prop(ctx, "mpv-version");
    print_prop(ctx, "ffmpeg-version");
    print_prop(ctx, "options/load-stats-overlay");

    double t0 = now_sec();
    const char *cmd[] = {"loadfile", input, NULL};
    rc = p_mpv_command(ctx, cmd);
    if (rc < 0) {
        fprintf(stderr, "ERROR: loadfile failed: %d (%s)\n", rc, p_mpv_error_string(rc));
        p_mpv_terminate_destroy(ctx);
        return 4;
    }

    int encode_error = 0;
    int eof_reason = -1;
    int eof_error = 0;
    int saw_file_loaded = 0;
    for (;;) {
        mpv_event *ev = p_mpv_wait_event(ctx, 1.0);
        if (!ev) continue;
        if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *m = ev->data;
            if (m && (getenv("T11_DEBUG") || strcmp(m->level, "error") == 0 || strcmp(m->level, "fatal") == 0 ||
                      strstr(m->prefix, "encode") || strstr(m->prefix, "lavc") || strstr(m->prefix, "cplayer"))) {
                printf("[%s][%s] %s", m->level, m->prefix, m->text);
                fflush(stdout);
                if ((strcmp(m->level, "error") == 0 || strcmp(m->level, "fatal") == 0) &&
                    (strstr(m->prefix, "encode") || strstr(m->text, "codec") ||
                     strstr(m->text, "encoder") || strstr(m->text, "Could not open") ||
                     strstr(m->text, "Failed") || strstr(m->text, "not found"))) {
                    encode_error = 1;
                }
            }
        } else if (ev->event_id == MPV_EVENT_FILE_LOADED) {
            saw_file_loaded = 1;
            print_prop(ctx, "video-codec");
            print_prop(ctx, "audio-codec");
        } else if (ev->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = ev->data;
            eof_reason = ef->reason;
            eof_error = ef->error;
            printf("END_FILE reason=%d error=%d (%s)\n", ef->reason, ef->error, p_mpv_error_string(ef->error));
            break;
        } else if (ev->event_id == MPV_EVENT_SHUTDOWN) {
            printf("SHUTDOWN\n");
            break;
        }
        if (now_sec() - t0 > 45.0) {
            fprintf(stderr, "ERROR: timeout after 45s\n");
            encode_error = 1;
            break;
        }
    }

    fprintf(stderr, "STEP: mpv_terminate_destroy\n");
    p_mpv_terminate_destroy(ctx);
    fprintf(stderr, "STEP: mpv_terminate_destroy done\n");
    double elapsed = now_sec() - t0;

    struct rusage ru;
    getrusage(RUSAGE_SELF, &ru);
    struct stat st;
    long long fsize = (stat(output, &st) == 0) ? (long long)st.st_size : -1;
    printf("RESULT elapsed=%.3fs peak_rss_kb=%ld output_size=%lld eof_reason=%d eof_error=%d loaded=%d encode_error=%d\n",
           elapsed, ru.ru_maxrss, fsize, eof_reason, eof_error, saw_file_loaded, encode_error);

    if (encode_error || eof_reason != 0 || eof_error < 0 || !saw_file_loaded || fsize <= 0) {
        return 5;
    }
    return 0;
}

static int run_record(const char *input, const char *output) {
    unlink(output);
    mpv_handle *ctx = p_mpv_create();
    if (!ctx) return 2;
    p_mpv_request_log_messages(ctx, getenv("T11_DEBUG") ? "v" : "info");
    p_mpv_set_option_string(ctx, "config", "no");
    p_mpv_set_option_string(ctx, "load-scripts", "no");
    p_mpv_set_option_string(ctx, "vo", "null");
    p_mpv_set_option_string(ctx, "ao", "null");
    p_mpv_set_option_string(ctx, "keep-open", "no");
    int rc = p_mpv_initialize(ctx);
    if (rc < 0) { p_mpv_terminate_destroy(ctx); return 3; }
    print_prop(ctx, "mpv-version");
    print_prop(ctx, "options/load-stats-overlay");

    const char *cmd[] = {"loadfile", input, NULL};
    p_mpv_command(ctx, cmd);

    int rec_started = 0, rec_failed = 0, eof_reason = -1, eof_error = 0;
    double t0 = now_sec();
    for (;;) {
        mpv_event *ev = p_mpv_wait_event(ctx, 0.2);
        if (!ev) continue;
        if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *m = ev->data;
            if (m && (strstr(m->prefix, "recorder") || strstr(m->prefix, "lavf") ||
                      strcmp(m->level, "error") == 0 || strcmp(m->level, "fatal") == 0)) {
                printf("[%s][%s] %s", m->level, m->prefix, m->text);
                if (strstr(m->text, "Output format not found") || strstr(m->text, "Disabling recording")) {
                    rec_failed = 1;
                }
            }
        } else if (ev->event_id == MPV_EVENT_FILE_LOADED && !rec_started) {
            print_prop(ctx, "video-codec");
            print_prop(ctx, "audio-codec");
            int s = p_mpv_set_property_string(ctx, "stream-record", output);
            printf("SET stream-record rc=%d\n", s);
            print_prop(ctx, "stream-record");
            rec_started = 1;
        } else if (ev->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = ev->data;
            eof_reason = ef->reason;
            eof_error = ef->error;
            break;
        } else if (ev->event_id == MPV_EVENT_SHUTDOWN) {
            break;
        }
        if (now_sec() - t0 > 60.0) break;
    }
    p_mpv_set_property_string(ctx, "stream-record", "");
    print_prop(ctx, "stream-record");
    p_mpv_terminate_destroy(ctx);
    struct stat st;
    long long fsize = (stat(output, &st) == 0) ? (long long)st.st_size : -1;
    printf("RECORD_RESULT output_size=%lld rec_failed=%d eof_reason=%d eof_error=%d\n",
           fsize, rec_failed, eof_reason, eof_error);
    return (rec_failed || fsize <= 0 || eof_reason != 0) ? 5 : 0;
}

static int run_probe(const char *input) {
    mpv_handle *ctx = p_mpv_create();
    if (!ctx) return 2;
    p_mpv_request_log_messages(ctx, "warn");
    p_mpv_set_option_string(ctx, "config", "no");
    p_mpv_set_option_string(ctx, "load-scripts", "yes");
    p_mpv_set_option_string(ctx, "vo", "null");
    p_mpv_set_option_string(ctx, "ao", "null");
    p_mpv_set_option_string(ctx, "hwdec", "no");
    p_mpv_set_option_string(ctx, "keep-open", "no");
    int rc = p_mpv_initialize(ctx);
    if (rc < 0) { p_mpv_terminate_destroy(ctx); return 3; }
    print_prop(ctx, "mpv-version");
    print_prop(ctx, "ffmpeg-version");
    print_prop(ctx, "options/load-stats-overlay");

    const char *cmd[] = {"loadfile", input, NULL};
    p_mpv_command(ctx, cmd);

    int loaded = 0, eof_reason = -1, eof_error = 0;
    double t0 = now_sec();
    for (;;) {
        mpv_event *ev = p_mpv_wait_event(ctx, 0.2);
        if (!ev) continue;
        if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *m = ev->data;
            if (m) printf("[%s][%s] %s", m->level, m->prefix, m->text);
        } else if (ev->event_id == MPV_EVENT_FILE_LOADED) {
            loaded = 1;
            print_prop(ctx, "video-codec");
            print_prop(ctx, "width");
            print_prop(ctx, "height");
            print_prop(ctx, "audio-codec");
            print_prop(ctx, "duration");
            print_prop(ctx, "decoder-list");
        } else if (ev->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = ev->data;
            eof_reason = ef->reason;
            eof_error = ef->error;
            break;
        }
        if (now_sec() - t0 > 60.0) break;
    }
    p_mpv_terminate_destroy(ctx);
    printf("PROBE_RESULT loaded=%d eof_reason=%d eof_error=%d\n", loaded, eof_reason, eof_error);
    return (loaded && eof_reason == 0 && eof_error >= 0) ? 0 : 5;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    if (argc < 4) {
        fprintf(stderr, "Usage:\n"
                "  %s <libmpv.so> transcode <input> <output.mp4> [ovc] [oac]\n"
                "  %s <libmpv.so> record <input> <output>\n"
                "  %s <libmpv.so> probe <input>\n", argv[0], argv[0], argv[0]);
        return 1;
    }
    if (load_mpv(argv[1]) != 0) return 1;
    if (strcmp(argv[2], "transcode") == 0 && argc >= 5) {
        const char *ovc = (argc >= 6) ? argv[5] : "libx264";
        const char *oac = (argc >= 7) ? argv[6] : "aac";
        return run_transcode(argv[3], argv[4], ovc, oac);
    } else if (strcmp(argv[2], "record") == 0 && argc >= 5) {
        return run_record(argv[3], argv[4]);
    } else if (strcmp(argv[2], "probe") == 0) {
        return run_probe(argv[3]);
    }
    fprintf(stderr, "Unknown mode: %s\n", argv[2]);
    return 1;
}
