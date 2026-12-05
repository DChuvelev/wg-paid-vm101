#!/bin/sh
set -u
umask 077
export PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'

SCHEMA='router-wgpay-exit-catalog-v2'
ACK_SCHEMA='router-wgpay-exit-catalog-ack-v1'
STATE_SCHEMA='router-wgpay-exit-catalog-publisher-state-v1'
SLOTS_FILE="${ROUTER_EXIT_CATALOG_SLOTS_FILE:-/etc/router-egress-slots.d/slots.conf}"
POOL_FILE="${ROUTER_EXIT_CATALOG_POOL_FILE:-/root/hmn/cache/working-awg1-latest.tsv}"
HMN_BASE="${ROUTER_EXIT_CATALOG_HMN_BASE:-/root/hmn}"
BINDINGS_FILE="${ROUTER_EXIT_CATALOG_BINDINGS_FILE:-/etc/router-egress-recovery/exit-catalog-bindings.tsv}"
BINDINGS_HEADER="$(printf 'selector\tidentity_sha256\tdisplay_name')"
POOL_HEADER="$(printf 'id\tcountry\tname\twg_ip\twg_port\tendpoint\tendpoint_match\taddress\tconfig_file')"
GEN_CONFIG="${ROUTER_EXIT_CATALOG_GENERATION_CONFIG:-/etc/router-egress-generation.conf}"
TRANSPORT="${ROUTER_EXIT_CATALOG_TRANSPORT:-/usr/local/sbin/router-wgpay-exit-catalog-transport.sh}"
UCI_BIN="${ROUTER_EXIT_CATALOG_UCI_BIN:-uci}"
STATE_DIR="${ROUTER_EXIT_CATALOG_PUBLISH_STATE_DIR:-/var/lib/router-wgpay-exit-catalog-publisher}"
STATE_FILE="${ROUTER_EXIT_CATALOG_PUBLISH_STATE_FILE:-${STATE_DIR}/state.kv}"
LOCK_FILE="${ROUTER_EXIT_CATALOG_PUBLISH_LOCK_FILE:-/var/run/router-wgpay-exit-catalog-publisher.lock}"
REPUBLISH_SEC="${ROUTER_EXIT_CATALOG_REPUBLISH_SEC:-300}"
MAX_ACK_BYTES="${ROUTER_EXIT_CATALOG_MAX_ACK_BYTES:-2048}"
NOW="${ROUTER_EXIT_CATALOG_NOW_EPOCH:-$(date +%s)}"
VM101_CONF="${ROUTER_EXIT_CATALOG_VM101_CONF:-/etc/router-egress-vm101.conf}"
RUNTIME_LIB="${ROUTER_EXIT_CATALOG_RUNTIME_LIB:-/usr/local/lib/router-egress-vm101-runtime.sh}"
MODE="${1:---run-once}"

kv_get() {
    key="$1"; file="$2"
    [ -f "$file" ] || return 0
    awk -F= -v key="$key" '$1==key {print substr($0,index($0,"=")+1)}' "$file" | tail -n 1
}
fail() {
    reason="$1"; rc="${2:-70}"
    echo "RESULT=STOP_EXIT_CATALOG_PUBLISH"
    echo "REASON=$reason"
    exit "$rc"
}
case "$MODE" in --build|--run-once|--publish-now|--status) ;; *) echo "Usage: $0 --build|--run-once|--publish-now|--status" >&2; exit 64;; esac
case "$NOW:$REPUBLISH_SEC:$MAX_ACK_BYTES" in *[!0-9:]*|:*|*:) fail numeric_config_invalid 64;; esac
[ "$REPUBLISH_SEC" -ge 30 ] && [ "$REPUBLISH_SEC" -le 3600 ] || fail republish_range_invalid 64
[ "$MAX_ACK_BYTES" -ge 256 ] && [ "$MAX_ACK_BYTES" -le 8192 ] || fail ack_limit_range_invalid 64
if [ "$MODE" = --status ]; then
    if [ -r "$STATE_FILE" ]; then cat "$STATE_FILE"; else printf '%s\n' "schema=$STATE_SCHEMA" 'result=EMPTY' 'reason=no_publish_state'; fi
    exit 0
