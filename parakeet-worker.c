// Small front-end for whisper.cpp's libparakeet (NVIDIA Parakeet TDT).
//
//   parakeet-worker batch <model> <16k-mono-s16.wav> <vad.txt> <out.csv>
//       Transcribes the speech regions found by whisper-vad-speech-segments (vad.txt is its
//       output) and writes sentence-level rows: start,end,text (milliseconds).
//   parakeet-worker serve <model>
//       Keeps the model loaded. Reads requests from stdin: uint32 n, then n float32 samples
//       (16 kHz mono); writes one line of text per request. n = 0 exits.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ggml-backend.h"
#include "parakeet.h"

static void quiet(enum ggml_log_level l, const char *t, void *u) { (void)l; (void)t; (void)u; }

static struct parakeet_context *load(const char *path) {
    parakeet_log_set(quiet, NULL);
    ggml_log_set(quiet, NULL);
    ggml_backend_load_all();
    struct parakeet_context *ctx = parakeet_init_from_file_with_params(path, parakeet_context_default_params());
    if (!ctx) fprintf(stderr, "failed to load model %s\n", path);
    return ctx;
}

static int run(struct parakeet_context *ctx, const float *s, int n) {
    struct parakeet_full_params p = parakeet_full_default_params(PARAKEET_SAMPLING_GREEDY);
    p.n_threads = 4;
    return parakeet_full(ctx, p, s, n);
}

// Append a token's text ("▁" marks a word start) to buf.
static void append_token(char *buf, size_t cap, const char *tok) {
    size_t len = strlen(buf);
    if (strncmp(tok, "\xE2\x96\x81", 3) == 0) {  // U+2581
        if (len > 0 && len + 1 < cap) { buf[len++] = ' '; buf[len] = 0; }
        tok += 3;
    }
    strncat(buf, tok, cap - strlen(buf) - 1);
}

static void csv_row(FILE *out, long t0, long t1, const char *text) {
    while (*text == ' ') text++;
    if (!*text) return;
    fprintf(out, "%ld,%ld,\"", t0, t1);
    for (const char *c = text; *c; c++) { if (*c == '"') fputc('"', out); fputc(*c, out); }
    fputs("\"\n", out);
}

// ---- batch ---------------------------------------------------------------

static float *read_wav(const char *path, int *n_out) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    char id[4]; uint32_t size;
    fseek(f, 12, SEEK_SET);
    while (fread(id, 1, 4, f) == 4 && fread(&size, 4, 1, f) == 1) {
        if (memcmp(id, "data", 4) == 0) {
            int n = size / 2;
            int16_t *raw = malloc(size);
            n = (int)fread(raw, 2, n, f);
            float *s = malloc(sizeof(float) * (n > 0 ? n : 1));
            for (int i = 0; i < n; i++) s[i] = raw[i] / 32768.0f;
            free(raw); fclose(f);
            *n_out = n;
            return s;
        }
        fseek(f, size + (size & 1), SEEK_CUR);
    }
    fclose(f);
    return NULL;
}

typedef struct { long t0, t1; } span;  // centiseconds

