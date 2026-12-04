#!/bin/ash
# HMN diagnostics retention only. Never remove provider configs or production slot state.
set -eu
umask 077
BASE="${HMN_BASE:-/root/hmn}"
STATE_HELPER="${STATE_HELPER:-/usr/local/lib/router-egress-recovery-state.sh}"
MAX_TEST_ENTRIES=12000
MAX_NETWORK_BACKUPS=1024
# Keep the former find -mtime +14/+7 semantics (whole days), plus count limits.
TEST_AGE=1296000
BACKUP_AGE=691200
PRESSURE_MIN_AGE=86400
MODE="${1:---apply}"
case "$MODE" in --apply|--plan) ;; *) exit 64;; esac
[ "$#" -le 1 ] || exit 64
case "$BASE" in /*) ;; *) exit 64;; esac
[ -d "$BASE" ] && [ ! -L "$BASE" ] && [ "$(readlink -f "$BASE")" = "$BASE" ] || exit 64
[ -r "$STATE_HELPER" ] || exit 64
for sub in test-runs backups runs cache; do
    [ ! -L "$BASE/$sub" ] || { echo RESULT=STOP_HMN_RETENTION_SYMLINK; exit 64; }
    [ ! -e "$BASE/$sub" ] || [ -d "$BASE/$sub" ] || exit 64
done
. "$STATE_HELPER"
WORK="$(mktemp -d /tmp/hmn-retention.XXXXXX)"
DAILY=""; COORD=""; TEST=""; RANK=""
finish() {
    rc=$?
    trap - EXIT HUP INT TERM
    for token in "$RANK" "$TEST" "$COORD" "$DAILY"; do
        [ -z "$token" ] || reg_lock_release "$token" >/dev/null 2>&1 || rc=1
    done
    rm -rf "$WORK"
    exit "$rc"
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
# Respect existing acquisition order. Never wait on an active repair or optimizer.
# Full refresh owns the coordinator over test -> rank; daily owns daily-quality.
DAILY="$(reg_lock_acquire daily-quality.lock hmn-retention 2>/dev/null || true)"
[ -n "$DAILY" ] || { echo RESULT=DEFER_HMN_RETENTION_DAILY_BUSY; exit 75; }
COORD="$(reg_lock_acquire recovery-coordinator.lock hmn-retention 2>/dev/null || true)"
[ -n "$COORD" ] || { echo RESULT=DEFER_HMN_RETENTION_COORDINATOR_BUSY; exit 75; }
if reg_lock_is_live full-pool-refresh.lock; then echo RESULT=DEFER_HMN_RETENTION_REFRESH_BUSY; exit 75; fi
TEST="$(reg_lock_acquire provider-quality-test.lock hmn-retention 2>/dev/null || true)"
[ -n "$TEST" ] || { echo RESULT=DEFER_HMN_RETENTION_TEST_BUSY; exit 75; }
RANK="$(reg_lock_acquire provider-rank.lock hmn-retention 2>/dev/null || true)"
[ -n "$RANK" ] || { echo RESULT=DEFER_HMN_RETENTION_RANK_BUSY; exit 75; }
NOW="$(date +%s)"
TAB="$(printf '\t')"
valid_uint() { case "$1" in ''|*[!0-9]*) return 1;; *) return 0;; esac; }
# Only known writer names are eligible. No recursive glob follows a symlink.
is_test_name() { printf '%s\n' "$1" | grep -Eq '^[0-9]{8}-[0-9]{6}-[0-9]+$'; }
is_run_name() { printf '%s\n' "$1" | grep -Eq '^[0-9]{8}-[0-9]{6}$'; }
is_backup_name() { printf '%s\n' "$1" | grep -Eq '^network-before-vpn_test-[0-9]{8}-[0-9]{6}$'; }
count_entries() { find "$1" -xdev -print > "$WORK/entries" || return 1; wc -l < "$WORK/entries" | tr -d ' '; }
remove_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] || return 1
    # These are regular HMN diagnostic directories on the same filesystem.
    [ "$(stat -c %d "$1")" = "$(stat -c %d "$BASE")" ] || return 1
    [ "$MODE" = --plan ] || rm -rf -- "$1"
}
remove_file() { [ -f "$1" ] && [ ! -L "$1" ] || return 1; [ "$MODE" = --plan ] || rm -f -- "$1"; }
# Preserve both the newest result(s) used by implicit rank/full-refresh selection
# and the last result explicitly published by daily quality. Preserve any test
# whose PID is still alive (including between per-candidate locks).
last_result=""
if [ -r "$REG_STATE_DIR/daily-quality/last.kv" ]; then
    last_result="$(sed -n 's/^last_results=//p' "$REG_STATE_DIR/daily-quality/last.kv" | tail -n 1)"
fi
: > "$WORK/test"
test_total=0; unknown_test_entries=0
for d in "$BASE"/test-runs/*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    name="${d##*/}"
    n="$(count_entries "$d")"; valid_uint "$n" || exit 1
    test_total=$((test_total+n))
    if ! is_test_name "$name"; then unknown_test_entries=$((unknown_test_entries+n)); continue; fi
    m="$(stat -c %Y "$d")"; valid_uint "$m" || exit 1
    r=0
    if [ -f "$d/results.tsv" ] && [ ! -L "$d/results.tsv" ]; then
        r="$(stat -c %Y "$d/results.tsv")"; valid_uint "$r" || exit 1
    fi
    printf '%s\t%s\t%s\t%s\n' "$m" "$r" "$n" "$name" >> "$WORK/test"
