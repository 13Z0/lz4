#!/usr/bin/env bash
# Benchmark targeted ARM64 / Apple Silicon decompression variants on top of dev (PR #2352):
#   0_dev                 : current lib/lz4.c (C90, includes #2352)
#   1_noinline_muo_c90    : 0_dev + LZ4_FORCE_NOINLINE on LZ4_memcpy_using_offset (pure C90)
#   2_neon_muo_only       : 0_dev + ARM64 NEON vqtbl1q_u8 in LZ4_memcpy_using_offset only
#   3_pipe2_tight_c90     : 0_dev + dedicated tight inner 2x-pipelined loop (pure C90, Lean-compatible)
#   4_pipe2_tight_neon_muo: 3_pipe2_tight_c90 + ARM64 NEON vqtbl1q_u8 in LZ4_memcpy_using_offset
#
# Usage:
#   ROUNDS=5 PASSES=5 tests/bench/bench-arm64-dec.sh /path/to/silesia.tar
set -euo pipefail

CORPUS="${1:-${CORPUS:-silesia.tar}}"
ROUNDS="${ROUNDS:-5}"
PASSES="${PASSES:-5}"
CC="${CC:-cc}"
CFLAGS="${CFLAGS:--O3}"
RUN_UNITTEST="${RUN_UNITTEST:-1}"

if [ ! -f "$CORPUS" ]; then
    echo "Usage: [ROUNDS=5] [PASSES=5] [CC=cc] $0 /path/to/silesia.tar" >&2
    exit 1
fi

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMPDIR="$(mktemp -d /tmp/lz4-arm64-bench.XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "Host: $(uname -a)"
echo "Compiler: $($CC --version | head -n 1)"
echo "Corpus: $CORPUS ($(wc -c < "$CORPUS" | tr -d ' ') bytes), ROUNDS=$ROUNDS, PASSES=$PASSES"
echo "Workdir: $TMPDIR"

python3 - "$ROOT/lib/lz4.c" "$TMPDIR" << 'PYEOF'
import pathlib, sys

base = pathlib.Path(sys.argv[1]).read_text()
out  = pathlib.Path(sys.argv[2])

NEON_HEADER = r"""
#if defined(__aarch64__) || defined(_M_ARM64)
#  include <arm_neon.h>
#  define LZ4_HAVE_ARM64_NEON 1
static const unsigned char k_lz4_neon_shuf16[16][16] = {
    {0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15},
    {0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0},
    {0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1},
    {0,1,2,0,1,2,0,1,2,0,1,2,0,1,2,0},
    {0,1,2,3,0,1,2,3,0,1,2,3,0,1,2,3},
    {0,1,2,3,4,0,1,2,3,4,0,1,2,3,4,0},
    {0,1,2,3,4,5,0,1,2,3,4,5,0,1,2,3},
    {0,1,2,3,4,5,6,0,1,2,3,4,5,6,0,1},
    {0,1,2,3,4,5,6,7,0,1,2,3,4,5,6,7},
    {0,1,2,3,4,5,6,7,8,0,1,2,3,4,5,6},
    {0,1,2,3,4,5,6,7,8,9,0,1,2,3,4,5},
    {0,1,2,3,4,5,6,7,8,9,10,0,1,2,3,4},
    {0,1,2,3,4,5,6,7,8,9,10,11,0,1,2,3},
    {0,1,2,3,4,5,6,7,8,9,10,11,12,0,1,2},
    {0,1,2,3,4,5,6,7,8,9,10,11,12,13,0,1},
    {0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,0}
};
static const unsigned char k_lz4_neon_step16[16] = {
    16, 16, 16, 15, 16, 15, 12, 14, 16, 9, 10, 11, 12, 13, 14, 15
};
#else
#  define LZ4_HAVE_ARM64_NEON 0
#endif
"""

i_muo = base.find("LZ4_FORCE_INLINE void\nLZ4_memcpy_using_offset(")
i_muo_end = base.find("\n}", i_muo) + 2
assert i_muo > 0 and i_muo_end > i_muo
orig_muo = base[i_muo:i_muo_end]

noinline_muo = orig_muo.replace("LZ4_FORCE_INLINE void", "LZ4_FORCE_NOINLINE void", 1)