fi
for f in "$SLOTS_FILE" "$GEN_CONFIG" "$RUNTIME_LIB"; do [ -r "$f" ] || fail required_input_missing 70; done
[ -x "$TRANSPORT" ] || [ "$MODE" = --build ] || fail transport_missing 70
command -v "$UCI_BIN" >/dev/null 2>&1 || fail uci_missing 70

TMP="${TMPDIR:-/tmp}/router-wgpay-exit-catalog-publish.$$"
rm -rf "$TMP"; mkdir -p "$TMP" || fail tmp_create_failed 70
cleanup() { rc="$?"; trap - EXIT HUP INT TERM; rm -rf "$TMP"; exit "$rc"; }
trap cleanup EXIT HUP INT TERM
SLOTS="$TMP/slots.tsv"; RAW="$TMP/raw.tsv"; LABELS="$TMP/labels.kv"; BODY="$TMP/body.kv"; PAYLOAD="$TMP/payload.kv"; ACK="$TMP/ack.kv"; ERR="$TMP/transport.err"

if [ "$MODE" != --build ]; then
    mkdir -p "$STATE_DIR" "$(dirname "$LOCK_FILE")" || fail state_dir_create_failed 70
    chmod 700 "$STATE_DIR" 2>/dev/null || true
    exec 9>"$LOCK_FILE"
    flock -n 9 || { echo RESULT=NOOP_EXIT_CATALOG_PUBLISH_LOCKED; exit 75; }
fi

awk '
BEGIN { n=0 }
/^[[:space:]]*($|#)/ { next }
NF != 11 { exit 41 }
{
    if ($11 != "1") exit 42
    if ($5 !~ /^cs[1-5]$/) exit 43
    s=substr($5,3)+0
    if (seen[s]++) exit 44
    printf "%s\t%s\t%d\n", $1, $2, s
    n++
}
END { if (n != 5) exit 45; for (i=1;i<=5;i++) if (!seen[i]) exit 46 }
' "$SLOTS_FILE" > "$SLOTS" || fail slots_contract_invalid 65

. "$GEN_CONFIG"
ACTIVE="$(readlink -f "$GENERATION_ACTIVE_LINK" 2>/dev/null || true)"
[ -n "$ACTIVE" ] && [ -d "$ACTIVE" ] || fail active_generation_missing 65
SOURCE_GENERATION="$(basename "$ACTIVE")"
printf '%s' "$SOURCE_GENERATION" | grep -Eq '^[A-Za-z0-9_.:-]{1,128}$' || fail active_generation_invalid 65

# Label provenance: exactly the configuration used by the active slot, not the
# most recently downloaded candidate list. Keep only the five current bindings.
# The private persisted identity hashes contain no private/preshared keys.
. "$RUNTIME_LIB"
uci_get() { "$UCI_BIN" -q get "$1" 2>/dev/null; }
valid_peer() { printf '%s\n' "$1" | grep -Eq '^[A-Za-z0-9+/]{43}=$'; }
identity() { printf '%s\n%s\n' "$1" "$2" | sha256sum | awk '{print $1}'; }
config_value() {
    awk -v key="$2" '
        /^[[:space:]]*\[/ { peer=($0 ~ /^[[:space:]]*\[Peer\][[:space:]\r]*$/) }
        peer && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
            v=$0; sub(/^[^=]*=[[:space:]]*/,"",v); sub(/[[:space:]\r]*$/,"",v); count++
        } END { if(count==1 && v!="") print v; else exit 1 }' "$1"
}
valid_display() {
    [ "${#1}" -ge 1 ] && [ "${#1}" -le 92 ] || return 1
    printf '%s\n' "$1" | grep -Eq "^[A-Za-z0-9][A-Za-z0-9 .,'&()/_-]*$" || return 1
    case "$1" in *,\ *) return 0;; *) return 1;; esac
}
# The cache is data, never shell code. A malformed cache cannot supply labels.
OLD_BINDINGS="$TMP/old-bindings.tsv"; NEW_BINDINGS="$TMP/new-bindings.tsv"
printf '%s\n' "$BINDINGS_HEADER" > "$OLD_BINDINGS"
if [ -f "$BINDINGS_FILE" ] && [ ! -L "$BINDINGS_FILE" ] && [ "$(wc -c < "$BINDINGS_FILE")" -le 2048 ]; then
    if [ "$(head -n1 "$BINDINGS_FILE")" = "$BINDINGS_HEADER" ] &&
       awk -F '\t' 'NR>1 {if(NF!=3 || $1 !~ /^[1-5]$/ || seen[$1]++ || length($2)!=64 || $2 !~ /^[0-9a-f]+$/ || length($3)>92 || length($3)<1)bad=1} END{exit (bad || NR<1 || NR>6)}' "$BINDINGS_FILE"; then
        cp "$BINDINGS_FILE" "$OLD_BINDINGS" || fail bindings_read_failed 70
    fi
