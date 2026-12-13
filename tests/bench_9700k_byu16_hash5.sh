#!/bin/sh
# bench_9700k_byu16_hash5.sh : validate Option B (byU16 hash5 for srcSize >= 16 KB)
#   on another CPU (ex : Intel Core i7-9700K), dev vs byU16-hash5.
#
# usage : sh bench_9700k_byu16_hash5.sh /path/to/silesia.tar [workdir]
#   CCS="gcc clang" sh ...   (compilers, default : gcc clang)
#   CORE=2 sh ...            (cpu to pin, default 2 ; needs taskset)
#   ROUNDS=2 sh ...          (rounds, alternating builds, default 2)
#
# Builds both commits with default Makefile flags (JCC erratum mitigation included)
# and measures:
#   1. .text size of lz4.o inside liblz4.a
#   2. Direct block API (LZ4_compress_fast_extState_fastReset + LZ4_decompress_safe)
#      for block sizes 1 KB .. 128 KB (comp MB/s, ratio, dec MB/s) on up to 64 MB
#   3. lz4 -b1 CLI benchmarks (-B4 -BI, -B4 -BI --fast=4, -B5 -BD, -B5 -BD --fast=4)
set -e
SILESIA=${1:?usage : $0 /path/to/silesia.tar [workdir]}
case "$SILESIA" in /*) ;; *) SILESIA=$PWD/$SILESIA ;; esac
WORK=${2:-$PWD/bench_byu16_hash5}
case "$WORK" in /*) ;; *) WORK=$PWD/$WORK ;; esac
CCS=${CCS:-"gcc clang"}
CORE=${CORE:-2}
ROUNDS=${ROUNDS:-2}
REPO=${REPO:-https://github.com/lz4/lz4.git}
BRANCH=bench-byu16-hash5

mkdir -p "$WORK/bin"
cd "$WORK"
[ -d src ] || git clone -q -b "$BRANCH" "$REPO" src
git -C src fetch -q origin
NEW=$(git -C src rev-parse --short "origin/$BRANCH~1")   # branch without this script
OLD=$(git -C src rev-parse --short "origin/$BRANCH~2")   # dev base

# data : 32 MB from silesia.tar for lz4 -b
[ -f sil32m ] || head -c 33554432 "$SILESIA" > sil32m

# C block-API microbenchmark harness (links against Makefile-built liblz4.a)
cat > blockbench.c <<'EOF'
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define LZ4_STATIC_LINKING_ONLY
#include "lz4.h"

static double now_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

int main(int argc, char** argv) {
    const char* path = argv[1];
    int bs = atoi(argv[2]);
    FILE* f = fopen(path, "rb");
    size_t maxCap = 64UL * 1024 * 1024;
    size_t cap, got, nblk, b, totC;
    char* src;
    char* pool;
    char* dec;
    int* cs;
    int maxC;
    LZ4_stream_t* st;
    double t0, cM, dM;
    int dit;

    if (!f) { perror("fopen"); return 1; }
    fseek(f, 0, SEEK_END);
    cap = (size_t)ftell(f);
    if (cap > maxCap) cap = maxCap;
    fseek(f, 0, SEEK_SET);
    src = (char*)malloc(cap);
    got = fread(src, 1, cap, f);
    fclose(f);

    nblk = got / (size_t)bs;
    maxC = LZ4_compressBound(bs);
    pool = (char*)malloc(nblk * (size_t)maxC);
    cs = (int*)malloc(nblk * sizeof(int));
    dec = (char*)malloc((size_t)bs);
    st = LZ4_createStream();

    /* warmup */
    LZ4_initStream(st, sizeof(*st));
    for (b = 0; b < nblk; b++) {
        (void)LZ4_compress_fast_extState_fastReset(st, src + b * (size_t)bs,
                pool + b * (size_t)maxC, bs, bs - 1, 1);
    }

    /* timed compression */
    LZ4_initStream(st, sizeof(*st));
    totC = 0;
    t0 = now_s();
    for (b = 0; b < nblk; b++) {
        int c = LZ4_compress_fast_extState_fastReset(st, src + b * (size_t)bs,
                pool + b * (size_t)maxC, bs, bs - 1, 1);
        cs[b] = c;
        totC += (c > 0) ? (size_t)c : (size_t)bs;
    }
    cM = (double)(nblk * (size_t)bs) / (now_s() - t0) / 1e6;

    /* timed decompression (3 passes for stable timing) */
    t0 = now_s();
    for (dit = 0; dit < 3; dit++) {
        for (b = 0; b < nblk; b++) {
            if (cs[b] > 0)
                (void)LZ4_decompress_safe(pool + b * (size_t)maxC, dec, cs[b], bs);
            else
                memcpy(dec, src + b * (size_t)bs, (size_t)bs);
        }
    }
    dM = (double)(nblk * (size_t)bs * 3) / (now_s() - t0) / 1e6;

    printf("%.2f %.4f %.1f\n", cM, (double)(nblk * (size_t)bs) / (double)totC, dM);

    LZ4_freeStream(st);
    free(dec);
    free(cs);
    free(pool);
    free(src);
    return 0;
}
EOF

for cc in $CCS; do
    command -v "$cc" >/dev/null || { echo "skip missing compiler: $cc"; continue; }
    for c in $OLD $NEW; do
        b=bin/${cc}_$c
        [ -x "$b.lz4" ] && [ -x "$b.blk" ] && continue
        git -C src checkout -q -f "$c"
        make -s -C src clean >/dev/null
        make -s -C src -j"$(nproc)" liblz4.a lz4 CC="$cc" >/dev/null
        cp -L src/lz4 "$b.lz4"
        cp src/lib/liblz4.a "$b.liblz4.a"
        "$cc" -O2 -Isrc/lib blockbench.c "$b.liblz4.a" -o "$b.blk"
    done