neon_muo = r"""#if LZ4_HAVE_ARM64_NEON
LZ4_FORCE_NOINLINE void
LZ4_memcpy_using_offset(BYTE* dstPtr, const BYTE* srcPtr, BYTE* dstEnd, const size_t offset)
{
    if (unlikely(offset == 0)) {
        uint8x16_t const z = vdupq_n_u8(0);
        BYTE* d = dstPtr;
        while (d < dstEnd) { vst1q_u8(d, z); d += 16; }
    } else if (offset < 16) {
        uint8x16_t const raw = vld1q_u8(srcPtr);
        uint8x16_t const v   = vqtbl1q_u8(raw, vld1q_u8(k_lz4_neon_shuf16[offset]));
        size_t const step    = k_lz4_neon_step16[offset];
        vst1q_u8(dstPtr, v);
        if (step == 16) {
            BYTE* d = dstPtr + 16;
            while (d < dstEnd) { vst1q_u8(d, v); d += 16; }
        } else {
            const BYTE* s = dstPtr;
            BYTE* d = dstPtr + step;
            while (d < dstEnd) { vst1q_u8(d, vld1q_u8(s)); d += step; }
        }
    } else {
        LZ4_wildCopy16(dstPtr, srcPtr, dstEnd);
    }
}
#else
""" + orig_muo + "\n#endif\n"

A_FAST_LOOP = """        DEBUGLOG(6, "using fast decode loop");
        if (likely(ip < fastIend) && likely(op < fastOend)) do {
            unsigned token;
            size_t ll;   /* literal length */
            BYTE* cpy;"""
assert A_FAST_LOOP in base

# Tight, self-contained inner 2x-pipelined loop for short sequences (like exp-dec-pipe1,
# which won +11..14% on Apple M1 Pro): loops strictly on itself with zero cold-code bloat,
# and falls through to the existing #2352 fast loop whenever a long/small-offset sequence occurs.
PIPE2_TIGHT = """        DEBUGLOG(6, "using fast decode loop");
        {   const BYTE* const pipeIend = ((iend - ip) > 48) ? (iend - 48) : ip;
            const BYTE* const pipeOend = ((fastOend - op) > 32) ? (fastOend - 32) : op;
        if (likely(ip < fastIend) && likely(op < fastOend)) do {
            unsigned token;
            size_t ll;   /* literal length */
            BYTE* cpy;
            if ((dict != usingExtDict) && (incompleteInput == complete_input)) {
                while (likely((ip < pipeIend) & (op < pipeOend))) {
                    unsigned const t0 = ip[0];
                    size_t const ll0 = t0 >> ML_BITS;
                    size_t const ml0 = t0 & ML_MASK;
                    if (unlikely((ll0 == RUN_MASK) | (ml0 == ML_MASK))) break;
                    {   size_t const off0 = LZ4_readLE16(ip + 1 + ll0);
                        const BYTE* const ip1 = ip + 3 + ll0;
                        unsigned const t1 = ip1[0];
                        size_t const ll1 = t1 >> ML_BITS;
                        size_t const ml1 = t1 & ML_MASK;
                        BYTE* const op0m = op + ll0;
                        BYTE* const op1  = op0m + ml0 + MINMATCH;
                        if (unlikely(off0 < 8)) break;
                        if ((dict == noDict) && unlikely((size_t)(op0m - lowPrefix) < off0)) break;
                        LZ4_memcpy(op, ip + 1, 16);
                        LZ4_copy18(op0m, op0m - off0);
                        if (unlikely((ll1 == RUN_MASK) | (ml1 == ML_MASK))) {
                            ip = ip1; op = op1; break;
                        }
                        {   size_t const off1 = LZ4_readLE16(ip1 + 1 + ll1);
                            BYTE* const op1m = op1 + ll1;
                            if (unlikely(off1 < 8)
                              || ((dict == noDict) && unlikely((size_t)(op1m - lowPrefix) < off1))) {
                                ip = ip1; op = op1; break;
                            }
                            LZ4_memcpy(op1, ip1 + 1, 16);
                            LZ4_copy18(op1m, op1m - off1);
                            ip = ip1 + 3 + ll1;
                            op = op1m + ml1 + MINMATCH;
                        }
                    }
                }
                if (unlikely((ip >= fastIend) | (op >= fastOend))) break;
            }"""

A_FAST_WHILE = """        } while (likely((ip < fastIend) & (op < fastOend)));   }"""
assert A_FAST_WHILE in base

def wrap_pipe_tight(src):
    s = src.replace(A_FAST_LOOP, PIPE2_TIGHT, 1)
    s = s.replace(A_FAST_WHILE, """        } while (likely((ip < fastIend) & (op < fastOend)));
        }   }""", 1)
    return s