fi
printf '%s\n' "$BINDINGS_HEADER" > "$NEW_BINDINGS"
# All accesses to generation provenance are read-only and use exact paths.
# Resolve names only from the actual original configuration, with peer+endpoint proof.
source_display() (
    i="$1" ep="$2" key="$3" source="$4"
    [ -n "$source" ] || exit 1
    src="$(readlink -f "$source" 2>/dev/null)" || exit 1
    [ -f "$src" ] || exit 1
    [ "$(config_value "$src" Endpoint)" = "$ep" ] || exit 1
    [ "$(config_value "$src" PublicKey)" = "$key" ] || exit 1
    case "$src" in
        "$HMN_BASE"/configs/awg1/*/*.conf) original="$src";;
        "$ACTIVE"/configs/egress[1-5].conf)
            rel=${src#"$ACTIVE/"}
            [ "$(head -n1 "$ACTIVE/candidates.tsv" 2>/dev/null)" = "$(printf 'slot\tiface\ttable\tendpoint\tconfig_path\tconfig_sha256\ttested_at_epoch\ttest_result\tsource_rank')" ] || exit 1
            [ "$(head -n1 "$ACTIVE/source-pool.tsv" 2>/dev/null)" = "$(printf 'rank\tavg_ms\tfile\tendpoint\tloss\tconfig_path')" ] || exit 1
            rank=$(awk -F '\t' -v i="$i" -v ep="$ep" -v rel="$rel" 'NR>1 && NF==9 && $2==i && $4==ep && $5==rel {c++;v=$9} END{if(c==1)print v;else exit 1}' "$ACTIVE/candidates.tsv") || exit 1
            original=$(awk -F '\t' -v r="$rank" -v ep="$ep" 'NR>1 && NF==6 && $1==r && $4==ep {c++;v=$6} END{if(c==1)print v;else exit 1}' "$ACTIVE/source-pool.tsv") || exit 1
            case "$original" in "$HMN_BASE"/configs/awg1/*/*.conf) ;; *) exit 1;; esac
            [ -f "$original" ] && [ "$(readlink -f "$original")" = "$original" ] || exit 1
            [ "$(sha256sum "$original" | awk '{print $1}')" = "$(sha256sum "$src" | awk '{print $1}')" ] || exit 1
            ;;
        *) exit 1;;
    esac
    dir=$(dirname "$original"); stamp=$(basename "$dir")
    printf '%s\n' "$stamp" | grep -Eq '^[0-9]{8}-[0-9]{6}$' || exit 1
    [ "$dir" = "$HMN_BASE/configs/awg1/$stamp" ] || exit 1
    # New downloads retain a catalog alongside their configurations. Older
    # downloads can still be resolved against their own run (never latest).
    pool="$dir/provider-catalog.tsv"
    if [ ! -f "$pool" ]; then pool="$HMN_BASE/runs/$stamp/working-awg1.tsv"; fi
    [ -r "$pool" ] && [ "$(head -n1 "$pool")" = "$POOL_HEADER" ] || exit 1
    name=$(awk -F '\t' -v ep="$ep" -v cfg="$original" 'NR>1 && NF==9 && $6==ep && $9==cfg {c++; if($7=="yes" && $4 ":" $5==ep)v=$3} END{if(c==1 && v!="")print v;else exit 1}' "$pool") || exit 1
    display=$(printf '%s\n' "$name" | sed 's/[[:space:]][A-Z][0-9][0-9]*$//')
    valid_display "$display" || exit 1
    printf '%s\n' "$display"
)
# Verify peer AND endpoint from one runtime read. A down or changing peer
# makes the detail unavailable, but does not invalidate other selectors.
runtime_identity() (
    line="$(vm101_runtime_peer_line "$1" 2>/dev/null)" || exit 1
    rk="$(printf '%s\n' "$line" | cut -f1)"; re="$(printf '%s\n' "$line" | cut -f3)"
    valid_peer "$rk" || exit 1
    [ -n "$re" ] && [ "$re" != '(none)' ] || exit 1
    identity "$re" "$rk"
)

