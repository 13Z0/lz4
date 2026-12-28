#!/usr/bin/env bash
# Benchmark ARM64 / Apple Silicon decompression variants on top of dev (PR #2352):
#   0_dev            : current lib/lz4.c (C90, includes #2352)
#   1_pipe2_c90      : pure C90 2x speculative pipelined fast-loop (Lean-compatible)
#   2_neon_bl16_1x   : #2352 (1x) + ARM64 NEON vqtbl1q_u8 branchless (<16)
#   3_pipe2_neon_muo : 1_pipe2_c90 + ARM64 NEON vqtbl1q_u8 on offset < 8
#   4_pipe2_neon_bl16: 1_pipe2_c90 + ARM64 NEON vqtbl1q_u8 branchless (<16)
#
# Usage:
#   ROUNDS=5 tests/bench/bench-arm64-dec.sh /path/to/silesia.tar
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

NEON_HELPERS = r"""
#if LZ4_HAVE_ARM64_NEON
LZ4_FORCE_INLINE void LZ4_neon_copy18_bl16(BYTE* op, const BYTE* match, size_t offset)
{
    size_t const idx = (offset < 16) ? offset : 0;
    uint8x16_t const raw = vld1q_u8(match);
    uint8x16_t const sh  = vld1q_u8(k_lz4_neon_shuf16[idx]);
    uint8x16_t const v0  = vqtbl1q_u8(raw, sh);
    const BYTE* const tail = (offset < 16) ? (op + 16 - k_lz4_neon_step16[offset]) : (match + 16);
    vst1q_u8(op, v0);
    LZ4_memcpy(op + 16, tail, 2);
}
#endif
"""

i_muo = base.find("LZ4_FORCE_INLINE void\nLZ4_memcpy_using_offset(")
i_muo_end = base.find("\n}", i_muo) + 2
assert i_muo > 0 and i_muo_end > i_muo
orig_muo = base[i_muo:i_muo_end]

neon_muo = r"""#if LZ4_HAVE_ARM64_NEON
LZ4_FORCE_INLINE void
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
""" + orig_muo + "\n#endif\n" + NEON_HELPERS

A_FAST_LOOP = """        DEBUGLOG(6, "using fast decode loop");
        if (likely(ip < fastIend) && likely(op < fastOend)) do {
            unsigned token;
            size_t ll;   /* literal length */
            BYTE* cpy;"""
assert A_FAST_LOOP in base

A_SHORT_MATCH = """                if (likely(offset >= 8)) {
                    if ((dict == withPrefix64k) || ((dict == noDict) && likely(match >= lowPrefix))) {
                        assert(match >= lowPrefix);
                        assert(match <= op);
                        assert(op + 18 <= oend);
                        LZ4_copy18(op, match);
                        op += ml;
                        continue;
                    }"""
A_SHORT_FULL_END = """                if (unlikely(op + ml >= fastOend)) {"""
i_sf0 = base.find(A_SHORT_MATCH)
i_sf1 = base.find(A_SHORT_FULL_END, i_sf0)
assert i_sf0 > 0 and i_sf1 > i_sf0
orig_short_full = base[i_sf0:i_sf1]

NEON_SHORT_1X = r"""#if LZ4_HAVE_ARM64_NEON
                if (likely(offset != 0)) {
                    if ((dict == withPrefix64k) || ((dict == noDict) && likely((size_t)(op - lowPrefix) >= offset))) {
                        LZ4_neon_copy18_bl16(op, match, offset);
                        op += ml;
                        continue;
                    }
                    if ((dict == usingExtDict) && likely(offset >= 8)) {
                        if (unlikely((uptrval)match < dictFloor)) goto _offset_error;
                        {   uptrval const inDict = (uptrval)lowPrefix - (uptrval)match;
                            if (likely((uptrval)(inDict - 1) >= 17)) {
                                const BYTE* const m = (match < lowPrefix) ? (dictEnd - inDict) : match;
                                LZ4_copy18(op, m);
                                op += ml;
                                continue;
                            }
                        }
                    }
                }
#else
""" + orig_short_full + "#endif\n"