v0 = base
v1 = base.replace(orig_muo, noinline_muo, 1)
v2 = NEON_HEADER + base.replace(orig_muo, neon_muo, 1)
v3 = wrap_pipe_tight(base)
v4 = NEON_HEADER + wrap_pipe_tight(base.replace(orig_muo, neon_muo, 1))

for tag, content in [
    ("0_dev",                  v0),
    ("1_noinline_muo_c90",     v1),
    ("2_neon_muo_only",        v2),
    ("3_pipe2_tight_c90",      v3),
    ("4_pipe2_tight_neon_muo", v4),
]:
    (out / f"lz4_{tag}.c").write_text(content)
print("Generated 5 lz4.c variants OK.")
PYEOF

cat << 'CEOF' > "$TMPDIR/dec_bench.c"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "lz4frame.h"

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

int main(int argc, char** argv) {
    const char* path = argv[1];
    int passes = (argc > 2) ? atoi(argv[2]) : 5;
    int skipCksum = (argc > 3) ? atoi(argv[3]) : 1;
    FILE* f = fopen(path, "rb");
    if (!f) return 1;
    fseek(f, 0, SEEK_END);
    size_t csz = (size_t)ftell(f);
    fseek(f, 0, SEEK_SET);
    char* cbuf = (char*)malloc(csz);
    if (!cbuf || fread(cbuf, 1, csz, f) != csz) return 2;
    fclose(f);

    LZ4F_dctx* dctx = NULL;
    if (LZ4F_isError(LZ4F_createDecompressionContext(&dctx, LZ4F_VERSION))) return 3;
    LZ4F_frameInfo_t fi;
    size_t s = csz;
    if (LZ4F_isError(LZ4F_getFrameInfo(dctx, &fi, cbuf, &s))) return 4;
    LZ4F_resetDecompressionContext(dctx);
    size_t dcap = (fi.contentSize > 0) ? (size_t)fi.contentSize : (csz * 6 + (1u << 20));
    char* dbuf = (char*)malloc(dcap);
    if (!dbuf) return 5;

    LZ4F_decompressOptions_t opts;
    memset(&opts, 0, sizeof(opts));
    opts.stableDst = 1;
    opts.skipChecksums = (unsigned)skipCksum;

    {   size_t sl = csz, dl = dcap;
        size_t r = LZ4F_decompress(dctx, dbuf, &dl, cbuf, &sl, &opts);
        if (r != 0) { fprintf(stderr, "dec err: %s\n", LZ4F_getErrorName(r)); return 6; }
        dcap = dl;
    }

    double t0 = now_sec();
    for (int p = 0; p < passes; p++) {
        size_t sl = csz, dl = dcap;
        LZ4F_resetDecompressionContext(dctx);
        size_t r = LZ4F_decompress(dctx, dbuf, &dl, cbuf, &sl, &opts);
        if (r != 0 || dl != dcap) return 7;
    }
    double dt = now_sec() - t0;

    unsigned h = 0;
    for (size_t i = 0; i < dcap; i += 4093) h = h * 31u + (unsigned char)dbuf[i];
    printf("%.1f MB/s (h=%08x)\n", (double)dcap * (double)passes / (dt * 1e6), h);

    LZ4F_freeDecompressionContext(dctx);
    free(cbuf); free(dbuf);
    return 0;
}
CEOF