# Capture configured peer, endpoint and source path. Recheck all three after
# probes; peer changes at the same endpoint must invalidate stale labels/IPs.
: > "$RAW"
UNKNOWN_SELECTORS=""; POOL_ABSENT=""; POOL_AMBIGUOUS=""; POOL_STATUS=unavailable
# One best-effort snapshot for diagnostics, never a dependency of publication.
if [ -r "$POOL_FILE" ] && [ "$(wc -c < "$POOL_FILE")" -le 1048576 ] && cp "$POOL_FILE" "$TMP/pool-snapshot.tsv" && cmp -s "$POOL_FILE" "$TMP/pool-snapshot.tsv" && [ "$(head -n1 "$TMP/pool-snapshot.tsv")" = "$POOL_HEADER" ]; then
    POOL_STATUS=available
fi
for selector in 1 2 3 4 5; do
    iface="$(awk -F '\t' -v s="$selector" '$3==s {print $2}' "$SLOTS")"
    case "$iface" in vpn[1-5]) ;; *) fail selector_interface_invalid 65;; esac
    endpoint="$(uci_get "network.${iface}.hmn_endpoint" || true)"
    [ -n "$endpoint" ] || fail live_endpoint_missing 75
    case "$endpoint" in *[!A-Za-z0-9.:_-]*) fail live_endpoint_invalid 65;; esac
    key="$(uci_get "network.@amneziawg_${iface}[0].public_key" || true)"
    valid_peer "$key" || fail configured_peer_invalid 75
    source="$(uci_get "network.${iface}.hmn_source_config" || true)"
    ident="$(identity "$endpoint" "$key")"
    display="$(awk -F '\t' -v h="$ident" 'NR>1 && $2==h {if(n && v!=$3)bad=1; v=$3;n++} END{if(n && !bad)print v;else exit 1}' "$OLD_BINDINGS")" || display=""
    cached=false
    if valid_display "$display"; then cached=true; else display="$(source_display "$iface" "$endpoint" "$key" "$source" || true)"; fi
    if valid_display "$display"; then
        if [ "$cached" = true ] || [ "$(runtime_identity "$iface" || true)" = "$ident" ]; then
            printf '%s\t%s\t%s\n' "$selector" "$ident" "$display" >> "$NEW_BINDINGS"
        else
            # Keep the previous slot binding during an incomplete replacement.
            awk -F '\t' -v s="$selector" 'NR>1 && $1==s' "$OLD_BINDINGS" >> "$NEW_BINDINGS"
        fi
    else
        # No guessing and no reuse of a different peer's location. Keep the
        # catalog and actual IP measurement available even without a label.
        display='Location unavailable'
        if [ "$(runtime_identity "$iface" || true)" != "$ident" ]; then
            awk -F '\t' -v s="$selector" 'NR>1 && $1==s' "$OLD_BINDINGS" >> "$NEW_BINDINGS"
        fi
        UNKNOWN_SELECTORS="${UNKNOWN_SELECTORS:+$UNKNOWN_SELECTORS,}$selector"
    fi
    # Candidate membership is informational ONLY, not an identity oracle.
    if [ "$POOL_STATUS" = available ]; then
        matches="$(awk -F '\t' -v ep="$endpoint" 'NR>1 && NF==9 && $6==ep {n++} END{print n+0}' "$TMP/pool-snapshot.tsv")"
        case "$matches" in 0) POOL_ABSENT="${POOL_ABSENT:+$POOL_ABSENT,}$selector";; 1) ;; *) POOL_AMBIGUOUS="${POOL_AMBIGUOUS:+$POOL_AMBIGUOUS,}$selector";; esac
    fi
    printf '%s\t%s\n' "$selector" "$display" >> "$RAW"
    printf '%s\n' "$endpoint" > "$TMP/endpoint.$selector"
    printf '%s\n' "$ident" > "$TMP/identity.$selector"
    printf '%s\n' "$source" > "$TMP/source.$selector"
