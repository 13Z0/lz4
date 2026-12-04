#!/bin/sh
# bench_9700k_hcpa.sh : lz4hc pattern analysis change vs dev, on another cpu (not for merge)
#   part 1 : zram-like : each 4 KB page of process memory compressed alone, levels 3 6 9, without and with a 16 KB dictionary
#   part 2 : lz4 -b -T1 on silesia, levels 3 6 9 12 ; output check, levels 1-12
# usage : sh tests/bench_9700k_hcpa.sh /path/to/silesia.tar [workdir]
#   CCS="gcc-13 clang-18" (default : gcc clang) ; ROUNDS=5 (default 3) ; CORE=3 (default 2) ; PARTS="1" (default "1 2")
#   LEVELS="9" (default : 3 6 9 in part 1, 3 6 9 12 in part 2 ; the output check always covers levels 1-12)
# needs : python3, g++ (memory capture), perf (optional : instruction counts), zstd (optional : dictionary training)
set -e
SILESIA=${1:?usage : sh tests/bench_9700k_hcpa.sh /path/to/silesia.tar [workdir]}
case $SILESIA in /*) ;; *) SILESIA=$PWD/$SILESIA ;; esac
WORK=${2:-$PWD/bench_hcpa}
case $WORK in /*) ;; *) WORK=$PWD/$WORK ;; esac
REPO=$(cd "$(dirname "$0")/.." && pwd)
CCS=${CCS:-"gcc clang"}; ROUNDS=${ROUNDS:-3}; CORE=${CORE:-2}; PARTS=${PARTS:-"1 2"}
BASE=84e059af   # dev
NEW=3e226a0e    # lz4hc: pattern analysis compiled out of levels 3-8, and only for runs >= 24 bytes at level 9
PIN=""; command -v taskset >/dev/null 2>&1 && PIN="taskset -c $CORE"
PERF=""; perf stat -e instructions true >/dev/null 2>&1 && PERF=1
mkdir -p "$WORK/bin" "$WORK/data"

cat > "$WORK/zram.c" <<'EOF'
/* zram.c PAGES LEVEL MODE DICT : each 4 KB page alone ; MODE 0 : LZ4_compress_HC_extStateHC() ;
 * MODE 1 : LZ4_resetStreamHC_fast() + LZ4_loadDictHC() + LZ4_compress_HC_continue() (zram's lz4hc backend with a dictionary) */
#define LZ4_HC_STATIC_LINKING_ONLY
#include "lz4hc.h"
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static void* load(const char* fn, size_t* size) {
    FILE* f = fopen(fn, "rb"); void* p; if (!f) { perror(fn); exit(1); }
    fseek(f, 0, SEEK_END); *size = (size_t)ftell(f); fseek(f, 0, SEEK_SET);
    p = malloc(*size); if (fread(p, 1, *size, f) != *size) exit(1); fclose(f); return p;
}
int main(int argc, char** argv) {
    size_t size, dsize = 0, i, total = 0;
    const char* src = (const char*)load(argv[1], &size);
    int const level = atoi(argv[2]), mode = atoi(argv[3]);
    const char* dict = mode ? (const char*)load(argv[4], &dsize) : NULL;
    static char dst[LZ4_COMPRESSBOUND(4096)];
    LZ4_streamHC_t* const s = LZ4_createStreamHC();
    struct timespec t0, t1; double sec;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    for (i = 0; i + 4096 <= size; i += 4096) {
        int r;
        if (mode == 0) r = LZ4_compress_HC_extStateHC(s, src + i, dst, 4096, (int)sizeof(dst), level);
        else { LZ4_resetStreamHC_fast(s, level); LZ4_loadDictHC(s, dict, (int)dsize); r = LZ4_compress_HC_continue(s, src + i, dst, 4096, (int)sizeof(dst)); }
        if (r <= 0) { fprintf(stderr, "error page %zu\n", i / 4096); return 1; }
        total += (size_t)r;
    }
    clock_gettime(CLOCK_MONOTONIC, &t1);
    sec = (double)(t1.tv_sec - t0.tv_sec) + (double)(t1.tv_nsec - t0.tv_nsec) / 1e9;
    printf("%zu %.1f\n", total, (double)size / sec / 1e6);
    return 0;
}
EOF

