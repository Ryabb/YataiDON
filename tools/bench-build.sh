#!/usr/bin/env bash
# Benchmark the desktop build scripts (build_release.sh / build_re.sh).
#
#   tools/bench-build.sh all     [--bgfx] [--label L]   cold x2, warm x3, incremental x3, then report
#   tools/bench-build.sh cold    [--bgfx] [--label L] [--split]
#   tools/bench-build.sh resume                         finish a --split cold run
#   tools/bench-build.sh warm    [--bgfx] [--label L]   rerun build_release.sh, nothing changed
#                                                       (BENCH_ARGS=--clean adds flags to the script)
#   tools/bench-build.sh incr    [--bgfx] [--label L]   touch one src/ file, run build_re.sh
#   tools/bench-build.sh report  [--bgfx] [--label L]   medians -> build-bench/<label>-<backend>.md
#   tools/bench-build.sh compare BEFORE AFTER [--bgfx]  -> build-bench/compare-<BEFORE>-<AFTER>-<backend>.md
#   tools/bench-build.sh cleanup                        delete the temporary ccache dir
#
# A cold run deletes build/, .cmake-deps/ and ./YataiDON and points CCACHE_DIR at an empty
# temporary dir (BENCH_CCACHE_DIR, default $TMPDIR/yataidon-bench-ccache); warm and incremental
# runs reuse that dir, so they see the cache the cold run filled. Your own ccache, .env,
# config.toml, scores.db, Songs/ and Skins/ are never touched; the build scripts themselves
# rewrite Skins/*/checksums.sha256 as usual.
#
# --split stops a cold run as soon as configure finishes and `resume` runs the rest through
# build_re.sh (the same build command and post-steps). Only for sandboxes that cap how long one
# command may run; the phases are timed the same way.
#
# Results: build-bench/runs.tsv (one line per run), build-bench/logs/ (timestamped logs, .ninja_log,
# per-dependency fetch times), build-bench/fingerprint-*.txt and a copy of each cold-run binary in
# build-bench/bin/. JOBS is passed through to the scripts.
#
#   tools/bench-build.sh fingerprint NAME             fingerprint ./YataiDON as build-bench/fingerprint-NAME.txt
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
OUT="$ROOT/build-bench"
LOGS="$OUT/logs"
RUNS="$OUT/runs.tsv"
STATE="$OUT/.split-state"
CC_DIR="${BENCH_CCACHE_DIR:-${TMPDIR:-/tmp}/yataidon-bench-ccache}"
INCR_FILE="${BENCH_INCR_FILE:-src/scenes/title.cpp}"

cmd="${1:-}"; shift || true
backend=raylib; label=current; split=0; positional=()
while [ $# -gt 0 ]; do
    case "$1" in
        --bgfx) backend=bgfx ;;
        --label) label="$2"; shift ;;
        --split) split=1 ;;
        *) positional+=("$1") ;;
    esac
    shift
done
mkdir -p "$LOGS"
[ -f "$RUNS" ] || printf 'label\tbackend\tkind\trun\tconfigure_s\tcompile_s\tpost_s\tchecksums_s\ttotal_s\tedges\trc\tccache\twhen\tnote\n' > "$RUNS"

die() { echo "bench: $*" >&2; exit 1; }

# Timestamp every line. LC_NUMERIC only for this subshell, so the build scripts keep your locale
# (their `sort` decides the order of the skin checksum files).
stamp() {
    LC_NUMERIC=C
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        printf '%s %s\n' "${EPOCHREALTIME:-$(date +%s.%N)}" "$line"
    done
}
now() { LC_NUMERIC=C; printf '%s\n' "${EPOCHREALTIME:-$(date +%s.%N)}"; }
mtime() { [ -e "$1" ] && find "$1" -maxdepth 0 -printf '%T@\n' 2>/dev/null; }

fresh_ccache() {
    if [ -d "$CC_DIR" ]; then
        # only ever delete a dir this script created
        if [ -f "$CC_DIR/.yataidon-bench" ] || [ -z "$(ls -A "$CC_DIR")" ]; then
            rm -rf "$CC_DIR"
        else
            die "$CC_DIR exists and was not made by this script; set BENCH_CCACHE_DIR"
        fi
    fi
    mkdir -p "$CC_DIR" && touch "$CC_DIR/.yataidon-bench"
}

next_run() { # label backend kind -> next run number
    awk -F'\t' -v l="$1" -v b="$2" -v k="$3" '$1==l && $2==b && $3==k {n=$4} END {print n+1}' "$RUNS"
}