done
snapshot_current() {
    [ "$(readlink -f "$GENERATION_ACTIVE_LINK" 2>/dev/null || true)" = "$ACTIVE" ] || return 1
    for sn in 1 2 3 4 5; do
        si="$(awk -F '\t' -v s="$sn" '$3==s {print $2}' "$SLOTS")"
        se="$(uci_get "network.${si}.hmn_endpoint" || true)"
        sk="$(uci_get "network.@amneziawg_${si}[0].public_key" || true)"
        ss="$(uci_get "network.${si}.hmn_source_config" || true)"
        [ "$(identity "$se" "$sk")" = "$(cat "$TMP/identity.$sn")" ] && [ "$ss" = "$(cat "$TMP/source.$sn")" ] || return 1
    done
    [ "$(readlink -f "$GENERATION_ACTIVE_LINK" 2>/dev/null || true)" = "$ACTIVE" ]
}
# Persistent metadata is a single bounded file, written atomically only on
# change. The existing publisher lock serializes writers. --build is read-only.
commit_bindings() {
    [ "$MODE" != --build ] || return 0
    if [ -f "$BINDINGS_FILE" ] && cmp -s "$NEW_BINDINGS" "$BINDINGS_FILE"; then return 0; fi
    [ ! -L "$BINDINGS_FILE" ] || return 1
    bd="$(dirname "$BINDINGS_FILE")"
    [ -d "$bd" ] || return 1
    bt="$(mktemp "$bd/.exit-catalog-bindings.XXXXXX")" || return 1
    if ! cp "$NEW_BINDINGS" "$bt" || ! chmod 600 "$bt" || ! mv -f "$bt" "$BINDINGS_FILE"; then rm -f "$bt"; return 1; fi
}

awk -F '\t' '
NR==FNR { count[$2]++; next }
{
    seen[$2]++
    label=$2
    if (count[$2] > 1) label=label " " seen[$2]
    if (length(label) > 96) exit 51
    printf "selector%d=%s\n", $1, label
}
' "$RAW" "$RAW" > "$LABELS" || fail duplicate_label_numbering_failed 65
[ "$(wc -l < "$LABELS" | tr -d ' ')" -eq 5 ] || fail label_count_invalid 65
for selector in 1 2 3 4 5; do grep -q "^selector${selector}=" "$LABELS" || fail selector_label_missing 65; done
if grep -Eq '[[:space:]][A-Z][0-9]+([[:space:]][0-9]+)?$' "$LABELS"; then fail technical_server_token_leaked 65; fi

# Keep the existing publisher lock, periodic gate and ACK mechanism.
# Including the schema forces the first v2 publication after upgrade.
FINGERPRINT="$( { printf 'schema=%s\nsource_generation=%s\n' "$SCHEMA" "$SOURCE_GENERATION"; cat "$LABELS"; for n in 1 2 3 4 5; do cat "$TMP/endpoint.$n" "$TMP/identity.$n"; done; printf 'pool_status=%s\npool_absent=%s\npool_ambiguous=%s\n' "$POOL_STATUS" "$POOL_ABSENT" "$POOL_AMBIGUOUS"; } | sha256sum | awk '{print $1}')"
if [ "$MODE" != --build ]; then
    LAST_FP="$(kv_get last_fingerprint "$STATE_FILE")"
    LAST_ACK_EPOCH="$(kv_get last_ack_epoch "$STATE_FILE")"
    case "$LAST_ACK_EPOCH" in ''|*[!0-9]*) LAST_ACK_EPOCH=0;; esac
    AGE=$((NOW - LAST_ACK_EPOCH)); [ "$AGE" -ge 0 ] || AGE="$REPUBLISH_SEC"
    if [ "$MODE" = --run-once ] && [ "$LAST_FP" = "$FINGERPRINT" ] && [ "$AGE" -lt "$REPUBLISH_SEC" ]; then
        snapshot_current || fail generation_changed_during_build 75
        commit_bindings || echo WARN_EXIT_CATALOG_BINDINGS_COMMIT_FAILED >&2
        echo RESULT=NOOP_EXIT_CATALOG_CURRENT
        echo SOURCE_GENERATION="$SOURCE_GENERATION"
        echo AGE_SEC="$AGE"
        exit 0
    fi
fi

