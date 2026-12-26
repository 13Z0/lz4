#!/bin/bash
# bench-dec-pipe.sh : portable cross-platform benchmark (Linux x86-64/ARM64 & macOS Apple Silicon)
# Compares LZ4_DEC_PIPE_LOOP=0 (baseline) vs LZ4_DEC_PIPE_LOOP=1 (software-pipelined decoder)
# using alternated ABBA rounds (reporting median and max, resilient to noisy laptops).
#
# Usage:
#   ./tests/bench/bench-dec-pipe.sh [FILE]
#     If FILE is omitted, generates a deterministic 16 MiB test file via datagen.
#
# Optional env vars:
#   CC       : compiler (default: cc)
#   ROUNDS   : number of ABBA pairs per test (default: 3; try 5 or 7 on noisy machines)
#   CORE     : CPU core to pin on Linux via taskset (default: 2)
#   ITERS    : seconds per lz4 -b measurement (default: 2)
#   PASSES   : fullbench -n# passes (default: 5)
#   SKIP_UT  : set to 1 to skip unittest verification
#   V3_ONLY  : set to 1 to only run -march=x86-64-v3 on x86-64
#   DEF_ONLY : set to 1 to only run default -O3 on x86-64

set -e

TOP=$(cd "$(dirname "$0")/../.." && pwd)
CC=${CC:-cc}
ROUNDS=${ROUNDS:-3}
CORE=${CORE:-2}
ITERS=${ITERS:-2}
PASSES=${PASSES:-5}
SKIP_UT=${SKIP_UT:-0}
FILE=$1

OS=$(uname -s)
ARCH=$(uname -m)

# Detect CPU model & core count portably (Linux + macOS)
if [ "$OS" = "Darwin" ]; then
    CPU_MODEL=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "Apple Silicon")
    NPROC=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
