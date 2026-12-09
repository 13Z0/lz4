#!/bin/sh
# bench_9700k_2239.sh : HC compression speed on another cpu (ex : i7-9700K), dev vs branch bench-2239 (= PR #2239) :
#   - lz4hc: break early before DELTANEXTU16(chainTable, ...) when nbAttempts reaches 0
#
# usage : sh bench_9700k_2239.sh /path/to/silesia.tar [workdir]
#   CCS="gcc-13 gcc-14 clang-18" sh ...   (compilers, default : gcc clang)
#   LEVELS="3 4 6 9 12" sh ...            (levels, default : 3 4 5 6 8 9 10 12)
#   CORE=3 sh ...                         (cpu to pin, default 2 ; needs taskset)
#   ROUNDS=5 sh ...                       (rounds, alternating builds, default 3)
#
# Measures lz4 -b<lvl> -i3 compression speed on 32 MB of silesia.tar, alternating dev and branch builds.
# Builds use the default Makefile flags (JCC erratum mitigation included).
set -e
SILESIA=${1:?usage : $0 /path/to/silesia.tar [workdir]}
case "$SILESIA" in /*) ;; *) SILESIA=$PWD/$SILESIA ;; esac
WORK=${2:-$PWD/bench_2239}
CCS=${CCS:-"gcc clang"}
LEVELS=${LEVELS:-"3 4 5 6 8 9 10 12"}
CORE=${CORE:-2}
ROUNDS=${ROUNDS:-3}
REPO=${REPO:-https://github.com/lz4/lz4.git}
BRANCH=bench-2239

mkdir -p "$WORK/bin"
cd "$WORK"
[ -d src ] || git clone -q "$REPO" src
git -C src fetch -q origin
NEW=$(git -C src rev-parse --short "origin/$BRANCH~1")   # the branch without this script
OLD=$(git -C src rev-parse --short "$(git -C src merge-base origin/dev "$NEW")")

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

# lz4cspeed binary level : compression speed (MB/s)
lz4cspeed() {
    $PIN "$1" -b"$2" -i3 sil32m 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 |
        sed 's/.*), *\([0-9.]*\) MB\/s, *\([0-9.]*\) MB\/s.*/\1/'
}

# compare level : average over ROUNDS, alternating builds
compare() {
    lvl=$1
    for cc in $CCS; do
        [ -x "bin/${cc}_$OLD.lz4" ] || continue
        so=0; sn=0; r=0
        while [ "$r" -lt "$ROUNDS" ]; do
            o=$(lz4cspeed "bin/${cc}_$OLD.lz4" "$lvl")
            n=$(lz4cspeed "bin/${cc}_$NEW.lz4" "$lvl")
            so=$(echo "$so $o" | awk '{print $1+$2}')
            sn=$(echo "$sn $n" | awk '{print $1+$2}')
            r=$((r+1))
        done
        echo "L$lvl $cc $so $sn" | awk -v n="$ROUNDS" '{
            printf "%-8s %-12s %8.1f -> %8.1f MB/s  %+6.2f%%\n", $1, $2, $3/n, $4/n, ($4/$3-1)*100 }'
    done
}

echo "== cpu : $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2)"
echo "== dev $OLD -> bench-2239 $NEW, $ROUNDS rounds (lz4 -b<lvl> -i3 on 32 MB silesia)"
for lvl in $LEVELS; do
    compare "$lvl"
done
echo "== done"