# run_script <log> <script> [args]  -> sets T0 T1 RC; with SPLIT_STOP=1 stops after configure
run_script() {
    local log="$1"; shift
    command -v ccache >/dev/null 2>&1 && CCACHE_DIR="$CC_DIR" ccache -z >/dev/null 2>&1
    T0=$(now)
    if [ "${SPLIT_STOP:-0}" = 1 ] || [ -n "${BENCH_BUDGET:-}" ]; then
        set -m
        { CCACHE_DIR="$CC_DIR" bash "$@" 2>&1; echo "__BENCH_RC=$?"; } | stamp > "$log" &
        local pid=$! pgid start=$SECONDS
        pgid=$(ps -o pgid= -p "$pid" | tr -d ' ')
        while kill -0 "$pid" 2>/dev/null; do
            if [ "${SPLIT_STOP:-0}" = 1 ] && grep -q -- '-- Build files have been written to' "$log"; then
                kill -TERM -- "-$pgid" 2>/dev/null
                break
            fi
            if [ -n "${BENCH_BUDGET:-}" ] && [ $((SECONDS - start)) -ge "$BENCH_BUDGET" ]; then
                echo "bench: time budget of ${BENCH_BUDGET}s used up, stopping the build" >&2
                kill -TERM -- "-$pgid" 2>/dev/null
                break
            fi
            sleep 0.2
        done
        wait "$pid" 2>/dev/null
        set +m
    else
        { CCACHE_DIR="$CC_DIR" bash "$@" 2>&1; echo "__BENCH_RC=$?"; } | stamp > "$log"
    fi
    T1=$(now)
    RC=$(sed -n 's/^[0-9.]* __BENCH_RC=//p' "$log" | tail -1)
    RC="${RC:-143}"
}

