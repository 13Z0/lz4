#!/bin/sh
# bench_9700k_compare_first.sh : compression speed, dev vs a21c19cb
#   (linked blocks compare candidates before checking their distance)
#
# usage : sh tests/bench_9700k_compare_first.sh /path/to/silesia.tar [workdir]
#   CCS="gcc-13 clang-18" sh ...   compilers (default : gcc clang)
#   CPUS=2,3 sh ...                cpus to pin (default 2,3 ; needs taskset)
#   ROUNDS=3 sh ...                rounds, alternating builds (default 3)
# Builds use the default Makefile flags (JCC erratum mitigation included).
# -B5 -BI is a control : its code doesn't change.
set -e
SILESIA=${1:?usage : $0 /path/to/silesia.tar [workdir]}
case $SILESIA in /*) ;; *) SILESIA=$PWD/$SILESIA ;; esac
SRC=$(cd "$(dirname "$0")/.." && pwd)
WORK=${2:-$PWD/bench_compare_first}
case $WORK in /*) ;; *) WORK=$PWD/$WORK ;; esac
CCS=${CCS:-"gcc clang"}
CPUS=${CPUS:-2,3}
ROUNDS=${ROUNDS:-3}
CONFIGS="-B5 -BD --single-thread|-B4 -BD --single-thread|-B7 -BD --single-thread|-B5 -BD|-B5 -BI --single-thread"

BASE=fa5a9c53   # dev
NEW=a21c19cb    # linked blocks compare candidates first

mkdir -p "$WORK/bin"
cd "$WORK"

PIN=""
command -v taskset >/dev/null && PIN="taskset -c $CPUS"

for c in $BASE $NEW; do
    [ -d src_$c ] || { mkdir src_$c; git -C "$SRC" archive $c | tar -x -C src_$c; }
    for cc in $CCS; do
        b=bin/lz4_${cc}_$c
        [ -x "$b" ] && continue
        make -s -C src_$c clean >/dev/null
        make -s -C src_$c -j"$(nproc)" lz4 CC="$cc" >/dev/null
        cp -L src_$c/lz4 "$b"
    done
done

# speed binary options... : compression speed (MB/s), lz4 -b1 -i2
speed() {
    b=$1; shift
    $PIN "$b" -b1 -i2 "$@" "$SILESIA" 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 |
        sed 's/.*), *\([0-9.]*\) MB\/s.*/\1/'
}

echo "== cpu : $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2) ; silesia -1 ; $BASE (dev) -> $NEW"
oldifs=$IFS; IFS='|'; set -f   # POSIX sh : configurations separated by '|'
for o in $CONFIGS; do
    IFS=$oldifs
    for cc in $CCS; do
        so=0; sn=0; r=0
        while [ $r -lt "$ROUNDS" ]; do
            so=$(echo "$so $(speed bin/lz4_${cc}_$BASE $o)" | awk '{print $1+$2}')
            sn=$(echo "$sn $(speed bin/lz4_${cc}_$NEW $o)" | awk '{print $1+$2}')
            r=$((r+1))
        done
        echo "$cc $o $so $sn" | awk -v n="$ROUNDS" '{
            o=$(NF-1)/n; w=$NF/n; $NF=""; $(NF-1)="";
            printf "%-36s %8.1f -> %8.1f MB/s  %+5.1f%%\n", $0, o, w, (w/o-1)*100 }'
    done
    IFS='|'
done
IFS=$oldifs; set +f