else
    CPU_MODEL=$(awk -F: '/model name/{gsub(/^ +/,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo "$ARCH")
    NPROC=$(nproc 2>/dev/null || echo 4)
fi
CC_VER=$("$CC" --version 2>&1 | head -n 1)

PIN=""
if command -v taskset >/dev/null 2>&1; then
    PIN="taskset -c $CORE"
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/lz4-pipe-bench.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

echo "================================================================================"
echo "LZ4_DEC_PIPE_LOOP benchmark"
echo "  OS / Arch : $OS / $ARCH"
echo "  CPU       : $CPU_MODEL"
echo "  Compiler  : $CC ($CC_VER)"
echo "  Settings  : ROUNDS=$ROUNDS (ABBA), ITERS=${ITERS}s, PASSES=$PASSES${PIN:+, $PIN}"
echo "================================================================================"

# Prepare input file
if [ -n "$FILE" ]; then
    [ -f "$FILE" ] || { echo "Error: file not found: $FILE" >&2; exit 1; }
    INPUT_FILE=$(cd "$(dirname "$FILE")" && pwd)/$(basename "$FILE")
    echo "  Input     : $INPUT_FILE ($(wc -c < "$INPUT_FILE" | tr -d ' ') bytes)"
else
    echo "  Input     : generating 16 MiB Lorem Ipsum corpus (datagen -g16M)..."
    "$CC" -O2 -I"$TOP/lib" -I"$TOP/programs" -I"$TOP/tests/tools" \
        "$TOP/programs/lorem.c" "$TOP/tests/tools/loremOut.c" \
        "$TOP/tests/tools/datagen.c" "$TOP/tests/tools/datagencli.c" -o "$TMP/datagen"
    "$TMP/datagen" -g16M > "$TMP/sample.bin" 2>/dev/null
    INPUT_FILE="$TMP/sample.bin"
fi

# Helper: build a single configuration (old=PIPE=0, new=PIPE=1) in $TMP/$cfg/{old,new}
build_pair() {
    cfg_name=$1
    extra_flags=$2
    echo ""
    echo ">>> Building [$cfg_name] (CFLAGS=\"-O3 $extra_flags\") ..."
    for side in old new; do
        pipe_val=0
        [ "$side" = "new" ] && pipe_val=1
        dir="$TMP/$cfg_name/$side"
        mkdir -p "$dir"
        # Build lz4 CLI directly (fast, zero multiconf overhead, works on BSD & GNU make)
        "$CC" -O3 $extra_flags -DLZ4_DEC_PIPE_LOOP=$pipe_val -I"$TOP/lib" -I"$TOP/programs" \
            "$TOP/lib/lz4.c" "$TOP/lib/lz4hc.c" "$TOP/lib/lz4frame.c" "$TOP/lib/xxhash.c" \
            "$TOP/programs/bench.c" "$TOP/programs/lorem.c" "$TOP/programs/lz4io.c" "$TOP/programs/lz4cli.c" \
            "$TOP/programs/timefn.c" "$TOP/programs/util.c" "$TOP/programs/threadpool.c" \
            -o "$dir/lz4" -lpthread
        # Build fullbench
        "$CC" -O3 $extra_flags -DLZ4_DEC_PIPE_LOOP=$pipe_val -I"$TOP/lib" -I"$TOP/programs" -I"$TOP/tests/tools" \
            "$TOP/lib/lz4.c" "$TOP/lib/lz4hc.c" "$TOP/lib/lz4frame.c" "$TOP/lib/xxhash.c" \
            "$TOP/programs/timefn.c" "$TOP/tests/tools/datagen.c" "$TOP/tests/bench/fullbench.c" \
            -o "$dir/fullbench"
    done

    # Run unittest on new build to verify correctness on this platform
    if [ "$SKIP_UT" != "1" ]; then
        echo ">>> Running unittest on [$cfg_name] (LZ4_DEC_PIPE_LOOP=1)..."
        "$CC" -O3 $extra_flags -DLZ4_DEC_PIPE_LOOP=1 -I"$TOP/lib" -I"$TOP/programs" -I"$TOP/tests/tools" -I"$TOP/tests/unit" \
            "$TOP/lib/lz4.c" "$TOP/lib/lz4hc.c" "$TOP/lib/lz4frame.c" "$TOP/lib/lz4file.c" "$TOP/lib/xxhash.c" \
            "$TOP/programs/timefn.c" "$TOP/tests/tools/datagen.c" \
            "$TOP/tests/unit/unittest.c" "$TOP/tests/unit/lz4frame_helpers.c" \
            "$TOP/tests/unit/unittest_lz4.c" "$TOP/tests/unit/unittest_lz4hc.c" \
            "$TOP/tests/unit/unittest_lz4frame.c" "$TOP/tests/unit/unittest_lz4frameMT.c" \
            -o "$TMP/$cfg_name/unittest" -lpthread
        if "$TMP/$cfg_name/unittest" > "$TMP/$cfg_name/ut.log" 2>&1; then
            tail -n 1 "$TMP/$cfg_name/ut.log"
        else
            tail -n 20 "$TMP/$cfg_name/ut.log"
            echo "ERROR: unittest failed on [$cfg_name]" >&2
            exit 1
        fi
    fi
}

# Helper: extract median and max from whitespace-separated numbers, print formatted summary
summarize_ab() {
    label=$1
    a_vals=$2
    b_vals=$3
    awk -v lbl="$label" -v sa="$a_vals" -v sb="$b_vals" '
    function sort(arr, n,   i, j, t) {
        for (i = 2; i <= n; i++) {
            t = arr[i]; j = i - 1
            while (j >= 1 && arr[j] > t) { arr[j+1] = arr[j]; j-- }
            arr[j+1] = t
        }
    }
    BEGIN {
        na = split(sa, a, " ")
        nb = split(sb, b, " ")
        sort(a, na); sort(b, nb)
        medA = (na % 2) ? a[(na+1)/2] : (a[na/2] + a[na/2+1]) / 2.0
        medB = (nb % 2) ? b[(nb+1)/2] : (b[nb/2] + b[nb/2+1]) / 2.0
        maxA = a[na]; maxB = b[nb]
        dMed = (medB - medA) / medA * 100.0
        dMax = (maxB - maxA) / maxA * 100.0
        printf "  %-24s  %8.1f -> %8.1f MB/s (%+6.2f%%)   [max: %7.1f -> %7.1f (%+6.2f%%)]\n",
               lbl, medA, medB, dMed, maxA, maxB, dMax
    }'
}

run_fullbench_one() {
    bin=$1
    func=$2
    # Extract MB/s number from fullbench output
    $PIN "$bin" --no-prompt -i1 -n"$PASSES" -"$func" "$INPUT_FILE" 2>&1 | tr '\r' '\n' | \
        awk '/MB\/s/ { for (i=1; i<=NF; i++) if ($i == "MB/s") v = $(i-1) } END { print v }'
}

run_lz4b_one() {
    bin=$1
    flags=$2
    # lz4 -b prints: ... , <comp> MB/s, <decomp> MB/s  -> last number before final MB/s
    $PIN "$bin" $flags -i"$ITERS" "$INPUT_FILE" 2>&1 | tr '\r' '\n' | \
        awk '/MB\/s/ {
            n = split($0, f, ",")
            if (n >= 3) {
                gsub(/[^0-9.]/, "", f[n])
                if (f[n] != "") v = f[n]
            }
        } END { print v }'
}

