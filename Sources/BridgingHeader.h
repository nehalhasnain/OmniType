#ifndef OMNITYPE_BRIDGING_HEADER_H
#define OMNITYPE_BRIDGING_HEADER_H

#include <dispatch/dispatch.h>
#include <stdio.h>
#include <time.h>
#include <zlib.h>
#include "tinyasr.h"
#include "tinylid.h"

static inline void omnitype_gcd_parallel_for(void *user, size_t n, tinyasr_task task, void *ctx) {
    (void)user;
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

static inline void omnitype_tinyasr_use_gcd(tinyasr_models *m, uint32_t threads) {
    if (m != NULL && threads > 1) {
        tinyasr_set_parallel_for(m, omnitype_gcd_parallel_for, NULL, threads);
    }
}

static inline void omnitype_tinylid_use_gcd(TinylidModel *m, uint32_t threads) {
    if (m != NULL && threads > 1) {
        tinylid_set_parallel_for(m, omnitype_gcd_parallel_for, NULL, threads);
    }
}

static inline double omnitype_monotonic_seconds(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

static inline int omnitype_gunzip_file(const char *src_gz, const char *dst_path) {
    if (src_gz == NULL || dst_path == NULL) {
        return -1;
    }
    gzFile gz = gzopen(src_gz, "rb");
    if (gz == NULL) {
        return -2;
    }
    FILE *out = fopen(dst_path, "wb");
    if (out == NULL) {
        gzclose(gz);
        return -3;
    }

    unsigned char buf[65536];
    int status = 0;
    for (;;) {
        int n = gzread(gz, buf, sizeof(buf));
        if (n > 0) {
            if (fwrite(buf, 1, (size_t)n, out) != (size_t)n) {
                status = -4;
                break;
            }
        } else if (n == 0) {
            int errnum = 0;
            (void)gzerror(gz, &errnum);
            if (errnum != Z_OK && errnum != Z_STREAM_END) {
                status = -5;
            }
            break;
        } else {
            status = -6;
            break;
        }
    }

    if (fclose(out) != 0 && status == 0) {
        status = -7;
    }
    if (gzclose(gz) != Z_OK && status == 0) {
        status = -8;
    }
    return status;
}

#endif