for c in $BASE $NEW; do
    [ -d "$WORK/src_$c" ] || { mkdir -p "$WORK/src_$c"; git -C "$REPO" archive "$c" | tar -x -C "$WORK/src_$c"; }
    for cc in $CCS; do
        [ -x "$WORK/bin/zram_${cc}_$c" ] && continue
        make -s -C "$WORK/src_$c" clean >/dev/null
        make -s -C "$WORK/src_$c" -j"$(nproc)" lz4 CC="$cc" >/dev/null
        make -s -C "$WORK/src_$c/lib" -j"$(nproc)" liblz4.a CC="$cc" >/dev/null
        cp "$WORK/src_$c/lz4" "$WORK/bin/lz4_${cc}_$c"
        $cc -O3 -I "$WORK/src_$c/lib" "$WORK/zram.c" "$WORK/src_$c/lib/liblz4.a" -o "$WORK/bin/zram_${cc}_$c"
    done
done
name() { [ "$1" = $BASE ] && echo dev || echo new; }
echo "== cpu : $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2)"
for cc in $CCS; do echo "== $cc : $($cc --version | head -1)"; done

case " $PARTS " in *" 1 "*)
# process memory : anonymous rw pages, same-filled pages left out (zram stores them apart).
# dump.py runs the workload itself : with Yama ptrace_scope=1 (Ubuntu), only a descendant's memory can be read.
cat > "$WORK/dump.py" <<'EOF'
import sys, os, signal, subprocess, time
out, maxp, kind = sys.argv[1], int(sys.argv[2]), sys.argv[3]
CPP = r"""#include <bits/stdc++.h>
#include <regex>
template<int N> struct T { std::map<std::string,std::vector<T<N-1>>> m; int f(){ std::regex r("a+b"); return std::regex_match("aab", r) + (int)m.size(); } };
template<> struct T<0> { int f(){return 0;} };
int g(){ T<6> t; return t.f(); }
"""
PYW = r"""
import ast, glob, time, sys
fs = sorted(glob.glob(sys.prefix + '/lib*/python3*/**/*.py', recursive=True))[:400]
t = []
for f in fs:
    try: t.append(ast.parse(open(f, encoding='utf-8', errors='replace').read()))
    except Exception: pass
print('ready', flush=True); time.sleep(120)
"""
def find_child(ppid, comm):
    for d in os.listdir('/proc'):
        if not d.isdigit(): continue
        try: st = open('/proc/%s/stat' % d).read()
        except OSError: continue
        if st[st.index('(') + 1:st.rindex(')')] == comm and int(st[st.rindex(')') + 2:].split()[1]) == ppid: return int(d)
    return None
def dump(pid):
    pages = []
    with open('/proc/%d/mem' % pid, 'rb', 0) as mem:
        for line in open('/proc/%d/maps' % pid):
            f = line.split()
            if f[1] != 'rw-p' or (len(f) > 5 and not f[5].startswith(('[heap', '[stack', '[anon'))): continue
            lo, hi = (int(x, 16) for x in f[0].split('-'))
            for a in range(lo, hi, 4096):
                try: mem.seek(a); p = mem.read(4096)
                except OSError: continue
                if len(p) == 4096 and p != p[:8] * 512: pages.append(p)
    return pages
pages = None
if kind == 'cc1':
    src = out + '.cpp'; open(src, 'w').write(CPP)
    for delay in (1.2, 0.6, 0.3):   # cc1plus must still run after the delay
        g = subprocess.Popen(['g++', '-O2', '-std=c++17', '-c', src, '-o', os.devnull])
        pid = None
        for i in range(200):
            time.sleep(0.02); pid = find_child(g.pid, 'cc1plus')
            if pid: break
        if pid:
            time.sleep(delay)
            try: os.kill(pid, signal.SIGSTOP)
            except ProcessLookupError: pid = None
        if pid:
            try: pages = dump(pid)
            finally: os.kill(pid, signal.SIGCONT)
        g.wait()
        if pages: break
else:
    w = subprocess.Popen([sys.executable, '-c', PYW], stdout=subprocess.PIPE, text=True)
    try:
        w.stdout.readline(); pages = dump(w.pid)
    finally:
        w.kill(); w.wait()