done
sort -k1,1n -k4,4 "$WORK/test" > "$WORK/test.sorted"
awk -F '\t' '$2>0' "$WORK/test" | sort -k2,2nr -k4,4r | head -n 2 | cut -f4 > "$WORK/keep"
# Print aggregate values only. Filenames/configs are not published as evidence.
echo "TEST_ENTRIES_BEFORE=$test_total"
echo "TEST_UNKNOWN_ENTRIES=$unknown_test_entries"
removed_test=0; removed_runs=0; removed_backups=0; removed_cache=0
while IFS="$TAB" read -r m r n name; do
    [ -n "$name" ] || continue
    d="$BASE/test-runs/$name"
    [ "$last_result" != "$d/results.tsv" ] || continue
    grep -Fqx "$name" "$WORK/keep" && continue
    pid="${name##*-}"
    # kill -0 is conservative even if a PID has been recycled.
    [ "$pid" -gt 0 ] || continue
    kill -0 "$pid" 2>/dev/null && continue
    age=$((NOW-m)); [ "$age" -ge "$PRESSURE_MIN_AGE" ] || continue
    if [ "$age" -ge "$TEST_AGE" ] || [ "$test_total" -gt "$MAX_TEST_ENTRIES" ]; then
        remove_dir "$d"
        test_total=$((test_total-n)); removed_test=$((removed_test+n))
    fi
done < "$WORK/test.sorted"
: > "$WORK/backup"
for f in "$BASE"/backups/network-before-vpn_test-*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    name="${f##*/}"; is_backup_name "$name" || continue
    m="$(stat -c %Y "$f")"; valid_uint "$m" || exit 1
    printf '%s\t%s\n' "$m" "$name" >> "$WORK/backup"
done
sort -k1,1n -k2,2 "$WORK/backup" > "$WORK/backup.sorted"
backup_total="$(wc -l < "$WORK/backup.sorted" | tr -d ' ')"; valid_uint "$backup_total" || exit 1
echo "NETWORK_BACKUPS_BEFORE=$backup_total"
while IFS="$TAB" read -r m name; do
    [ -n "$name" ] || continue
    age=$((NOW-m)); [ "$age" -ge "$PRESSURE_MIN_AGE" ] || continue
    if [ "$age" -ge "$BACKUP_AGE" ] || [ "$backup_total" -gt "$MAX_NETWORK_BACKUPS" ]; then
        remove_file "$BASE/backups/$name"
        backup_total=$((backup_total-1)); removed_backups=$((removed_backups+1))
    fi
done < "$WORK/backup.sorted"
# The two remaining former retention rules. Keep only the known provider-run
# directories; never follow links or touch the current ranked generation.
for d in "$BASE"/runs/*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    is_run_name "${d##*/}" || continue
    m="$(stat -c %Y "$d")"; valid_uint "$m" || exit 1
    [ $((NOW-m)) -ge "$TEST_AGE" ] || continue
    remove_dir "$d"; removed_runs=$((removed_runs+1))
done
if [ -d "$BASE/cache" ]; then
    find "$BASE/cache" -xdev -type f -name '*.before-*' -mtime +14 -print > "$WORK/cache"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        # No symlink traversal by find. Keep current and historical rank generations intact.
        case "$f" in "$BASE"/cache/ranked-awg1-generation-*/*) continue;; esac
        remove_file "$f"; removed_cache=$((removed_cache+1))
    done < "$WORK/cache"
fi
echo "TEST_ENTRIES_REMOVED=$removed_test"
echo "TEST_ENTRIES_AFTER=$test_total"
echo "NETWORK_BACKUPS_REMOVED=$removed_backups"
echo "NETWORK_BACKUPS_AFTER=$backup_total"
echo "PROVIDER_RUNS_REMOVED=$removed_runs"
echo "CACHE_BACKUPS_REMOVED=$removed_cache"
if [ "$test_total" -gt "$MAX_TEST_ENTRIES" ] || [ "$backup_total" -gt "$MAX_NETWORK_BACKUPS" ]; then
    echo RETENTION_LIMIT_DEFERRED_PROTECTED_ENTRIES=true
fi
if [ "$MODE" = --plan ]; then echo RESULT=PASS_HMN_RETENTION_PLAN; else echo RESULT=PASS_HMN_RETENTION_APPLY; fi
