#!/bin/sh
# Self-contained benchmark for Intel Core i7-9700K validation of branchless
# extDict 18-byte fast path, dictFloor, and >64 KB
# withPrefix64k handoff in lib/lz4.c.
#
# Usage:
#   sh tests/bench_9700k_lz4_extdict_c2b.sh <input_file> [work_dir]
#   ROUNDS=5 CORE=0 sh tests/bench_9700k_lz4_extdict_c2b.sh ~/dev/bench/silesia.tar

set -eu

if [ $# -lt 1 ]; then
    echo "Usage: $0 <input_file> [work_dir]" >&2
    exit 1
fi

INPUT="$1"
WORK="${2:-/tmp/lz4-extdict-dec-bench-$$}"
ROUNDS="${ROUNDS:-5}"
CORE="${CORE:-0}"

# Resolve paths before any cd
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
case "$INPUT" in
    /*) ;;
    *) INPUT="$(pwd)/$INPUT" ;;
esac
case "$WORK" in
    /*) ;;
    *) WORK="$(pwd)/$WORK" ;;
esac

if [ ! -r "$INPUT" ]; then
    echo "ERROR: cannot read input file: $INPUT" >&2
    exit 1
fi

if command -v taskset >/dev/null 2>&1; then
    PIN="taskset -c $CORE"
else
    PIN=""
fi

DEV_COMMIT="4f844f69"
OPT_COMMIT="f93ddaa8"

rm -rf "$WORK"
mkdir -p "$WORK/bin" "$WORK/res"
trap 'rm -rf "$WORK"' EXIT

cat <<'EOF' > "$WORK/bench_extdict.c"
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define LZ4_STATIC_LINKING_ONLY
#include "lz4.h"
#include "lz4hc.h"
#include "lz4frame.h"

static double now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static size_t load_prefix(const char* path, char** out, size_t maxBytes)
{
    FILE* f = fopen(path, "rb");
    char* buf;
    size_t got;
    if (!f) { perror(path); exit(2); }
    buf = (char*)malloc(maxBytes);
    if (!buf) exit(2);
    got = fread(buf, 1, maxBytes, f);
    fclose(f);
    if (got < 2 * 1024 * 1024) { fprintf(stderr, "input must be >= 2 MB\n"); exit(2); }
    *out = buf;
    return got;
}

static void bench_dict(const char* name, const char* src, size_t totalSz,
                       const char* dict, int dictSz, int blkSz, int level, int iters)
{
    int const nBlks = (int)(totalSz / (size_t)blkSz);
    char** cBlks = (char**)malloc((size_t)nBlks * sizeof(char*));
    int* cSzs = (int*)malloc((size_t)nBlks * sizeof(int));
    int const cCap = LZ4_compressBound(blkSz);
    char* dst = (char*)malloc((size_t)blkSz);
    LZ4_stream_t* st = LZ4_createStream();
    LZ4_streamHC_t* hc = LZ4_createStreamHC();
    int b, it;
    double t0, t1;

    if (!cBlks || !cSzs || !dst || !st || !hc) exit(2);
    for (b = 0; b < nBlks; b++) {
        cBlks[b] = (char*)malloc((size_t)cCap);
        if (!cBlks[b]) exit(2);
        if (level < 3) {
            LZ4_loadDict(st, dict, dictSz);
            cSzs[b] = LZ4_compress_fast_continue(st, src + (size_t)b * (size_t)blkSz, cBlks[b], blkSz, cCap, 1);
        } else {
            LZ4_resetStreamHC_fast(hc, level);
            LZ4_loadDictHC(hc, dict, dictSz);
            cSzs[b] = LZ4_compress_HC_continue(hc, src + (size_t)b * (size_t)blkSz, cBlks[b], blkSz, cCap);
        }
        if (cSzs[b] <= 0) { fprintf(stderr, "COMPRESS FAIL %s\n", name); exit(3); }
    }
    LZ4_freeStream(st);
    LZ4_freeStreamHC(hc);

    t0 = now_s();
    for (it = 0; it < iters; it++) {
        for (b = 0; b < nBlks; b++) {
            int r = LZ4_decompress_safe_usingDict(cBlks[b], dst, cSzs[b], blkSz, dict, dictSz);
            if (r != blkSz) { fprintf(stderr, "DECODE FAIL %s (%d)\n", name, r); exit(4); }
            if (it == 0 && memcmp(dst, src + (size_t)b * (size_t)blkSz, (size_t)blkSz) != 0) {
                fprintf(stderr, "MISMATCH %s\n", name); exit(5);
            }
        }
    }
    t1 = now_s();
    printf("%s %.1f\n", name, ((double)iters * (double)nBlks * (double)blkSz) / (1e6 * (t1 - t0)));

    for (b = 0; b < nBlks; b++) free(cBlks[b]);
    free(cBlks); free(cSzs); free(dst);
}

static void bench_raw(const char* name, const char* src, size_t totalSz, int blkSz, int withPrefix, int iters)
{
    int const nBlks = (int)(totalSz / (size_t)blkSz);
    char** cBlks = (char**)malloc((size_t)nBlks * sizeof(char*));
    int* cSzs = (int*)malloc((size_t)nBlks * sizeof(int));
    int const cCap = LZ4_compressBound(blkSz);
    char* dst = (char*)malloc((size_t)nBlks * (size_t)blkSz);
    LZ4_stream_t* st = LZ4_createStream();
    int b, it;
    double t0, t1;

    if (!cBlks || !cSzs || !dst || !st) exit(2);
    for (b = 0; b < nBlks; b++) {
        cBlks[b] = (char*)malloc((size_t)cCap);
        if (!cBlks[b]) exit(2);
        if (withPrefix && b > 0) {
            cSzs[b] = LZ4_compress_fast_continue(st, src + (size_t)b * (size_t)blkSz, cBlks[b], blkSz, cCap, 1);
        } else {
            LZ4_resetStream_fast(st);
            cSzs[b] = LZ4_compress_fast_continue(st, src + (size_t)b * (size_t)blkSz, cBlks[b], blkSz, cCap, 1);
        }
        if (cSzs[b] <= 0) exit(3);
    }
    LZ4_freeStream(st);

    t0 = now_s();
    for (it = 0; it < iters; it++) {
        for (b = 0; b < nBlks; b++) {
            char* out = dst + (size_t)b * (size_t)blkSz;
            int r = (withPrefix && b > 0)
                ? LZ4_decompress_safe_usingDict(cBlks[b], out, cSzs[b], blkSz, out - 65536, 65536)
                : LZ4_decompress_safe(cBlks[b], out, cSzs[b], blkSz);
            if (r != blkSz) exit(4);
        }
        if (it == 0 && memcmp(dst, src, (size_t)nBlks * (size_t)blkSz) != 0) exit(5);
    }
    t1 = now_s();
    printf("%s %.1f\n", name, ((double)iters * (double)nBlks * (double)blkSz) / (1e6 * (t1 - t0)));

    for (b = 0; b < nBlks; b++) free(cBlks[b]);
    free(cBlks); free(cSzs); free(dst);
}

static void bench_lz4f(const char* name, const char* src, size_t sz,
                       LZ4F_blockSizeID_t bsid, int level, size_t chunkSz, int followHint, int iters)
{
    LZ4F_preferences_t p = LZ4F_INIT_PREFERENCES;
    size_t const cCap = LZ4F_compressFrameBound(sz, NULL) + 65536;
    char* cbuf = (char*)malloc(cCap);
    char* dbuf = (char*)malloc(followHint ? sz : chunkSz);
    size_t cSz;
    LZ4F_dctx* dctx = NULL;
    int it;
    double t0, t1;

    if (!cbuf || !dbuf) exit(2);
    p.compressionLevel = level;
    p.frameInfo.blockSizeID = bsid;
    p.frameInfo.blockMode = LZ4F_blockLinked;
    cSz = LZ4F_compressFrame(cbuf, cCap, src, sz, &p);
    if (LZ4F_isError(cSz)) exit(3);
    if (LZ4F_isError(LZ4F_createDecompressionContext(&dctx, LZ4F_VERSION))) exit(3);

    t0 = now_s();
    for (it = 0; it < iters; it++) {
        size_t sp = 0, outTot = 0;
        if (followHint) {
            size_t inSz = 0;
            for (;;) {
                size_t dOut = sz - outTot;
                size_t hint = LZ4F_decompress(dctx, dbuf + outTot, &dOut, cbuf + sp, &inSz, NULL);
                if (LZ4F_isError(hint)) exit(4);
                sp += inSz; outTot += dOut;
                inSz = hint;
                if (hint == 0) break;
            }
            if (it == 0 && (outTot != sz || memcmp(dbuf, src, sz) != 0)) exit(5);
        } else {
            size_t ret = 1;
            while (ret != 0) {
                size_t sIn = (cSz - sp > chunkSz) ? chunkSz : (cSz - sp);
                size_t dOut = chunkSz;
                ret = LZ4F_decompress(dctx, dbuf, &dOut, cbuf + sp, &sIn, NULL);
                if (LZ4F_isError(ret)) exit(4);
                if (it == 0 && dOut > 0 && memcmp(dbuf, src + outTot, dOut) != 0) exit(5);
                sp += sIn; outTot += dOut;
            }
            if (outTot != sz) exit(5);
        }
    }
    t1 = now_s();
    printf("%s %.1f\n", name, ((double)iters * (double)sz) / (1e6 * (t1 - t0)));
    LZ4F_freeDecompressionContext(dctx);
    free(cbuf); free(dbuf);
}

int main(int argc, char** argv)
{
    char* src = NULL;
    size_t sz, bodySz, cap2M, cap4M;
    const char* dictStart;
    const char* distDict;
    const char* body;
    if (argc < 2) return 1;
    sz = load_prefix(argv[1], &src, 8 * 1024 * 1024);

    /* Take in-domain dictionary sample past file headers/TOC (e.g. tar/Gutenberg header) */
    dictStart = src + 128 * 1024;
    body = src + 256 * 1024;
    bodySz = sz - 256 * 1024;
    distDict = src + 1024; /* header / TOC : low-hit dictionary check */
    cap2M = (bodySz < 2 * 1024 * 1024) ? bodySz : (2 * 1024 * 1024);
    cap4M = (bodySz < 4 * 1024 * 1024) ? bodySz : (4 * 1024 * 1024);

    /* RocksDB-style small dictionaries & blocks */
    bench_dict("d4K:16K:L1",      body, cap4M,  dictStart,  4096,  16384, 1, 15);
    bench_dict("d4K:16K:L9",      body, cap4M,  dictStart,  4096,  16384, 9, 15);
    bench_dict("d4K:16K:low:L1",  body, cap4M,  distDict,   4096,  16384, 1, 15);
    bench_dict("d4K:4K:L1",       body, cap2M,  dictStart,  4096,   4096, 1, 25);
    bench_dict("d4K:4K:L9",       body, cap2M,  dictStart,  4096,   4096, 9, 25);
    bench_dict("d16K:16K:L1",     body, cap4M,  dictStart, 16384,  16384, 1, 15);
    bench_dict("d16K:16K:L9",     body, cap4M,  dictStart, 16384,  16384, 9, 15);
    bench_dict("d32K:4K:L1",      body, cap2M,  dictStart, 32768,   4096, 1, 25);
    bench_dict("d32K:16K:L1",     body, cap4M,  dictStart, 32768,  16384, 1, 15);
    bench_dict("d32K:64K:L1",     body, bodySz, dictStart, 32768,  65536, 1, 10);

    /* 64 KB dictionary (usingExtDict64k) & >64 KB blocks (withPrefix64k handoff) */
    bench_dict("d64K:4K:L1",      body, cap2M,  dictStart, 65536,   4096, 1, 25);
    bench_dict("d64K:16K:L1",     body, cap4M,  dictStart, 65536,  16384, 1, 15);
    bench_dict("d64K:64K:L1",     body, bodySz, dictStart, 65536,  65536, 1, 10);
    bench_dict("d64K:64K:L9",     body, bodySz, dictStart, 65536,  65536, 9, 10);
    bench_dict("d64K:256K:L1",    body, bodySz, dictStart, 65536, 262144, 1, 10);
    bench_dict("d64K:1M:L1",      body, bodySz, dictStart, 65536,1048576, 1, 10);

    /* Streaming LZ4F_decompress linked blocks */
    bench_lz4f("lz4f:B4:L1:64K",      src, sz, LZ4F_max64KB,  1,   65536, 0, 8);
    bench_lz4f("lz4f:B4:L9:64K",      src, sz, LZ4F_max64KB,  9,   65536, 0, 8);
    bench_lz4f("lz4f:B4:L1:follow",   src, sz, LZ4F_max64KB,  1,   65536, 1, 8);
    bench_lz4f("lz4f:B5:L1:256K",     src, sz, LZ4F_max256KB, 1,  262144, 0, 8);
    bench_lz4f("lz4f:B5:L9:256K",     src, sz, LZ4F_max256KB, 9,  262144, 0, 8);
    bench_lz4f("lz4f:B7:L1:4M",       src, sz, LZ4F_max4MB,   1, 4194304, 0, 8);

    /* Non-extDict regression checks */
    bench_raw("raw:noDict:64K",       body, bodySz, 65536, 0, 10);
    bench_raw("raw:prefix64k:64K",    body, bodySz, 65536, 1, 10);

    free(src);
    return 0;
}
EOF