if not pages: sys.exit('%s : no memory captured' % kind)
step = max(1, len(pages) // maxp)
sel = pages[::step][:maxp]; rest = pages[step // 2::step]
open(out, 'wb').write(b''.join(sel)); open(out + '.train', 'wb').write(b''.join(rest[:300]))
print('%s : %d pages kept of %d' % (out.split('/')[-1], len(sel), len(pages)))
EOF
D=$WORK/data
[ -s "$D/cc1.pages" ] || python3 "$WORK/dump.py" "$D/cc1.pages" 4096 cc1
[ -s "$D/py.pages" ] || python3 "$WORK/dump.py" "$D/py.pages" 4096 py
if [ ! -s "$D/dict16k" ]; then
    cat "$D"/*.train > "$D/train.all"
    if command -v zstd >/dev/null 2>&1; then
        mkdir -p "$D/train"; split -b 4096 "$D/train.all" "$D/train/p"
        zstd -q --train -r "$D/train" --maxdict=16384 -o "$D/dict16k" || head -c 16384 "$D/train.all" > "$D/dict16k"
        rm -rf "$D/train"
    else head -c 16384 "$D/train.all" > "$D/dict16k"; fi
fi
echo "== part 1 : 4 KB pages alone (zram-like), new vs dev, median of $ROUNDS alternated runs"
one() {   # bin pages level mode -> "instr MB/s size"
    if [ -n "$PERF" ]; then
        $PIN perf stat -x, -e instructions -o "$WORK/ps" "$1" "$2" $3 $4 "$D/dict16k" > "$WORK/po"
        echo "$(cut -d, -f1 < "$WORK/ps" | grep -E '^[0-9]+$' | head -1) $(cut -d' ' -f2 < "$WORK/po") $(cut -d' ' -f1 < "$WORK/po")"
    else
        $PIN "$1" "$2" $3 $4 "$D/dict16k" > "$WORK/po"; echo "0 $(cut -d' ' -f2 < "$WORK/po") $(cut -d' ' -f1 < "$WORK/po")"
    fi
}
for cc in $CCS; do for p in cc1 py; do [ -s "$D/$p.pages" ] || continue; for m in 0 1; do for l in ${LEVELS:-3 6 9}; do
    : > "$WORK/acc"; r=0
    while [ $r -lt "$ROUNDS" ]; do
        for c in $BASE $NEW; do echo "$(name $c) $(one "$WORK/bin/zram_${cc}_$c" "$D/$p.pages" $l $m)" >> "$WORK/acc"; done; r=$((r+1))
    done
    o=$(grep '^dev ' "$WORK/acc" | sort -k3 -n | awk -v n="$ROUNDS" 'NR==int((n+1)/2){print $2, $3, $4}')
    w=$(grep '^new ' "$WORK/acc" | sort -k3 -n | awk -v n="$ROUNDS" 'NR==int((n+1)/2){print $2, $3, $4}')
    echo "$cc $p $m $l $o $w" | awk '{ printf "%-6s %-4s %-7s L%s : speed %7.1f -> %7.1f MB/s %+6.1f%%   instructions %s   size %+.2f%%\n",
        $1, $2, ($3 ? "dict" : "no dict"), $4, $6, $9, ($9/$6-1)*100, ($5 > 0 ? sprintf("%+6.1f%%", ($8/$5-1)*100) : "n/a"), ($10/$7-1)*100 }'
done; done; done; done ;;
esac

case " $PARTS " in *" 2 "*)
echo "== part 2 : silesia, lz4 -b -T1, mean of $ROUNDS alternated rounds"
for cc in $CCS; do for l in 1 2 3 4 5 6 7 8 9 10 11 12; do
    a=$("$WORK/bin/lz4_${cc}_$BASE" -$l -T1 -c "$SILESIA" | cksum); b=$("$WORK/bin/lz4_${cc}_$NEW" -$l -T1 -c "$SILESIA" | cksum)
    [ "$a" = "$b" ] || [ $l = 9 ] || echo "!! $cc -$l : output differs from dev (expected at level 9 only)"
done; done
speed() { $PIN "$1" -b"$2" -i3 -T1 "$SILESIA" 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 | sed 's/.*), *\([0-9.]*\) MB\/s.*/\1/'; }
for cc in $CCS; do for l in ${LEVELS:-3 6 9 12}; do
    lo=""; ln=""; r=0
    while [ $r -lt "$ROUNDS" ]; do lo="$lo $(speed "$WORK/bin/lz4_${cc}_$BASE" $l)"; ln="$ln $(speed "$WORK/bin/lz4_${cc}_$NEW" $l)"; r=$((r+1)); done
    echo "$cc $l |$lo |$ln" | awk -F'|' '{ split($1, h, " "); no = split($2, o, " "); nn = split($3, w, " ");
        so = 0; for (i = 1; i <= no; i++) so += o[i]; sn = 0; for (i = 1; i <= nn; i++) sn += w[i]; so /= no; sn /= nn;
        printf "%-6s -%-2s : %7.1f -> %7.1f MB/s  %+5.1f%%   (dev :%s ; new :%s)\n", h[1], h[2], so, sn, (sn/so-1)*100, $2, $3 }'
done; done ;;
esac