# phases <log> <t0> <t1> -> "configure compile post checksums edges"
phases() {
    LC_ALL=C awk -v t0="$2" -v t1="$3" '
        / -- Build files have been written to/ { cfg = $1 }
        / Copying executable to root directory/ && !cp { cp = $1 }
        / Generating skin checksums/ && !ck { ck = $1 }
        / ninja: no work to do/ { edges = 0; nowork = 1 }
        match($0, /^[0-9.]+ \[[0-9]+\/[0-9]+\]/) {
            s = substr($0, RSTART, RLENGTH); sub(/^[0-9.]+ \[[0-9]+\//, "", s); sub(/\]$/, "", s)
            ran++; if (s + 0 > total) total = s + 0
        }
        END {
            c = cfg ? cfg : t0
            e = cp ? cp : t1
            printf "%.1f %.1f %.1f %.1f %s\n", c - t0, e - c, cp ? t1 - cp : 0, ck ? t1 - ck : 0, nowork ? 0 : ran + 0
        }' "$1"
}

ccache_summary() {
    command -v ccache >/dev/null 2>&1 || { echo none; return; }
    CCACHE_DIR="$CC_DIR" ccache --print-stats 2>/dev/null | LC_ALL=C awk '
        $1 ~ /^(direct_cache_hit|preprocessed_cache_hit)$/ { h += $2 }
        $1 == "cache_miss" { m += $2 }
        END { printf "hit=%d,miss=%d", h, m }'
}

record() { # label backend kind run phases... rc note
    local l="$1" b="$2" k="$3" n="$4" cfg="$5" cmp="$6" post="$7" ck="$8" edges="$9" rc="${10}" note="${11:-}"
    local total
    total=$(LC_ALL=C awk -v a="$cfg" -v b="$cmp" -v c="$post" 'BEGIN { printf "%.1f", a + b + c }')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$l" "$b" "$k" "$n" "$cfg" "$cmp" "$post" "$ck" \
        "$total" "$edges" "$rc" "$(ccache_summary)" "$(date '+%Y-%m-%d %H:%M')" "$note" >> "$RUNS"
    printf '%s %s %s #%s: configure %ss, compile %ss, post %ss (checksums %ss), total %ss, %s edges, rc %s\n' \
        "$l" "$b" "$k" "$n" "$cfg" "$cmp" "$post" "$ck" "$total" "$edges" "$rc"
}

# Per dependency: when its population started (s after the run started), download time, whole
# population time, size on disk. Reads the FetchContent stamp files (sub-build or direct layout).
fetch_times() { # t0 -> tsv on stdout
    local t0="$1" d name start dl done_ size
    printf 'dependency\tstart_s\tdownload_s\tpopulate_s\tsize_MB\n'
    {
        for d in .cmake-deps/*-subbuild; do
            [ -d "$d" ] || continue
            name=$(basename "$d" -subbuild)
            local sd="$d/$name-populate-prefix/src/$name-populate-stamp"
            start=$(mtime "$d/CMakeLists.txt"); dl=$(mtime "$sd/$name-populate-download")
            done_=$(mtime "$sd/$name-populate-done")
            local dls; dls=$(mtime "$sd/$name-populate-mkdir")
            size=$(du -sk ".cmake-deps/$name-src" 2>/dev/null | cut -f1)
            echo "$name ${start:-0} ${dls:-0} ${dl:-0} ${done_:-0} ${size:-0}"
        done
        for d in build/CMakeFiles/fc-stamp/*; do
            [ -d "$d" ] || continue
            name=$(basename "$d")
            start=$(mtime "build/CMakeFiles/fc-tmp/$name/download.cmake")
            dl=$(mtime "$d/download.stamp"); done_=$(mtime "$d/patch.stamp")
            size=$(du -sk ".cmake-deps/$name-src" 2>/dev/null | cut -f1)
            echo "$name ${start:-0} ${start:-0} ${dl:-0} ${done_:-0} ${size:-0}"
        done
    } | LC_ALL=C awk -v t0="$t0" '$2 > 0 {
            printf "%s\t%.1f\t%.1f\t%.1f\t%.1f\n", $1, $2 - t0, ($4 > 0 && $3 > 0) ? $4 - $3 : 0, ($5 > 0) ? $5 - $2 : 0, $6 / 1024
        }' | sort -t$'\t' -k2,2n
}

masked_sha() {
    local f="$1" tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/yd-fp.XXXXXX")
    if command -v objcopy >/dev/null 2>&1; then objcopy --remove-section=.note.gnu.build-id "$f" "$tmp"; else cp "$f" "$tmp"; fi
    LC_ALL=C sed 's/Date: [A-Z][a-z][a-z] [ 0-9][0-9] [0-9][0-9][0-9][0-9], Time: [0-9][0-9]:[0-9][0-9]:[0-9][0-9]/Date: XXX XX XXXX, Time: XX:XX:XX/g' \
        "$tmp" | sha256sum | cut -d' ' -f1
    rm -f "$tmp"
}

fingerprint() { # out-file [binary copy]
    {
        echo "# binary"
        if [ -f YataiDON ]; then
            sha256sum YataiDON
            # bx (bgfx backend) embeds __DATE__/__TIME__, and the GNU build-id hashes them: drop the
            # build-id note and mask the date (same length) to compare builds
            printf '%s  YataiDON (build-id removed, build date/time masked)\n' "$(masked_sha YataiDON)"
            if [ -n "${2:-}" ]; then mkdir -p "$(dirname "$2")"; cp YataiDON "$2"; fi
            if command -v size >/dev/null 2>&1; then
                echo "# sections (size -A)"
                size -A YataiDON | LC_ALL=C awk 'NF == 3 && $1 ~ /^\./ { print $1, $2 }'
            fi
            if command -v nm >/dev/null 2>&1; then
                printf '# nm --defined-only (sorted) sha256: '
                nm --defined-only YataiDON 2>/dev/null | LC_ALL=C awk '{ print $NF, $(NF-1) }' | LC_ALL=C sort | sha256sum | cut -d' ' -f1
            fi
        else
            echo "missing ./YataiDON"
        fi
        echo "# skin checksum files"
        for f in Skins/*/checksums.sha256; do [ -f "$f" ] && sha256sum "$f"; done
    } > "$1"
}

save_artifacts() { # base t0
    [ -f build/.ninja_log ] && cp build/.ninja_log "$1.ninja_log"
    fetch_times "$2" > "$1-fetch.tsv"
}

do_cold() {
    local n base
    n=$(next_run "$label" "$backend" cold)
    base="$LOGS/$label-$backend-cold-$n"
    echo "bench: cold run $n ($label, $backend): deleting build/ .cmake-deps/ ./YataiDON, empty ccache at $CC_DIR"
    rm -rf build .cmake-deps YataiDON
    fresh_ccache
    local args=(./build_release.sh); [ "$backend" = bgfx ] && args+=(--bgfx)
    SPLIT_STOP=$split run_script "$base.log" "${args[@]}"
    if [ "$split" = 1 ]; then
        grep -q -- '-- Build files have been written to' "$base.log" || { record "$label" "$backend" cold "$n" 0 0 0 0 0 "$RC" "configure failed"; return 1; }
        local cfg; cfg=$(phases "$base.log" "$T0" "$T1" | cut -d' ' -f1)
        fetch_times "$T0" > "$base-fetch.tsv"
        printf '%s %s %s %s %s\n' "$label" "$backend" "$n" "$cfg" "$T0" > "$STATE"
        echo "bench: configure done in ${cfg}s; run 'tools/bench-build.sh resume' for compile + post-steps"
        return 0
    fi
    read -r cfg cmp post ck edges <<< "$(phases "$base.log" "$T0" "$T1")"
    save_artifacts "$base" "$T0"
    fingerprint "$OUT/fingerprint-$label-$backend-cold-$n.txt" "$OUT/bin/$label-$backend-cold-$n"
    record "$label" "$backend" cold "$n" "$cfg" "$cmp" "$post" "$ck" "$edges" "$RC"
    [ "$RC" = 0 ]
}

# With BENCH_BUDGET set, a resume that runs out of time is stopped, its compile time is banked in
# the state file and the next `resume` continues. Jobs in flight at the stop are redone, so such
# runs over-count by up to one job per slot (noted in runs.tsv).
do_resume() {
    [ -f "$STATE" ] || die "no split cold run to resume"
    local l b n cfg t0 banked segs
    read -r l b n cfg t0 banked segs < "$STATE"
    banked="${banked:-0}"; segs="${segs:-0}"; segs=$((segs + 1))
    local base="$LOGS/$l-$b-cold-$n" seglog
    seglog="$base-resume-$segs.log"
    run_script "$seglog" ./build_re.sh
    cat "$seglog" >> "$base.log"
    if ! grep -q '__BENCH_RC=' "$seglog"; then
        banked=$(LC_ALL=C awk -v a="$banked" -v t0="$T0" -v t1="$T1" 'BEGIN { printf "%.1f", a + t1 - t0 }')
        printf '%s %s %s %s %s %s %s\n' "$l" "$b" "$n" "$cfg" "$t0" "$banked" "$segs" > "$STATE"
        echo "bench: compile stopped after ${banked}s in total; run 'tools/bench-build.sh resume' again"
        return 3
    fi
    read -r _ cmp post ck edges <<< "$(phases "$seglog" "$T0" "$T1")"
    cmp=$(LC_ALL=C awk -v a="$banked" -v c="$cmp" 'BEGIN { printf "%.1f", a + c }')
    [ -f build/.ninja_log ] && cp build/.ninja_log "$base.ninja_log"
    fingerprint "$OUT/fingerprint-$l-$b-cold-$n.txt" "$OUT/bin/$l-$b-cold-$n"
    rm -f "$STATE"
    local note="split"; [ "$segs" -gt 1 ] && note="split, compile in $segs segments (restarted jobs counted twice)"
    record "$l" "$b" cold "$n" "$cfg" "$cmp" "$post" "$ck" "$edges" "$RC" "$note"
    [ "$RC" = 0 ]
}

do_warm() {
    [ -f YataiDON ] || die "no ./YataiDON; run a cold build first"
    local n base; n=$(next_run "$label" "$backend" warm); base="$LOGS/$label-$backend-warm-$n"
    local args=(./build_release.sh); [ "$backend" = bgfx ] && args+=(--bgfx)
    # BENCH_ARGS: extra build_release.sh flags for this warm run (e.g. --clean)
    # shellcheck disable=SC2206
    [ -n "${BENCH_ARGS:-}" ] && args+=($BENCH_ARGS)
    run_script "$base.log" "${args[@]}"
    read -r cfg cmp post ck edges <<< "$(phases "$base.log" "$T0" "$T1")"
    save_artifacts "$base" "$T0"
    record "$label" "$backend" warm "$n" "$cfg" "$cmp" "$post" "$ck" "$edges" "$RC" "${BENCH_ARGS:-}"
    [ "$RC" = 0 ]
}

do_incr() {
    [ -f build/build.ninja ] || die "no build/; run a cold build first"
    local n base; n=$(next_run "$label" "$backend" incr); base="$LOGS/$label-$backend-incr-$n"
    touch "$INCR_FILE"
    run_script "$base.log" ./build_re.sh
    read -r cfg cmp post ck edges <<< "$(phases "$base.log" "$T0" "$T1")"
    record "$label" "$backend" incr "$n" "$cfg" "$cmp" "$post" "$ck" "$edges" "$RC" "touched $INCR_FILE"
    [ "$RC" = 0 ]
}

first_cold() { # label backend -> number of the first successful cold run
    awk -F'\t' -v l="$1" -v b="$2" '$1==l && $2==b && $3=="cold" && $11==0 { print $4; exit }' "$RUNS"
}

# median of the numbers on stdin
median() { LC_ALL=C sort -g | LC_ALL=C awk '{ v[NR] = $1 } END { if (!NR) { print "-"; exit } if (NR % 2) print v[(NR + 1) / 2]; else printf "%.1f\n", (v[NR / 2] + v[NR / 2 + 1]) / 2 }'; }
col() { # label backend kind column-number -> values of successful runs
    awk -F'\t' -v l="$1" -v b="$2" -v k="$3" -v c="$4" '$1==l && $2==b && $3==k && $11==0 { print $c }' "$RUNS"
}

# slowest edges of a .ninja_log: "seconds<TAB>output"
slowest() {
    LC_ALL=C awk -F'\t' '!/^#/ { k = $1 FS $2 FS $5; if (!(k in seen)) { seen[k] = 1; printf "%.1f\t%s\n", ($2 - $1) / 1000, $4 } }' "$1" |
        LC_ALL=C sort -t$'\t' -k1,1gr | head -"${2:-10}"
}
# edge time summed per dependency / target
per_target() {
    LC_ALL=C awk -F'\t' '!/^#/ {
            k = $1 FS $2 FS $5; if (k in seen) next; seen[k] = 1
            p = $4; t = "other"
            if (match(p, /(\.cmake-deps|_deps)\/[^\/]+-build\//)) {
                t = substr(p, RSTART, RLENGTH); sub(/^(\.cmake-deps|_deps)\//, "", t); sub(/-build\/$/, "", t)
                if (match(p, /CMakeFiles\/[^\/]+\.dir\//)) { s = substr(p, RSTART + 11, RLENGTH - 16); if (s != t) t = t ":" s }
            } else if (match(p, /CMakeFiles\/[^\/]+\.dir\//)) {
                t = substr(p, RSTART + 11, RLENGTH - 16)
            } else if (p ~ /bin\/YataiDON(\.exe)?$/) { t = "YataiDON (link)" }
            else if (p ~ /generated\/shaders\//) { t = "bgfx shaders" }
            sum[t] += ($2 - $1) / 1000; cnt[t]++
        }
        END { for (t in sum) printf "%.1f\t%d\t%s\n", sum[t], cnt[t], t }' "$1" | LC_ALL=C sort -t$'\t' -k1,1gr
}

do_report() {
    local md="$OUT/$label-$backend.md" k
    {
        echo "# Build benchmark: $label ($backend)"
        echo
        echo "- Host: $(uname -sr), $(getconf _NPROCESSORS_ONLN) logical cores, JOBS=${JOBS:-script default}"
        echo "- $(cmake --version | head -1), ninja $(ninja --version 2>/dev/null), $(${CC:-cc} --version 2>/dev/null | head -1), $(ccache --version 2>/dev/null | head -1)"
        echo "- Generated $(date '+%Y-%m-%d %H:%M') by tools/bench-build.sh"
        echo
        echo "## Medians (seconds; successful runs only)"
        echo
        echo "| run | n | configure+fetch | compile/link | post-steps | (of which checksums) | total | edges |"
        echo "|---|---|---|---|---|---|---|---|"
        for k in cold warm incr; do
            local cnt; cnt=$(col "$label" "$backend" "$k" 9 | wc -l | tr -d ' ')
            [ "$cnt" = 0 ] && continue
            echo "| $k | $cnt | $(col "$label" "$backend" "$k" 5 | median) | $(col "$label" "$backend" "$k" 6 | median) | $(col "$label" "$backend" "$k" 7 | median) | $(col "$label" "$backend" "$k" 8 | median) | $(col "$label" "$backend" "$k" 9 | median) | $(col "$label" "$backend" "$k" 10 | median) |"
        done
        echo
        echo "## All runs"
        echo
        echo "| kind | # | configure | compile | post | checksums | total | edges | rc | ccache | when | note |"
        echo "|---|---|---|---|---|---|---|---|---|---|---|---|"
        awk -F'\t' -v l="$label" -v b="$backend" '$1==l && $2==b { printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n", $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14 }' "$RUNS"
        local first; first=$(first_cold "$label" "$backend")
        local nl="$LOGS/$label-$backend-cold-$first.ninja_log"
        if [ -f "$nl" ]; then
            echo
            echo "## Top 10 slowest edges (cold run $first)"
            echo
            echo "| s | output |"; echo "|---|---|"
            slowest "$nl" 10 | awk -F'\t' '{ printf "| %s | `%s` |\n", $1, $2 }'
            echo
            echo "## Compile time per target (cold run $first, summed over edges; wall time is lower with -j)"
            echo
            echo "| CPU s | edges | target |"; echo "|---|---|---|"
            per_target "$nl" | head -40 | awk -F'\t' '{ printf "| %s | %s | %s |\n", $1, $2, $3 }'
        fi
        local ft="$LOGS/$label-$backend-cold-$first-fetch.tsv"
        if [ -f "$ft" ]; then
            echo
            echo "## Dependency population (cold run $first)"
            echo
            echo "start = seconds after the script started; download = clone/download step; populate = whole"
            echo "FetchContent population incl. sub-build and patch; size = source tree on disk incl. .git."
            echo
            echo "| dependency | start | download | populate | size MB |"; echo "|---|---|---|---|---|"
            tail -n +2 "$ft" | awk -F'\t' '{ printf "| %s | %s | %s | %s | %s |\n", $1, $2, $3, $4, $5 }'
            tail -n +2 "$ft" | LC_ALL=C awk -F'\t' '{ d += $3; p += $4 } END { printf "\nSum: download %.1f s, populate %.1f s.\n", d, p }'
        fi
    } > "$md"
    echo "bench: wrote $md"
}

do_compare() {
    local before="${positional[0]:-}" after="${positional[1]:-}"
    [ -n "$before" ] && [ -n "$after" ] || die "usage: compare BEFORE AFTER [--bgfx]"
    local md="$OUT/compare-$before-$after-$backend.md" k c
    {
        echo "# $before vs $after ($backend), medians in seconds"
        echo
        echo "| run | phase | $before | $after | change |"
        echo "|---|---|---|---|---|"
        for k in cold warm incr; do
            for c in 5:configure+fetch 6:compile/link 7:post-steps 9:total; do
                local b a
                b=$(col "$before" "$backend" "$k" "${c%%:*}" | median)
                a=$(col "$after" "$backend" "$k" "${c%%:*}" | median)
                [ "$b" = - ] && [ "$a" = - ] && continue
                echo "| $k | ${c#*:} | $b | $a | $(LC_ALL=C awk -v b="$b" -v a="$a" 'BEGIN { if (b + 0 > 0 && a != "-") printf "%+.0f%%", (a - b) * 100 / b; else print "-" }') |"
            done
        done
        local nb="$LOGS/$before-$backend-cold-$(first_cold "$before" "$backend").ninja_log"
        local na="$LOGS/$after-$backend-cold-$(first_cold "$after" "$backend").ninja_log"
        if [ -f "$nb" ] && [ -f "$na" ]; then
            echo
            echo "## Top 10 slowest edges, first successful cold run of each"
            echo
            echo "| # | $before s | output | $after s | output |"; echo "|---|---|---|---|---|"
            paste <(slowest "$nb" 10) <(slowest "$na" 10) | awk -F'\t' '{ printf "| %d | %s | `%s` | %s | `%s` |\n", NR, $1, $2, $3, $4 }'
        fi
    } > "$md"
    echo "bench: wrote $md"
}

case "$cmd" in
    cold) do_cold ;;
    resume) do_resume ;;
    warm) do_warm ;;
    incr) do_incr ;;
    report) do_report ;;
    compare) do_compare ;;
    masked) for f in "${positional[@]}"; do printf '%s  %s\n' "$(masked_sha "$f")" "$f"; done ;;
    fingerprint) [ -n "${positional[0]:-}" ] || die "usage: fingerprint NAME"
        fingerprint "$OUT/fingerprint-${positional[0]}.txt" "$OUT/bin/${positional[0]}"; cat "$OUT/fingerprint-${positional[0]}.txt" | head -3 ;;
    cleanup) [ -f "$CC_DIR/.yataidon-bench" ] && rm -rf "$CC_DIR"; echo "bench: removed $CC_DIR" ;;
    all)
        do_cold && do_cold && do_warm && do_warm && do_warm && do_incr && do_incr && do_incr
        rc=$?
        do_report
        exit $rc ;;
    *) sed -n '2,24p' "$0"; exit 2 ;;
esac