def make_pipe2_block(use_neon_bl16):
    if use_neon_bl16:
        cond_off0  = "(off0 != 0)"
        cond_off1  = "(off1 != 0)"
        copy_m0    = "#if LZ4_HAVE_ARM64_NEON\n                        LZ4_neon_copy18_bl16(op0m, op0m - off0, off0);\n#else\n                        LZ4_copy18(op0m, op0m - off0);\n#endif"
        copy_m1    = "#if LZ4_HAVE_ARM64_NEON\n                            LZ4_neon_copy18_bl16(op1m, op1m - off1, off1);\n#else\n                            LZ4_copy18(op1m, op1m - off1);\n#endif"
        off_guard  = "#if !LZ4_HAVE_ARM64_NEON\n                    if (unlikely(off0 < 8)) goto pipe_single;\n#endif"
        off1_guard = "#if !LZ4_HAVE_ARM64_NEON\n                            if (unlikely(off1 < 8)) { ip = ip1; op = op1; continue; }\n#endif"
    else:
        cond_off0  = "(off0 >= 8)"
        cond_off1  = "(off1 >= 8)"
        copy_m0    = "                        LZ4_copy18(op0m, op0m - off0);"
        copy_m1    = "                            LZ4_copy18(op1m, op1m - off1);"
        off_guard  = ""
        off1_guard = ""

    return f"""        DEBUGLOG(6, "using fast decode loop");
        {{   const BYTE* const pipeIend = ((iend - ip) > 48) ? (iend - 48) : ip;
            const BYTE* const pipeOend = ((fastOend - op) > 32) ? (fastOend - 32) : op;
        if (likely(ip < pipeIend) && likely(op < pipeOend)) do {{
            unsigned token;
            size_t ll;   /* literal length */
            BYTE* cpy;
            if ((dict != usingExtDict) && (incompleteInput == complete_input)) {{
                unsigned const t0 = ip[0];
                size_t const ll0 = t0 >> ML_BITS;
                size_t const ml0 = t0 & ML_MASK;
                if (likely((ll0 != RUN_MASK) & (ml0 != ML_MASK))) {{
                    size_t const off0 = LZ4_readLE16(ip + 1 + ll0);
                    const BYTE* const ip1 = ip + 3 + ll0;
                    unsigned const t1 = ip1[0];
                    size_t const ll1 = t1 >> ML_BITS;
                    size_t const ml1 = t1 & ML_MASK;
                    BYTE* const op0m = op + ll0;
                    BYTE* const op1  = op0m + ml0 + MINMATCH;
                    {off_guard}
                    if (likely({cond_off0}) && ((dict == withPrefix64k) || likely((size_t)(op0m - lowPrefix) >= off0))) {{
                        LZ4_memcpy(op, ip + 1, 16);
{copy_m0}
                        if (likely((ll1 != RUN_MASK) & (ml1 != ML_MASK))) {{
                            size_t const off1 = LZ4_readLE16(ip1 + 1 + ll1);
                            BYTE* const op1m = op1 + ll1;
                            {off1_guard}
                            if (likely({cond_off1}) && ((dict == withPrefix64k) || likely((size_t)(op1m - lowPrefix) >= off1))) {{
                                LZ4_memcpy(op1, ip1 + 1, 16);
{copy_m1}
                                ip = ip1 + 3 + ll1;
                                op = op1m + ml1 + MINMATCH;
                                continue;
                            }}
                        }}
                        ip = ip1;
                        op = op1;
                        continue;
                    }}
                }}
            }}
        pipe_single: (void)0;"""

A_FAST_WHILE = """        } while (likely((ip < fastIend) & (op < fastOend)));   }"""
assert A_FAST_WHILE in base

def wrap_pipe(src, use_neon_bl16):
    s = src.replace(A_FAST_LOOP, make_pipe2_block(use_neon_bl16), 1)
    s = s.replace(A_FAST_WHILE, """        } while (likely((ip < pipeIend) & (op < pipeOend)));
        }   }""", 1)
    return s

v0 = base
v1 = wrap_pipe(base, use_neon_bl16=False)
v2 = NEON_HEADER + base.replace(orig_muo, neon_muo, 1).replace(orig_short_full, NEON_SHORT_1X, 1)
v3 = NEON_HEADER + wrap_pipe(base.replace(orig_muo, neon_muo, 1), use_neon_bl16=False)
v4 = NEON_HEADER + wrap_pipe(base.replace(orig_muo, neon_muo, 1).replace(orig_short_full, NEON_SHORT_1X, 1), use_neon_bl16=True)

for tag, content in [
    ("0_dev",             v0),
    ("1_pipe2_c90",       v1),
    ("2_neon_bl16_1x",    v2),
    ("3_pipe2_neon_muo",  v3),
    ("4_pipe2_neon_bl16", v4),
]:
    (out / f"lz4_{tag}.c").write_text(content)
print("Generated 5 lz4.c variants OK.")
PYEOF

# Build lightweight in-memory frame decompression driver (eliminates repeated compression time!)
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

    /* 1 warmup pass */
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

VARIANTS="0_dev 1_pipe2_c90 2_neon_bl16_1x 3_pipe2_neon_muo 4_pipe2_neon_bl16"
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
    for v in 1_pipe2_c90 2_neon_bl16_1x 3_pipe2_neon_muo 4_pipe2_neon_bl16; do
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

variants = ["0_dev", "1_pipe2_c90", "2_neon_bl16_1x", "3_pipe2_neon_muo", "4_pipe2_neon_bl16"]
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
    hdr = f"{'Mode':<22s} | {'0_dev':>9s} | " + " | ".join(f"{v:>17s}" for v in variants[1:])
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
        cols = [f"{med[v]:7.1f} ({(med[v]/base-1)*100:+6.2f}%)" for v in variants[1:]]
        print(f"{label:<22s} | {base:9.1f} | " + " | ".join(cols), flush=True)
PYEOF
