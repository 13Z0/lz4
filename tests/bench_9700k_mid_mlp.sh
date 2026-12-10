#!/bin/sh
# bench_9700k_mid_mlp.sh : LZ4MID (level 2) compression speed on another cpu (ex : i7-9700K),
#   dev vs vc (preload hash4Table MLP, -112 B) vs vs (+ NOINLINE noDict/dictCtx specialization)
#
# usage : sh bench_9700k_mid_mlp.sh /path/to/silesia.tar [workdir]
#   CCS="gcc clang" sh ...                (compilers, default : gcc clang)
#   CORE=2 sh ...                         (cpu to pin, default 2 ; needs taskset)
#   ROUNDS=3 sh ...                       (rounds, alternating builds, default 3)
#
# Measures lz4 -b2 (-B7, -B4) and sanity checks -b3, -b9 on 32 MB of silesia.tar, alternating builds.
# Builds use the default Makefile flags (JCC erratum mitigation included).
set -e
SILESIA=${1:?usage : $0 /path/to/silesia.tar [workdir]}
case "$SILESIA" in /*) ;; *) SILESIA=$PWD/$SILESIA ;; esac
WORK=${2:-$PWD/bench_mid_mlp}
case "$WORK" in /*) ;; *) WORK=$PWD/$WORK ;; esac
CCS=${CCS:-"gcc clang"}
CORE=${CORE:-2}
ROUNDS=${ROUNDS:-3}
REPO=${REPO:-https://github.com/lz4/lz4.git}
BRANCH=bench-mid-mlp

mkdir -p "$WORK/bin"
cd "$WORK"
[ -d src ] || git clone -q -b "$BRANCH" "$REPO" src
git -C src fetch -q origin
VS=$(git -C src rev-parse --short "origin/$BRANCH~1")   # vc + NOINLINE noDict/dictCtx
VC=$(git -C src rev-parse --short "origin/$BRANCH~2")   # vc: preload hash4Table MLP only
OLD=$(git -C src rev-parse --short "origin/$BRANCH~3")  # dev base

# data : 32 MB from silesia.tar
[ -f sil32m ] || head -c 33554432 "$SILESIA" > sil32m

for cc in $CCS; do
    command -v "$cc" >/dev/null || { echo "skip missing compiler: $cc"; continue; }
    for c in $OLD $VC $VS; do
        b=bin/${cc}_$c
        [ -x "$b.lz4" ] && continue
        git -C src checkout -q -f "$c"
        make -s -C src clean >/dev/null
        make -s -C src -j"$(nproc)" lz4 CC="$cc" >/dev/null
        cp -L src/lz4 "$b.lz4"
    done
done

# Verify 100% bit-identity for L2 (-B7 and -B4)
for cc in $CCS; do
    [ -x "bin/${cc}_$OLD.lz4" ] || continue
    for blk in -B7 -B4; do
        h0=$("bin/${cc}_$OLD.lz4" -2 $blk -c -T1 sil32m | sha256sum | awk '{print $1}')
        hc=$("bin/${cc}_$VC.lz4"  -2 $blk -c -T1 sil32m | sha256sum | awk '{print $1}')
        hs=$("bin/${cc}_$VS.lz4"  -2 $blk -c -T1 sil32m | sha256sum | awk '{print $1}')
        if [ "$h0" != "$hc" ] || [ "$h0" != "$hs" ]; then
            echo "ERROR: bit-identity mismatch ($cc $blk)" >&2
            exit 1
        fi
    done
    break
done
echo "== bit-identity OK (L2 -B7, -B4)"

PIN=""
command -v taskset >/dev/null && PIN="taskset -c $CORE"

# lz4cspeed binary extra_flags level : compression speed (MB/s)
lz4cspeed() {
    bin=$1; blk=$2; lvl=$3
    if [ -n "$blk" ]; then
        $PIN "$bin" -b"$lvl" "$blk" -i3 sil32m 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 |
            sed 's/.*), *\([0-9.]*\) MB\/s, *\([0-9.]*\) MB\/s.*/\1/'
    else
        $PIN "$bin" -b"$lvl" -i3 sil32m 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 |
            sed 's/.*), *\([0-9.]*\) MB\/s, *\([0-9.]*\) MB\/s.*/\1/'
    fi
}

# compare label blk lvl : average over ROUNDS, alternating dev / vc / vs
compare() {
    label=$1; blk=$2; lvl=$3
    for cc in $CCS; do
        [ -x "bin/${cc}_$OLD.lz4" ] || continue
        s0=0; sc=0; ss=0; r=0
        while [ "$r" -lt "$ROUNDS" ]; do
            v0=$(lz4cspeed "bin/${cc}_$OLD.lz4" "$blk" "$lvl")
            vc=$(lz4cspeed "bin/${cc}_$VC.lz4"  "$blk" "$lvl")
            vs=$(lz4cspeed "bin/${cc}_$VS.lz4"  "$blk" "$lvl")
            s0=$(echo "$s0 $v0" | awk '{print $1+$2}')
            sc=$(echo "$sc $vc" | awk '{print $1+$2}')
            ss=$(echo "$ss $vs" | awk '{print $1+$2}')
            r=$((r+1))
        done
        echo "$label|$cc|$s0 $sc $ss" | awk -F'|' -v n="$ROUNDS" '{
            split($3,a," ");
            printf "%-10s %-8s dev=%6.1f  vc=%6.1f (%+5.2f%%)  vs=%6.1f (%+5.2f%%)\n",
                $1, $2, a[1]/n, a[2]/n, (a[2]/a[1]-1)*100, a[3]/n, (a[3]/a[1]-1)*100
        }'
    done
}

echo "== cpu : $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2)"
echo "== dev=$OLD  vc(mlp)=$VC  vs(mlp+noinline)=$VS  ($ROUNDS rounds, -i3, 32 MB silesia)"
compare "L2 -B7" ""    2
compare "L2 -B4" "-B4" 2
compare "L3 -B7" ""    3
compare "L9 -B7" ""    9
echo "== done"