bench_pair() {
    cfg_name=$1
    old_fb="$TMP/$cfg_name/old/fullbench"
    new_fb="$TMP/$cfg_name/new/fullbench"
    old_lz4="$TMP/$cfg_name/old/lz4"
    new_lz4="$TMP/$cfg_name/new/lz4"

    echo ""
    echo "================ Results: [$cfg_name] (PIPE=0 -> PIPE=1, $ROUNDS ABBA rounds) ================"
    printf "  %-24s  %8s    %8s           %-8s  %s\n" "Benchmark" "OLD med" "NEW med" "Delta" "Best (noisy-ref)"
    echo "  ----------------------------------------------------------------------------------------------"

    # 1) fullbench decompression functions
    for spec in "d4:fullbench d4 (safe)" "d5:fullbench d5 (pfx64k)" "d7:fullbench d7 (partial)" "d12:fullbench d12 (LZ4F)"; do
        func="${spec%%:*}"
        label="${spec#*:}"
        a_list=""
        b_list=""
        r=1
        while [ "$r" -le "$ROUNDS" ]; do
            if [ $((r % 2)) -eq 1 ]; then
                va=$(run_fullbench_one "$old_fb" "$func")
                vb=$(run_fullbench_one "$new_fb" "$func")
            else
                vb=$(run_fullbench_one "$new_fb" "$func")
                va=$(run_fullbench_one "$old_fb" "$func")
            fi
            a_list="$a_list $va"
            b_list="$b_list $vb"
            r=$((r + 1))
        done
        summarize_ab "$label" "$a_list" "$b_list"
    done

    # 2) lz4 -b real CLI decompression (-BD5 = CLI default 256K linked, -B4 = 64K)
    for spec in "-b1 -BD5:lz4 -b1 -BD5 (256K lnk)" "-b9 -BD5:lz4 -b9 -BD5 (HC 256K)" "-b1 -B4:lz4 -b1 -B4  (64K)" "-b9 -B4:lz4 -b9 -B4  (HC 64K)"; do
        flags="${spec%%:*}"
        label="${spec#*:}"
        a_list=""
        b_list=""
        r=1
        while [ "$r" -le "$ROUNDS" ]; do
            if [ $((r % 2)) -eq 1 ]; then
                va=$(run_lz4b_one "$old_lz4" "$flags")
                vb=$(run_lz4b_one "$new_lz4" "$flags")
            else
                vb=$(run_lz4b_one "$new_lz4" "$flags")
                va=$(run_lz4b_one "$old_lz4" "$flags")
            fi
            a_list="$a_list $va"
            b_list="$b_list $vb"
            r=$((r + 1))
        done
        summarize_ab "$label" "$a_list" "$b_list"
    done
}

if [ "$ARCH" = "x86_64" ] || [ "$ARCH" = "amd64" ]; then
    if [ "${V3_ONLY:-0}" != "1" ]; then
        build_pair "default_-O3" ""
        bench_pair "default_-O3"
    fi
    if [ "${DEF_ONLY:-0}" != "1" ]; then
        # Check if compiler supports -march=x86-64-v3 (older GCC < 11 uses -mavx2 -mbmi -mbmi2)
        if "$CC" -O3 -march=x86-64-v3 -x c -c /dev/null -o "$TMP/probe.o" 2>/dev/null; then
            build_pair "x86-64-v3" "-march=x86-64-v3"
            bench_pair "x86-64-v3"
        elif "$CC" -O3 -mavx2 -mbmi -mbmi2 -x c -c /dev/null -o "$TMP/probe.o" 2>/dev/null; then
            build_pair "avx2_bmi2" "-mavx2 -mbmi -mbmi2"
            bench_pair "avx2_bmi2"
        fi
    fi
else
    # ARM64 (Apple Silicon M1/M2/M3/M4, Linux AArch64, etc.)
    build_pair "default_-O3" ""
    bench_pair "default_-O3"
fi

echo ""
echo "Done."
