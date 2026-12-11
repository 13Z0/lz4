#!/bin/sh
# bench_9700k_litcopy32.sh : L1 / --fast compression speed on another cpu (ex : i7-9700K),
#   dev vs bounds-safe memcpy(16) + LZ4_wildCopy32 literal copy (#2254 prototype)
#
# usage : sh bench_9700k_litcopy32.sh /path/to/silesia.tar [workdir]
#   CCS="gcc clang" sh ...                (compilers, default : gcc clang)
#   CORE=2 sh ...                         (cpu to pin, default 2 ; needs taskset)
#   ROUNDS=4 sh ...                       (rounds, alternating builds, default 4)
#
# Measures lz4 -b1 compression speed (MB/s) on 32 MB of silesia.tar, alternating builds.
# Builds use the default Makefile flags (JCC erratum mitigation included).
set -e
SILESIA=${1:?usage : $0 /path/to/silesia.tar [workdir]}
case "$SILESIA" in /*) ;; *) SILESIA=$PWD/$SILESIA ;; esac
WORK=${2:-$PWD/bench_litcopy32}
case "$WORK" in /*) ;; *) WORK=$PWD/$WORK ;; esac
CCS=${CCS:-"gcc clang"}
CORE=${CORE:-2}
ROUNDS=${ROUNDS:-4}
REPO=${REPO:-https://github.com/lz4/lz4.git}
BRANCH=bench-litcopy32

mkdir -p "$WORK/bin"
cd "$WORK"
[ -d src ] || git clone -q -b "$BRANCH" "$REPO" src
git -C src fetch -q origin
NEW=$(git -C src rev-parse --short "origin/$BRANCH~1")   # branch without this script
OLD=$(git -C src rev-parse --short "origin/$BRANCH~2")   # dev base

# data : 32 MB from silesia.tar
[ -f sil32m ] || head -c 33554432 "$SILESIA" > sil32m

for cc in $CCS; do
    command -v "$cc" >/dev/null || { echo "skip missing compiler: $cc"; continue; }
    for c in $OLD $NEW; do
        b=bin/${cc}_$c
        [ -x "$b.lz4" ] && continue
        git -C src checkout -q -f "$c"
        make -s -C src clean >/dev/null
        make -s -C src -j"$(nproc)" lz4 CC="$cc" >/dev/null
        cp -L src/lz4 "$b.lz4"
    done
done

PIN=""
command -v taskset >/dev/null && PIN="taskset -c $CORE"

# lz4cspeed binary extra_flags : compression speed (MB/s)
lz4cspeed() {
    bin=$1; extra=$2
    # shellcheck disable=SC2086
    $PIN "$bin" -b1 $extra -i3 sil32m 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 |
        awk -F',' '{gsub(/[^0-9.]/,"",$2); print $2}'
}

# compare label extra : average over ROUNDS, alternating builds
compare() {
    label=$1; extra=$2
    for cc in $CCS; do
        [ -x "bin/${cc}_$OLD.lz4" ] || continue
        so=0; sn=0; r=0
        while [ "$r" -lt "$ROUNDS" ]; do
            o=$(lz4cspeed "bin/${cc}_$OLD.lz4" "$extra")
            n=$(lz4cspeed "bin/${cc}_$NEW.lz4" "$extra")
            so=$(echo "$so $o" | awk '{print $1+$2}')
            sn=$(echo "$sn $n" | awk '{print $1+$2}')
            r=$((r+1))
        done
        echo "$label|$cc|$so $sn" | awk -F'|' -v n="$ROUNDS" '{
            split($3,a," ");
            printf "%-14s %-8s %7.1f -> %7.1f MB/s  %+6.2f%%\n",
                $1, $2, a[1]/n, a[2]/n, (a[2]/a[1]-1)*100
        }'
    done
}

echo "== cpu : $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2)"
echo "== dev=$OLD -> litcopy32=$NEW ($ROUNDS rounds, -i3, 32 MB silesia, compression MB/s)"
compare "L1"          ""
compare "L1 --fast=4" "--fast=4"
compare "L1 --fast=10" "--fast=10"
compare "L1 --fast=30" "--fast=30"
compare "L1 -B4"      "-B4"
echo "== done"