done

PIN=""
command -v taskset >/dev/null && PIN="taskset -c $CORE"

echo "== cpu : $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2)"
echo "== dev=$OLD -> byu16-hash5=$NEW ($ROUNDS rounds)"

echo ""
echo "== 1. lz4.o .text size (from liblz4.a) =="
for cc in $CCS; do
    [ -f "bin/${cc}_$OLD.liblz4.a" ] || continue
    to=$(size "bin/${cc}_$OLD.liblz4.a" | awk '/lz4\.o/{print $1; exit}')
    tn=$(size "bin/${cc}_$NEW.liblz4.a" | awk '/lz4\.o/{print $1; exit}')
    echo "$cc $to $tn" | awk '{ printf "  %-6s : %7d -> %7d B (%+d B)\n", $1, $2, $3, $3-$2 }'
done

echo ""
echo "== 2. Block API (up to 64 MB): LZ4_compress_fast_extState_fastReset + LZ4_decompress_safe =="
for cc in $CCS; do
    [ -x "bin/${cc}_$OLD.blk" ] || continue
    echo "--- $cc ---"
    for bs in 1024 4096 8192 16384 32768 65536 131072; do
        sco=0; scn=0; sdo=0; sdn=0; ro=0; rn=0; r=0
        while [ "$r" -lt "$ROUNDS" ]; do
            outo=$($PIN "bin/${cc}_$OLD.blk" "$SILESIA" "$bs")
            outn=$($PIN "bin/${cc}_$NEW.blk" "$SILESIA" "$bs")
            co=$(echo "$outo" | awk '{print $1}')
            ro=$(echo "$outo" | awk '{print $2}')
            do_=$(echo "$outo" | awk '{print $3}')
            cn=$(echo "$outn" | awk '{print $1}')
            rn=$(echo "$outn" | awk '{print $2}')
            dn=$(echo "$outn" | awk '{print $3}')
            sco=$(echo "$sco $co" | awk '{print $1+$2}')
            scn=$(echo "$scn $cn" | awk '{print $1+$2}')
            sdo=$(echo "$sdo $do_" | awk '{print $1+$2}')
            sdn=$(echo "$sdn $dn" | awk '{print $1+$2}')
            r=$((r+1))
        done
        echo "$bs $sco $scn $ro $rn $sdo $sdn" | awk -v n="$ROUNDS" '{
            co=$2/n; cn=$3/n; do_=$6/n; dn=$7/n;
            printf "  bs=%6d | C: %6.1f -> %6.1f (%+5.1f%%) | ratio: %.4f -> %.4f (%+5.2f%%) | D: %5.0f -> %5.0f (%+5.1f%%)\n",
                $1, co, cn, (cn/co-1)*100, $4, $5, ($5/$4-1)*100, do_, dn, (dn/do_-1)*100
        }'
    done
done

# lz4bench binary extra_flags : prints "comp_MBs ratio dec_MBs"
lz4bench() {
    bin=$1; extra=$2
    # shellcheck disable=SC2086
    $PIN "$bin" -b1 $extra -i2 sil32m 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 |
        awk -F',' '{
            r=$1; sub(/^.*\(/,"",r); sub(/\).*$/,"",r);
            c=$2; gsub(/[^0-9.]/,"",c);
            d=$3; gsub(/[^0-9.]/,"",d);
            print c, r, d
        }'
}

compare_cli() {
    label=$1; extra=$2
    for cc in $CCS; do
        [ -x "bin/${cc}_$OLD.lz4" ] || continue
        sco=0; scn=0; sdo=0; sdn=0; ro=0; rn=0; r=0
        while [ "$r" -lt "$ROUNDS" ]; do
            outo=$(lz4bench "bin/${cc}_$OLD.lz4" "$extra")
            outn=$(lz4bench "bin/${cc}_$NEW.lz4" "$extra")
            co=$(echo "$outo" | awk '{print $1}')
            ro=$(echo "$outo" | awk '{print $2}')
            do_=$(echo "$outo" | awk '{print $3}')
            cn=$(echo "$outn" | awk '{print $1}')
            rn=$(echo "$outn" | awk '{print $2}')
            dn=$(echo "$outn" | awk '{print $3}')
            sco=$(echo "$sco $co" | awk '{print $1+$2}')
            scn=$(echo "$scn $cn" | awk '{print $1+$2}')
            sdo=$(echo "$sdo $do_" | awk '{print $1+$2}')
            sdn=$(echo "$sdn $dn" | awk '{print $1+$2}')
            r=$((r+1))
        done
        echo "$label|$cc|$sco $scn $ro $rn $sdo $sdn" | awk -F'|' -v n="$ROUNDS" '{
            split($3,a," ");
            co=a[1]/n; cn=a[2]/n; do_=a[5]/n; dn=a[6]/n;
            printf "  %-18s %-6s | C: %6.1f -> %6.1f (%+5.1f%%) | ratio: %.3f -> %.3f (%+5.2f%%) | D: %5.0f -> %5.0f (%+5.1f%%)\n",
                $1, $2, co, cn, (cn/co-1)*100, a[3], a[4], (a[4]/a[3]-1)*100, do_, dn, (dn/do_-1)*100
        }'
    done
}

echo ""
echo "== 3. lz4 -b1 CLI (-i2, 32 MB silesia) =="
compare_cli "L1 -B4 -BI"          "-B4 -BI"
compare_cli "L1 -B4 -BI --fast=4" "-B4 -BI --fast=4"
compare_cli "L1 -B5 -BD"          "-B5 -BD"
compare_cli "L1 -B5 -BD --fast=4" "-B5 -BD --fast=4"
echo "== done =="