static int batch(const char *model, const char *wav, const char *vad, const char *out_path) {
    int n = 0;
    float *s = read_wav(wav, &n);
    if (!s) { fprintf(stderr, "can't read %s (need 16 kHz mono 16-bit wav)\n", wav); return 1; }
    long total = (long)n * 100 / 16000;

    // Parse "Speech segment i: start = X, end = Y" (centiseconds).
    span segs[20000]; int ns = 0;
    FILE *v = fopen(vad, "r");
    char line[512];
    while (v && fgets(line, sizeof line, v) && ns < 20000) {
        double a, b;
        const char *p = strstr(line, "start =");
        if (p && sscanf(p, "start = %lf, end = %lf", &a, &b) == 2) segs[ns++] = (span){(long)a, (long)b};
    }
    if (v) fclose(v);

    // Regions to transcribe: VAD speech, padded, with gaps under 5 s kept (so quiet speech the
    // VAD missed isn't dropped), each at most ~60 s, cut in pauses.
    span reg[20000]; int nr = 0;
    for (int i = 0; i < ns; i++) {
        long a = segs[i].t0 - 30 < 0 ? 0 : segs[i].t0 - 30;
        long b = segs[i].t1 + 30 > total ? total : segs[i].t1 + 30;
        if (nr && a - reg[nr - 1].t1 < 500 && b - reg[nr - 1].t0 <= 6000) {
            reg[nr - 1].t1 = b;
        } else {
            reg[nr++] = (span){a, b};
        }
    }

    struct parakeet_context *ctx = load(model);
    if (!ctx) return 1;
    FILE *out = fopen(out_path, "w");
    fputs("start,end,text\n", out);
    char sent[16384];
    for (int r = 0; r < nr; r++) {
        long off = reg[r].t0;
        int i0 = (int)(reg[r].t0 * 160), i1 = (int)(reg[r].t1 * 160);
        if (i1 > n) i1 = n;
        if (i1 - i0 < 1600) continue;  // < 0.1 s
        if (run(ctx, s + i0, i1 - i0) != 0) continue;
        // Re-split into sentences using token timestamps.
        sent[0] = 0; long st = -1, et = 0;
        for (int g = 0; g < parakeet_full_n_segments(ctx); g++) {
            for (int k = 0; k < parakeet_full_n_tokens(ctx, g); k++) {
                parakeet_token_data d = parakeet_full_get_token_data(ctx, g, k);
                const char *tok = parakeet_full_get_token_text(ctx, g, k);
                if (!tok || !*tok) continue;
                // Long pause inside a region also ends the sentence.
                if (st >= 0 && d.is_word_start && d.t0 - et > 150) {
                    csv_row(out, (off + st) * 10, (off + et) * 10, sent);
                    sent[0] = 0; st = -1;
                }
                if (st < 0) st = d.t0;
                append_token(sent, sizeof sent, tok);
                et = d.t1;
                size_t L = strlen(tok);
                char last = tok[L - 1];
                if ((last == '.' || last == '?' || last == '!') && strlen(sent) > 1) {
                    csv_row(out, (off + st) * 10, (off + et) * 10, sent);
                    sent[0] = 0; st = -1;
                }
            }
        }
        if (st >= 0) csv_row(out, (off + st) * 10, (off + et) * 10, sent);
        fflush(out);
        fprintf(stderr, "\r  %ld%%", total ? reg[r].t1 * 100 / total : 100);
    }
    fprintf(stderr, "\r      \r");
    fclose(out);
    parakeet_free(ctx);
    free(s);
    return 0;
}

// ---- serve ---------------------------------------------------------------

static int serve(const char *model) {
    struct parakeet_context *ctx = load(model);
    if (!ctx) return 1;
    printf("ready\n"); fflush(stdout);
    uint32_t n;
    float *buf = NULL; size_t cap = 0;
    char text[16384];
    while (fread(&n, 4, 1, stdin) == 1 && n > 0) {
        if (n > cap) { cap = n; buf = realloc(buf, cap * sizeof(float)); }
        if (fread(buf, sizeof(float), n, stdin) != n) break;
        text[0] = 0;
        if (run(ctx, buf, (int)n) == 0) {
            for (int g = 0; g < parakeet_full_n_segments(ctx); g++) {
                const char *t = parakeet_full_get_segment_text(ctx, g);
                if (t) { if (text[0]) strncat(text, " ", sizeof text - strlen(text) - 1);
                         strncat(text, t, sizeof text - strlen(text) - 1); }
            }
        }
        for (char *c = text; *c; c++) if (*c == '\n' || *c == '\r') *c = ' ';
        printf("%s\n", text); fflush(stdout);
    }
    parakeet_free(ctx);
    free(buf);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 6 && strcmp(argv[1], "batch") == 0) return batch(argv[2], argv[3], argv[4], argv[5]);
    if (argc == 3 && strcmp(argv[1], "serve") == 0) return serve(argv[2]);
    fprintf(stderr, "usage: parakeet-worker batch <model> <wav> <vad.txt> <out.csv>\n"
                    "       parakeet-worker serve <model>\n");
    return 2;
}