VARIANTS="0_dev 1_noinline_muo_c90 2_neon_muo_only 3_pipe2_tight_c90 4_pipe2_tight_neon_muo"
PROG_SRCS=$(ls "$ROOT"/programs/*.c | grep -v fuzz)

echo "Building reference lz4 CLI (for 1-shot compression) + 5 dec_bench binaries..."
$CC $CFLAGS -I"$ROOT/lib" -I"$ROOT/programs" -DLZ4_DISABLE_DEPRECATE_WARNINGS \
    $PROG_SRCS "$TMPDIR/lz4_0_dev.c" "$ROOT/lib/lz4hc.c" "$ROOT/lib/lz4frame.c" \
    "$ROOT/lib/xxhash.c" "$ROOT/lib/lz4file.c" -lpthread \
    -o "$TMPDIR/lz4_ref"

for v in $VARIANTS; do
    $CC $CFLAGS -I"$ROOT/lib" -DLZ4_DISABLE_DEPRECATE_WARNINGS \
        "$TMPDIR/dec_bench.c" "$TMPDIR/lz4_${v}.c" "$ROOT/lib/lz4hc.c" \
        "$ROOT/lib/lz4frame.c" "$ROOT/lib/xxhash.c" \
        -o "$TMPDIR/dec_${v}"
done
echo "All binaries built cleanly!"

if [ "$RUN_UNITTEST" = "1" ]; then
    echo "Running unittest_lz4 on each variant (safety & differential oracle)..."
    for v in 1_noinline_muo_c90 2_neon_muo_only 3_pipe2_tight_c90 4_pipe2_tight_neon_muo; do
        $CC -O2 -I"$ROOT/lib" -I"$ROOT/programs" -I"$ROOT/tests/unit" -I"$ROOT/tests/tools" -DLZ4_DISABLE_DEPRECATE_WARNINGS \
            "$ROOT/tests/unit/unittest.c" "$ROOT/tests/unit/unittest_lz4.c" \
            "$ROOT/tests/tools/datagen.c" "$TMPDIR/lz4_${v}.c" \
            "$ROOT/lib/lz4hc.c" "$ROOT/lib/xxhash.c" \
            -o "$TMPDIR/ut_${v}"
        "$TMPDIR/ut_${v}" >/dev/null
        echo "  [OK] unittest_lz4 passed for $v"
    done
fi

echo "Pre-compressing corpus once for each mode..."
"$TMPDIR/lz4_ref" -1  --content-size -f "$CORPUS" "$TMPDIR/m_1.lz4"   2>/dev/null
"$TMPDIR/lz4_ref" -4  --content-size -f "$CORPUS" "$TMPDIR/m_4.lz4"   2>/dev/null
"$TMPDIR/lz4_ref" -5  --content-size -f "$CORPUS" "$TMPDIR/m_5.lz4"   2>/dev/null
"$TMPDIR/lz4_ref" -9  --content-size -f "$CORPUS" "$TMPDIR/m_9.lz4"   2>/dev/null
"$TMPDIR/lz4_ref" -9 -B4 --content-size -f "$CORPUS" "$TMPDIR/m_9b4.lz4" 2>/dev/null
"$TMPDIR/lz4_ref" -12 --favor-decSpeed --content-size -f "$CORPUS" "$TMPDIR/m_12fds.lz4" 2>/dev/null

python3 - "$TMPDIR" "$ROUNDS" "$PASSES" << 'PYEOF'
import subprocess, sys, re, statistics

tmpdir = sys.argv[1]
rounds = int(sys.argv[2])
passes = sys.argv[3]

variants = ["0_dev", "1_noinline_muo_c90", "2_neon_muo_only", "3_pipe2_tight_c90", "4_pipe2_tight_neon_muo"]
modes = [
    ("-1  (fast, BD5)",       f"{tmpdir}/m_1.lz4"),
    ("-4  (HC-4, BD5)",       f"{tmpdir}/m_4.lz4"),
    ("-5  (HC-5, BD5)",       f"{tmpdir}/m_5.lz4"),
    ("-9  (HC-9, BD5)",       f"{tmpdir}/m_9.lz4"),
    ("-9 -B4 (HC-9, 64KB)",   f"{tmpdir}/m_9b4.lz4"),
    ("-12 --favor-decSpeed",  f"{tmpdir}/m_12fds.lz4"),
]

for skip_ck, desc in [(1, "pure decode (skipChecksums=1)"), (0, "full frame w/ XXH32 checksum (skipChecksums=0)")]:
    print(f"\n=== Decompression Benchmark: {desc} — ABBA {rounds} rounds x {passes} passes ===", flush=True)
    hdr = f"{'Mode':<22s} | {'0_dev':>9s} | " + " | ".join(f"{v:>22s}" for v in variants[1:])
    print(hdr)
    print("-" * len(hdr))
    for label, fpath in modes:
        samples = {v: [] for v in variants}
        ref_h = None
        for r in range(rounds):
            order = variants if (r % 2 == 0) else list(reversed(variants))
            for v in order:
                out = subprocess.check_output([f"{tmpdir}/dec_{v}", fpath, passes, str(skip_ck)], text=True)
                m = re.search(r"([0-9.]+)\s*MB/s\s*\(h=([0-9a-f]+)\)", out)
                mbs, h = float(m.group(1)), m.group(2)
                if ref_h is None: ref_h = h
                assert h == ref_h, f"HASH MISMATCH on {label} / {v}: {h} != {ref_h}"
                samples[v].append(mbs)
        med = {v: statistics.median(samples[v]) for v in variants}
        base = med["0_dev"]
        cols = [f"{med[v]:12.1f} ({(med[v]/base-1)*100:+6.2f}%)" for v in variants[1:]]
        print(f"{label:<22s} | {base:9.1f} | " + " | ".join(cols), flush=True)
PYEOF