# A missing or failed measurement must not invalidate the label catalog.
# Parallel bounded probes: no additional timer and no change to health/recovery.
probe_detail() (
    n="$1"; iface="$(awk -F '\t' -v s="$n" '$3==s {print $2}' "$SLOTS")"
    meta="$(cat "$TMP/endpoint.$n")"
    printf '%s\n' '-,-,0' > "$TMP/detail.$n"
    [ -r "$VM101_CONF" ] && [ -r "$RUNTIME_LIB" ] || exit 0
    . "$VM101_CONF"
    . "$RUNTIME_LIB"
    before="$meta"
    [ "$(runtime_identity "$iface" || true)" = "$(cat "$TMP/identity.$n")" ] || exit 0
    printf '%s\n' "$before" | awk -F: '
        function uint(s) { return s ~ /^(0|[1-9][0-9]*)$/ }
        NF==2 && uint($2) && length($2)<=5 && $2+0>=1 && $2+0<=65535 {
          if(split($1,a,".")!=4) exit 1
          for(i=1;i<=4;i++) if(!uint(a[i]) || length(a[i])>3 || a[i]+0>255) exit 1
          ok=1
        } END{exit !ok}' || exit 0
    printf '%s,-,0\n' "$before" > "$TMP/detail.$n"
    curl_bin="${CURL_BIN:-/usr/bin/curl}"
    connect_timeout="${HTTPS_HEALTH_CONNECT_TIMEOUT_SEC:-3}"
    max_time="${HTTPS_HEALTH_MAX_TIME_SEC:-6}"
    [ -x "$curl_bin" ] || exit 0
    case "$connect_timeout:$max_time" in *[!0-9:]*|:*|*:) exit 0;; esac
    [ "$connect_timeout" -ge 1 ] && [ "$connect_timeout" -le 6 ] && [ "$max_time" -ge 1 ] && [ "$max_time" -le 6 ] || exit 0
    rc=0
    out="$("$curl_bin" -4 --http1.1 --interface "$iface" \
      --connect-timeout "$connect_timeout" --max-time "$max_time" \
      --silent --show-error --output "$TMP/trace.$n" \
      --write-out '%{http_code},%{local_ip}' \
      'https://www.cloudflare.com/cdn-cgi/trace' 2>"$TMP/error.$n" </dev/null)" || rc=$?
    observed="${ROUTER_EXIT_CATALOG_NOW_EPOCH:-$(date +%s)}"
    if [ "$(runtime_identity "$iface" || true)" != "$(cat "$TMP/identity.$n")" ]; then
        printf '%s\n' '-,-,0' > "$TMP/detail.$n"
        exit 0
    fi
    [ "$rc" = 0 ] && [ "${out%%,*}" = 200 ] && [ -f "$TMP/trace.$n" ] || exit 0
    pub="$(awk -F= '$1=="ip" {n++;v=$2} END{if(n==1)print v}' "$TMP/trace.$n")"
    printf '%s\n' "$pub" | awk -F. 'NF==4 {ok=1;for(i=1;i<=4;i++)if($i !~ /^(0|[1-9][0-9]*)$/ || $i>255 || length($i)>3)ok=0} END{exit !ok}' || exit 0
    ip -4 addr show dev "$iface" | awk -v want="${out#*,}" '$1=="inet" {split($2,a,"/");if(a[1]==want)ok=1} END{exit !ok}' || exit 0
    printf '%s,%s,%s\n' "$before" "$pub" "$observed" > "$TMP/detail.$n"
)
for n in 1 2 3 4 5; do probe_detail "$n" & done
wait || true
# Recheck generation and metadata after all probes; never bind a new IP to old labels.
[ "$(readlink -f "$GENERATION_ACTIVE_LINK" 2>/dev/null || true)" = "$ACTIVE" ] || fail generation_changed_during_build 75
for n in 1 2 3 4 5; do
    iface="$(awk -F '\t' -v s="$n" '$3==s {print $2}' "$SLOTS")"
    current="$($UCI_BIN -q get "network.${iface}.hmn_endpoint" 2>/dev/null || true)"
    [ "$current" = "$(cat "$TMP/endpoint.$n")" ] || fail endpoint_changed_during_build 75
    [ -s "$TMP/detail.$n" ] || printf '%s\n' '-,-,0' > "$TMP/detail.$n"
    detail="$(cat "$TMP/detail.$n")"
    ep="${detail%%,*}"
    if [ "$ep" != - ]; then
        [ "$(runtime_identity "$iface" || true)" = "$(cat "$TMP/identity.$n")" ] || printf '%s\n' '-,-,0' > "$TMP/detail.$n"
    fi