COMPILERS=""
for cc in gcc clang; do
    if command -v "$cc" >/dev/null 2>&1; then
        COMPILERS="$COMPILERS $cc"
    fi
done
if [ -z "$COMPILERS" ]; then
    echo "ERROR: neither gcc nor clang found" >&2
    exit 1
fi

cd "$WORK"
git clone -q "$REPO_DIR" src

for c in dev opt; do
    case "$c" in
        dev) rev="$DEV_COMMIT" ;;
        opt) rev="$OPT_COMMIT" ;;
    esac
    git -C src checkout -q "$rev"
    for cc in $COMPILERS; do
        make -C src/lib -s clean >/dev/null
        make -C src/lib -s -j"$(nproc 2>/dev/null || echo 4)" CC="$cc" liblz4.a >/dev/null
        size src/lib/liblz4.a | awk '/lz4\.o/ {print $1}' > "bin/${cc}_${c}.text"
        "$cc" -O3 -Isrc/lib "$WORK/bench_extdict.c" src/lib/liblz4.a -lpthread -o "bin/bench_${cc}_${c}"
    done
done

cpu_model=$(awk -F: '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null || uname -m)
echo "== cpu : $cpu_model"
echo "== input : $INPUT"
echo "== dev=$DEV_COMMIT | opt=$OPT_COMMIT ($ROUNDS rounds, core $CORE, data integrity verified)"
echo ""

echo "== 1. .text size (lz4.o) =="
for cc in $COMPILERS; do
    t_dev=$(cat "bin/${cc}_dev.text")
    t_opt=$(cat "bin/${cc}_opt.text")
    printf "  %-6s : dev=%s | opt=%s (%+d B)\n" \
        "$cc" "$t_dev" "$t_opt" "$((t_opt - t_dev))"
done
echo ""

echo "== 2. Throughput (MB/s, best of $ROUNDS alternating rounds) =="
for cc in $COMPILERS; do
    : > "res/${cc}_dev.txt"
    : > "res/${cc}_opt.txt"
    r=1
    while [ "$r" -le "$ROUNDS" ]; do
        $PIN "bin/bench_${cc}_dev" "$INPUT" >> "res/${cc}_dev.txt"
        $PIN "bin/bench_${cc}_opt" "$INPUT" >> "res/${cc}_opt.txt"
        r=$((r + 1))
    done

    echo "--- $cc ---"
    awk '
    FNR == 1 { f++ }
    f == 1 {
        if (!seen[$1]++) order[++n] = $1;
        if (!($1 in d) || $2+0 > d[$1]+0) d[$1] = $2+0;
    }
    f == 2 {
        if (!($1 in o) || $2+0 > o[$1]+0) o[$1] = $2+0;
    }
    END {
        printf "  %-20s | %8s | %8s | %7s\n", "case", "dev", "opt", "delta";
        for (i = 1; i <= n; i++) {
            k = order[i];
            printf "  %-20s | %8.1f | %8.1f | %+6.1f%%\n",
                   k, d[k], o[k], (o[k] - d[k]) / d[k] * 100.0;
        }
    }' "res/${cc}_dev.txt" "res/${cc}_opt.txt"
done