done
[ "$(readlink -f "$GENERATION_ACTIVE_LINK" 2>/dev/null || true)" = "$ACTIVE" ] || fail generation_changed_during_build 75
snapshot_current || fail active_identity_changed_during_build 75
commit_bindings || echo WARN_EXIT_CATALOG_BINDINGS_COMMIT_FAILED >&2
NOW="${ROUTER_EXIT_CATALOG_NOW_EPOCH:-$(date +%s)}"
for n in 1 2 3 4 5; do
    detail="$(cat "$TMP/detail.$n")"
    observed="${detail##*,}"
    if [ "$observed" -gt "$NOW" ]; then
        printf '%s,-,0\n' "${detail%%,*}" > "$TMP/detail.$n"
    fi
done
{
    echo "schema=$SCHEMA"
    echo "source_generation=$SOURCE_GENERATION"
    echo "generated_epoch=$NOW"
    cat "$LABELS"
    for n in 1 2 3 4 5; do printf 'detail%s=%s\n' "$n" "$(cat "$TMP/detail.$n")"; done
} > "$BODY"
CONFIRM="$(sha256sum "$BODY" | awk '{print $1}')"
cat "$BODY" > "$PAYLOAD"; echo "confirm_sha256=$CONFIRM" >> "$PAYLOAD"
if [ "$MODE" = --build ]; then cat "$PAYLOAD"; exit 0; fi

set +e
"$TRANSPORT" < "$PAYLOAD" > "$ACK" 2> "$ERR"
RC=$?
set -e
[ "$RC" -eq 0 ] || { detail="$(tr -cd 'A-Za-z0-9_.:,/@+ -' < "$ERR" | head -c 160)"; echo RESULT=STOP_EXIT_CATALOG_TRANSPORT; echo TRANSPORT_RC="$RC"; echo "DETAIL=${detail:-none}"; exit 75; }
bytes="$(wc -c < "$ACK" | tr -d ' ')"; [ "$bytes" -gt 0 ] && [ "$bytes" -le "$MAX_ACK_BYTES" ] || fail ack_size_invalid 75
[ "$(wc -l < "$ACK" | tr -d ' ')" -eq 5 ] || fail ack_line_count_invalid 75
grep -Fqx "schema=$ACK_SCHEMA" "$ACK" || fail ack_schema_invalid 75
grep -Fqx 'result=PASS' "$ACK" || fail ack_result_invalid 75
grep -Fqx "source_generation=$SOURCE_GENERATION" "$ACK" || fail ack_generation_invalid 75
grep -Fqx "generated_epoch=$NOW" "$ACK" || fail ack_epoch_invalid 75
grep -Fqx "payload_sha256=$CONFIRM" "$ACK" || fail ack_payload_invalid 75

NEW="$TMP/state.kv"
{
    echo "schema=$STATE_SCHEMA"
    echo "last_fingerprint=$FINGERPRINT"
    echo "last_ack_epoch=$NOW"
    echo "last_payload_sha256=$CONFIRM"
    echo "source_generation=$SOURCE_GENERATION"
    echo "pool_snapshot_status=$POOL_STATUS"
    echo "pool_absent_selectors=${POOL_ABSENT:-none}"
    echo "pool_ambiguous_selectors=${POOL_AMBIGUOUS:-none}"
    echo "unknown_location_selectors=${UNKNOWN_SELECTORS:-none}"
} > "$NEW"
TMP_STATE="${STATE_FILE}.tmp.$$"; cp "$NEW" "$TMP_STATE" || fail state_copy_failed 70; chmod 600 "$TMP_STATE" || { rm -f "$TMP_STATE"; fail state_chmod_failed 70; }; mv "$TMP_STATE" "$STATE_FILE" || { rm -f "$TMP_STATE"; fail state_commit_failed 70; }
echo RESULT=PASS_EXIT_CATALOG_PUBLISHED
echo SOURCE_GENERATION="$SOURCE_GENERATION"
echo PAYLOAD_SHA256="$CONFIRM"
