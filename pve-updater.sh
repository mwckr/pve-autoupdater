#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════
# pve-updater.sh — Automated Proxmox guest + host updater with ntfy report
# ═══════════════════════════════════════════════════════════════════════
# Discovers every LXC container and QEMU VM on this node at runtime (no
# inventory file to keep in sync), then for each RUNNING guest:
#
#   1. takes a rolling snapshot (rollback safety net, pruned automatically)
#   2. runs the optional pre-hook            (hooks/<ID>-pre.sh)
#   3. updates OS packages                   (apt or apk, auto-detected)
#   4. updates running Docker Compose stacks (auto-detected, only stacks that
#      are actually running; only services whose image changed are recreated)
#   5. runs the optional post-hook           (hooks/<ID>-post.sh)
#   6. verifies the guest is still running   (restarts it if not)
#
# Before the first guest it checks the LVM-thin pool (and trims containers if it
# is too full). After the guests it optionally runs the community-scripts app
# updater, updates the PVE host itself (apt dist-upgrade, as Proxmox recommends),
# cleans up (package caches, old journals, fstrim), does the pending reboots
# (opt-in) and sends ONE ntfy summary. If the run aborts for any reason you
# still get a notification.
#
# VMs are reached through the QEMU guest agent when it is installed, and
# through SSH (key auth, see setup-ssh.sh) otherwise.
#
# Per-guest control without touching this repo — Proxmox tags:
#   no-update     skip this guest entirely
#   no-apt        skip OS package updates
#   no-docker     skip Docker stack updates
#   no-snapshot   don't snapshot before updating
# …or a line in overrides.conf (same keywords plus ip=… for VMs).
#
# Usage:
#   ./pve-updater.sh                 Normal run (what cron calls)
#   ./pve-updater.sh --dry-run       Discover + probe guests, change nothing
#   ./pve-updater.sh --list          Print the discovered inventory and plan
#   ./pve-updater.sh --only 101,123  Restrict to these guest IDs
#   ./pve-updater.sh --no-host       Skip the PVE host update
#   ./pve-updater.sh --no-apps       Skip the community-scripts app update phase
#   ./pve-updater.sh --no-ntfy       Don't send a notification
#   ./pve-updater.sh --after-reboot  From cron @reboot: start guests that did not come back
# ═══════════════════════════════════════════════════════════════════════

set -uo pipefail
umask 027

# ── Paths ──
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETTINGS_FILE="$SCRIPT_DIR/settings.conf"
OVERRIDES_FILE="$SCRIPT_DIR/overrides.conf"
HOOKS_DIR="$SCRIPT_DIR/hooks"
LOG_DIR="$SCRIPT_DIR/logs"
LOCK_DIR="/run/lock"
{ [ -d "$LOCK_DIR" ] && [ -w "$LOCK_DIR" ]; } || LOCK_DIR="$SCRIPT_DIR"
LOCK_FILE="$LOCK_DIR/pve-updater.lock"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="$LOG_DIR/update-$TIMESTAMP.log"
EXPECTED_FILE="$LOG_DIR/expected-running"   # written before a host reboot, read by --after-reboot
SNAP_NAME="autoupd-$TIMESTAMP"
SNAP_REGEX='autoupd-[0-9]{8}-[0-9]{6}'
START_TIME=$(date +%s)
NODE="$(hostname)"

# ═══════════════════════════════════════════════════════════════════════
# CLI
# ═══════════════════════════════════════════════════════════════════════

DRY_RUN=false
LIST_ONLY=false
AFTER_REBOOT=false
NO_HOST=false
NO_APPS=false
NO_NTFY=false
ONLY_IDS=""

usage() {
    sed -n '/^# Usage:/,/^# ═/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' | grep -v '^═'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)        DRY_RUN=true ;;
        --list)           LIST_ONLY=true ;;
        --only)           shift; ONLY_IDS="${1:-}" ;;
        --only=*)         ONLY_IDS="${1#--only=}" ;;
        --no-host|--skip-host) NO_HOST=true ;;
        --no-apps)        NO_APPS=true ;;
        --no-ntfy)        NO_NTFY=true ;;
        --after-reboot)   AFTER_REBOOT=true ;;
        --force)          echo "NOTE: --force is obsolete (locking uses flock, stale locks cannot happen); ignoring." ;;
        -h|--help)        usage; exit 0 ;;
        *)                echo "ERROR: unknown argument '$1'"; usage; exit 2 ;;
    esac
    shift
done
ONLY_IDS="${ONLY_IDS//,/ }"

# ═══════════════════════════════════════════════════════════════════════
# Preflight
# ═══════════════════════════════════════════════════════════════════════

die() { echo "ERROR: $*" >&2; exit 1; }

for cmd in pct qm pvesh perl flock timeout setsid; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' not found. This script must run on a Proxmox VE host."
done
perl -MJSON::PP -e 1 2>/dev/null || die "perl JSON::PP module missing (it ships with perl on PVE)."

[ -f "$SETTINGS_FILE" ] || die "settings.conf not found.
  First run? Copy the example and fill in your values:
    cp $SCRIPT_DIR/settings.conf.example $SCRIPT_DIR/settings.conf
    nano $SCRIPT_DIR/settings.conf"

# shellcheck disable=SC1090
source "$SETTINGS_FILE"

# ── Defaults for every optional setting (older settings.conf files keep working) ──
NTFY_URL="${NTFY_URL:-}"
NTFY_TOKEN="${NTFY_TOKEN:-}"
NTFY_TOPIC="${NTFY_TOPIC:-alerts}"
APT_TIMEOUT="${APT_TIMEOUT:-900}"
DOCKER_TIMEOUT="${DOCKER_TIMEOUT:-600}"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-30}"
UPDATE_PVE_HOST="${UPDATE_PVE_HOST:-true}"
UPDATE_DOCKER="${UPDATE_DOCKER:-true}"
UPDATE_APPS="${UPDATE_APPS:-false}"
APP_UPDATE_BACKUP="${APP_UPDATE_BACKUP:-no}"
APP_UPDATE_REBOOT="${APP_UPDATE_REBOOT:-no}"
APP_UPDATE_TIMEOUT="${APP_UPDATE_TIMEOUT:-3600}"
APP_UPDATE_URL="${APP_UPDATE_URL:-https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/tools/pve/update-apps.sh}"
SNAPSHOT_BEFORE_UPDATE="${SNAPSHOT_BEFORE_UPDATE:-true}"
SNAPSHOT_KEEP="${SNAPSHOT_KEEP:-2}"
SNAPSHOT_REQUIRED="${SNAPSHOT_REQUIRED:-false}"
APT_AUTOREMOVE="${APT_AUTOREMOVE:-true}"
AUTO_REBOOT_LXC="${AUTO_REBOOT_LXC:-false}"
AUTO_REBOOT_VM="${AUTO_REBOOT_VM:-false}"
AUTO_REBOOT_HOST="${AUTO_REBOOT_HOST:-false}"
MIN_FREE_MB="${MIN_FREE_MB:-500}"
HOST_MIN_FREE_MB="${HOST_MIN_FREE_MB:-2048}"
MAX_RUNTIME="${MAX_RUNTIME:-14400}"
BACKUP_WAIT_MAX="${BACKUP_WAIT_MAX:-1800}"
POOL_MAX_PERCENT="${POOL_MAX_PERCENT:-95}"
CLEANUP="${CLEANUP:-true}"
JOURNAL_MAX_MB="${JOURNAL_MAX_MB:-500}"
VM_EXEC_METHOD="${VM_EXEC_METHOD:-auto}"
VM_SSH_USER="${VM_SSH_USER:-root}"
VM_IP_PREFIX="${VM_IP_PREFIX:-}"

# ── Validate ──
is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
for v in APT_TIMEOUT DOCKER_TIMEOUT LOG_RETENTION_DAYS APP_UPDATE_TIMEOUT SNAPSHOT_KEEP \
         MIN_FREE_MB HOST_MIN_FREE_MB MAX_RUNTIME BACKUP_WAIT_MAX POOL_MAX_PERCENT JOURNAL_MAX_MB; do
    is_uint "${!v}" || die "settings.conf: $v must be a whole number (got '${!v}')"
done
case "$VM_EXEC_METHOD" in auto|agent|ssh) ;; *) die "settings.conf: VM_EXEC_METHOD must be auto, agent or ssh" ;; esac

NTFY_ENABLED=true
if [ "$NO_NTFY" = true ] || [ "$LIST_ONLY" = true ]; then
    NTFY_ENABLED=false
elif [ -z "$NTFY_URL" ]; then
    NTFY_ENABLED=false
elif [ "$NTFY_TOKEN" = "YOUR_NTFY_TOKEN" ] || [ "$NTFY_URL" = "http://YOUR_NTFY_IP" ]; then
    die "settings.conf still has placeholder ntfy values. Edit it first: nano $SETTINGS_FILE"
fi
NTFY_URL="${NTFY_URL%/}"

# ═══════════════════════════════════════════════════════════════════════
# State
# ═══════════════════════════════════════════════════════════════════════

TOTAL=0            # guests considered (non-template, after --only filter)
SUCCESS=0
FAILED=0           # guests that failed (app/host failures are only in FAIL_LIST)
SKIPPED=0
STOPPED=0          # subset of SKIPPED
PLANNED=0          # dry-run only: guests that would have been updated
PKG_TOTAL=0        # packages upgraded across all guests
declare -a FAIL_LIST=() WARN_LIST=() SKIP_LIST=() REBOOT_LIST=() REBOOTED_LIST=() DOCKER_LIST=() DEFERRED=() APP_IDS=()
declare -a CLEAN_QUEUE=() REBOOT_QUEUE=()   # "type|id|options|label", handled after all updates
PVE_STATUS=""
APP_STATUS=""
POOL_STATUS=""
HOST_REBOOT_PENDING=false
HOST_REBOOT=false   # decided at the end: reboot the host after the notification
RUN_COMPLETED=false
WATCHDOG_PID=""

# Per-VM execution context, set by vm_prepare()
EXEC_METHOD=""     # agent | ssh
EXEC_IP=""

# ═══════════════════════════════════════════════════════════════════════
# Logging
# ═══════════════════════════════════════════════════════════════════════

# fd 3 = the console. A signal handler may run while a child's stdout is redirected
# to a file, so log() must not depend on stdout.
exec 3>&1

log() {
    local msg
    msg="[$(date '+%H:%M:%S')] $1"
    echo "$msg" >&3
    [ -d "$LOG_DIR" ] && echo "$msg" >> "$LOG_FILE"
}

# Log-file only, indented. Usage: log_block "text" [max_lines]
log_block() {
    local text="$1" max="${2:-0}"
    [ -z "$text" ] && return 0
    if [ "$max" -gt 0 ]; then
        printf '%s\n' "$text" | tail -n "$max" | sed 's/^/      /' >> "$LOG_FILE"
    else
        printf '%s\n' "$text" | sed 's/^/      /' >> "$LOG_FILE"
    fi
}

join_by() {
    local sep="$1" out="" item; shift
    for item in "$@"; do out+="${out:+$sep}$item"; done
    echo "$out"
}

# ═══════════════════════════════════════════════════════════════════════
# Lock, watchdog, abort handling
# ═══════════════════════════════════════════════════════════════════════

lock_holders() {
    if command -v fuser >/dev/null 2>&1; then
        fuser "$LOCK_FILE" 2>/dev/null | tr -s ' \n' ' '
        return
    fi
    local p fd
    for p in /proc/[0-9]*; do
        for fd in "$p"/fd/*; do
            case "$(readlink "$fd" 2>/dev/null)" in
                "$LOCK_FILE"*) printf '%s ' "${p#/proc/}"; break ;;
            esac
        done
    done
}

acquire_lock() {
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
        local holders
        holders=$(lock_holders)
        holders="${holders% }"
        {
            echo "ERROR: another pve-updater instance is running (lock: $LOCK_FILE)."
            if [ -n "$holders" ]; then
                echo "  Held by PID(s): $holders"
                ps -o pid,etime,cmd -p "${holders// /,}" 2>/dev/null | sed 's/^/    /'
                echo "  If that run is dead, end its leftovers with:  kill -TERM $holders"
            fi
        } >&2
        exit 1
    fi
    echo $$ > "$LOCK_FILE"
}

start_watchdog() {
    [ "$MAX_RUNTIME" -eq 0 ] && return 0
    (
        exec 9>&-   # don't inherit the lock
        waited=0
        while [ "$waited" -lt "$MAX_RUNTIME" ]; do
            sleep 30
            waited=$((waited + 30))
            kill -0 $$ 2>/dev/null || exit 0
        done
        echo "WATCHDOG: run exceeded MAX_RUNTIME=${MAX_RUNTIME}s, aborting" >> "$LOG_FILE"
        kill -TERM $$ 2>/dev/null   # on_term stops the running command and exits
    ) &
    WATCHDOG_PID=$!
}

on_exit() {
    local rc=$?
    kill_child
    [ -n "$WATCHDOG_PID" ] && kill "$WATCHDOG_PID" 2>/dev/null
    [ -n "$GUEST_OUT" ] && rm -f "$GUEST_OUT"
    if [ "$RUN_COMPLETED" = false ] && [ "$LIST_ONLY" = false ]; then
        log "FATAL: run aborted (exit $rc) before completion"
        if [ "$NTFY_ENABLED" = true ]; then
            local tail_log=""
            [ -f "$LOG_FILE" ] && tail_log=$(tail -n 8 "$LOG_FILE")
            ntfy_send "Proxmox Updater ABORTED (exit $rc)" "5" "rotating_light" \
                "The weekly update run on $NODE did not finish.${tail_log:+$'\n'$tail_log}"
        fi
    fi
    exit "$rc"
}

on_term() {
    log "FATAL: received SIGTERM/SIGINT -- stopping the running command"
    kill_child
    exit 143
}

# ═══════════════════════════════════════════════════════════════════════
# Guest-side scripts (POSIX sh — they run inside Debian/Ubuntu/Alpine guests)
# Each prints a single machine-readable "##…" line at the end.
# Variables prefixed UPD_ are prepended by the host before execution.
# ═══════════════════════════════════════════════════════════════════════

read -r -d '' GUEST_PROBE_SCRIPT <<'EOS' || true
pm=none
command -v apt-get >/dev/null 2>&1 && pm=apt
[ "$pm" = none ] && command -v apk >/dev/null 2>&1 && pm=apk
free_mb=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')
[ -z "$free_mb" ] && free_mb=-1
docker=no; stacks=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    docker=yes
    stacks=$(docker ps --format '{{.Label "com.docker.compose.project"}}' 2>/dev/null | grep -v '^$' | sort -u | wc -l | tr -d ' ')
fi
echo "##PROBE pm=$pm free_mb=$free_mb docker=$docker stacks=$stacks"
EOS

# Only things that can be downloaded again, plus journal entries beyond JOURNAL_MAX_MB.
read -r -d '' GUEST_CLEAN_FN <<'EOS' || true
free_mb() { f=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}'); echo "${f:--1}"; }
upd_clean() {
    command -v apt-get >/dev/null 2>&1 && apt-get clean >/dev/null 2>&1
    command -v apk >/dev/null 2>&1 && apk cache clean >/dev/null 2>&1
    [ "$UPD_JOURNAL_MB" -gt 0 ] && command -v journalctl >/dev/null 2>&1 && journalctl -q --vacuum-size="${UPD_JOURNAL_MB}M" >/dev/null 2>&1
    return 0
}
EOS

# A crash-looping service with Restart=always never becomes "failed", so its restart count matters too.
# Left out: oneshot jobs (motd-news, …) and gettys, which often fail in containers without consequence.
read -r -d '' GUEST_FINAL_SCRIPT <<'EOS' || true
before=$(free_mb); [ "$UPD_CLEANUP" = true ] && upd_clean; after=$(free_mb)
down=$(
    command -v systemctl >/dev/null 2>&1 && systemctl show '*.service' -p Id -p Type -p ActiveState -p SubState -p NRestarts 2>/dev/null | awk -F= '
        function check() { if (type != "oneshot" && id !~ /getty/ && (active == "failed" || sub_state == "auto-restart" || restarts >= 5)) print id }
        /^$/ { check(); id = type = active = sub_state = ""; restarts = 0 }
        $1 == "Id" { id = $2; sub(/\.service$/, "", id) }
        $1 == "Type" { type = $2 }
        $1 == "ActiveState" { active = $2 }
        $1 == "SubState" { sub_state = $2 }
        $1 == "NRestarts" { restarts = $2 + 0 }
        END { check() }'
    command -v docker >/dev/null 2>&1 && docker ps --filter status=restarting --format '{{.Names}}' 2>/dev/null
)
echo "##FINAL freed=$((after - before)) down=$(echo $down | tr ' ' ',')"
EOS

read -r -d '' GUEST_PKG_SCRIPT <<'EOS' || true
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a LC_ALL=C   # the package count is parsed from English output
T=""
command -v timeout >/dev/null 2>&1 && T="timeout $UPD_TIMEOUT"
pm=none
command -v apt-get >/dev/null 2>&1 && pm=apt
[ "$pm" = none ] && command -v apk >/dev/null 2>&1 && pm=apk
free_mb=$(free_mb)
if [ "$pm" = none ]; then
    echo "##RESULT pm=none free_mb=$free_mb"; exit 0
fi
if [ "$free_mb" -ge 0 ] && [ "$free_mb" -lt "$UPD_MIN_FREE_MB" ]; then
    upd_clean; free_mb=$(free_mb)
fi
if [ "$free_mb" -ge 0 ] && [ "$free_mb" -lt "$UPD_MIN_FREE_MB" ]; then
    echo "##RESULT pm=$pm free_mb=$free_mb lowdisk=1"; exit 0
fi
update_rc=0; upgrade_rc=0; upgraded=0; newinst=0; autoremove_rc=0; reboot=no
case "$pm" in
apt)
    dpkg --configure -a >/dev/null 2>&1 || true
    APTO="-o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef -o DPkg::Lock::Timeout=300"
    upd_out=$($T apt-get -q update 2>&1); update_rc=$?
    [ "$update_rc" -ne 0 ] && echo "$upd_out" | tail -n 15
    plan=$(apt-get -s -q --with-new-pkgs $APTO upgrade 2>/dev/null | awk '/^Inst /{print $2}')
    if [ -n "$plan" ]; then
        echo "Planned: $(echo "$plan" | tr '\n' ' ')"
        out=$($T apt-get -y -q --with-new-pkgs $APTO upgrade 2>&1); upgrade_rc=$?
        echo "$out" | tail -n 40
        upgraded=$(echo "$out" | sed -n 's/^\([0-9][0-9]*\) upgraded, \([0-9][0-9]*\) newly installed.*/\1/p' | tail -n 1)
        newinst=$(echo "$out" | sed -n 's/^\([0-9][0-9]*\) upgraded, \([0-9][0-9]*\) newly installed.*/\2/p' | tail -n 1)
        [ -z "$upgraded" ] && upgraded=0
        [ -z "$newinst" ] && newinst=0
        if [ "$upgrade_rc" -eq 0 ] && echo "$plan" | grep -Eq '^(linux-image|libc6|libssl|systemd|dbus|libpam|init-system-helpers|udev)'; then
            reboot=yes
        fi
        if [ "$UPD_AUTOREMOVE" = true ] && [ "$upgrade_rc" -eq 0 ]; then
            $T apt-get -y -q autoremove $APTO >/dev/null 2>&1 || autoremove_rc=$?
        fi
    else
        echo "Nothing to upgrade."
    fi
    ;;
apk)
    $T apk update >/dev/null 2>&1 || update_rc=$?
    out=$($T apk upgrade 2>&1); upgrade_rc=$?
    echo "$out" | tail -n 40
    upgraded=$(echo "$out" | grep -c 'Upgrading')
    ;;
esac
[ -f /var/run/reboot-required ] && reboot=yes
if [ "$UPD_IS_VM" = 1 ]; then
    newest=$(for f in /boot/vmlinuz-*; do [ -e "$f" ] && echo "${f#/boot/vmlinuz-}"; done | sort -V | tail -n 1)
    running=$(uname -r)
    if [ -n "$newest" ] && [ "$newest" != "$running" ]; then reboot=yes; fi
fi
cs=no
[ -f /usr/bin/update ] && grep -qi 'community-scripts' /usr/bin/update 2>/dev/null && cs=yes
echo "##RESULT pm=$pm free_mb=$free_mb update_rc=$update_rc upgrade_rc=$upgrade_rc upgraded=$upgraded newinst=$newinst autoremove_rc=$autoremove_rc reboot=$reboot cs=$cs"
EOS

read -r -d '' GUEST_DOCKER_SCRIPT <<'EOS' || true
if ! command -v docker >/dev/null 2>&1; then echo "##DOCKER present=no"; exit 0; fi
if ! docker info >/dev/null 2>&1; then echo "##DOCKER present=no reason=daemon-not-running"; exit 0; fi
if docker compose version >/dev/null 2>&1; then DC="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then DC="docker-compose"
else echo "##DOCKER present=yes compose=no"; exit 0; fi
T=""
command -v timeout >/dev/null 2>&1 && T="timeout $UPD_TIMEOUT"
stacks=0; updated=0; errors=0; failed=""
projects=$(docker ps --format '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.project.config_files"}}|{{.Label "com.docker.compose.project.environment_file"}}' 2>/dev/null | grep -v '^|' | sort -u)
while IFS='|' read -r proj wd cfgs envs; do
    [ -z "$proj" ] && continue
    stacks=$((stacks + 1))
    echo ">> $proj ($wd)"
    set --
    missing=0
    oldIFS=$IFS; IFS=','
    for f in $cfgs; do
        case "$f" in /*) ;; *) f="$wd/$f" ;; esac
        [ -f "$f" ] || missing=1
        set -- "$@" -f "$f"
    done
    # stacks started with --env-file (e.g. Komodo's compose.env) need it again, or variables come up empty
    for f in $envs; do
        case "$f" in /*) ;; *) f="$wd/$f" ;; esac
        [ -f "$f" ] && set -- "$@" --env-file "$f"
    done
    IFS=$oldIFS
    if [ "$missing" = 1 ] || [ ! -d "$wd" ] || [ $# -eq 0 ]; then
        echo "   SKIP: compose file(s) not found on disk ($cfgs)"
        continue
    fi
    cids=$(docker ps -q --filter "label=com.docker.compose.project=$proj")
    if ! pull_out=$(cd "$wd" && $T $DC -p "$proj" --project-directory "$wd" "$@" pull -q 2>&1); then
        echo "   FAIL: pull failed"
        echo "$pull_out" | tail -n 5 | sed 's/^/   /'
        errors=$((errors + 1)); failed="$failed$proj,"
        continue
    fi
    changed=""
    for c in $cids; do
        cur=$(docker inspect -f '{{.Image}}' "$c" 2>/dev/null)
        ref=$(docker inspect -f '{{.Config.Image}}' "$c" 2>/dev/null)
        svc=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c" 2>/dev/null)
        new=$(docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null)
        [ -n "$new" ] && [ -n "$svc" ] && [ "$new" != "$cur" ] && changed="$changed $svc"
    done
    changed=$(echo "$changed" | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' ')
    if [ -z "$changed" ]; then echo "   up to date"; continue; fi
    echo "   new image(s) for: $changed"
    if up_out=$(cd "$wd" && $T $DC -p "$proj" --project-directory "$wd" "$@" up -d --no-deps $changed 2>&1); then
        updated=$((updated + 1))
        echo "   recreated: $changed"
        sleep 5
        bad=$(docker ps -a --filter "label=com.docker.compose.project=$proj" --format '{{.Names}} {{.Status}}' | grep -E 'Restarting|Exited \([1-9]')
        if [ -n "$bad" ]; then
            echo "   WARN: not healthy after update:"
            echo "$bad" | sed 's/^/     /'
            errors=$((errors + 1)); failed="$failed$proj,"
        fi
    else
        echo "   FAIL: up failed"
        echo "$up_out" | tail -n 5 | sed 's/^/   /'
        errors=$((errors + 1)); failed="$failed$proj,"
    fi
done <<EOF
$projects
EOF
docker image prune -f >/dev/null 2>&1 || true
echo "##DOCKER present=yes stacks=$stacks updated=$updated errors=$errors failed=${failed%,}"
EOS

# ═══════════════════════════════════════════════════════════════════════
# JSON helpers (perl JSON::PP is always present on a PVE host)
# ═══════════════════════════════════════════════════════════════════════

# stdin: /cluster/resources JSON  →  lines: vmid|type|name|status|tags|lock|template
json_inventory() {
    perl -MJSON::PP -e '
        local $/; my $node = shift; my $d = eval { decode_json(<STDIN>) }; $d = [] unless ref $d eq "ARRAY";
        for my $r (sort { $a->{vmid} <=> $b->{vmid} } @$d) {
            next unless $r->{vmid};
            next if $node ne "" && ($r->{node} // "") ne $node;
            my $t = ($r->{type} // "") eq "qemu" ? "vm" : ($r->{type} // "");
            next unless $t eq "lxc" || $t eq "vm";
            (my $tags = $r->{tags} // "") =~ s/;/,/g;
            printf "%s|%s|%s|%s|%s|%s|%s\n", $r->{vmid}, $t, $r->{name} // "", $r->{status} // "unknown",
                $tags, $r->{lock} // "", ($r->{template} ? 1 : 0);
        }' "$1"
}

# stdin: JSON object → prints value of key $1 ("" if absent)
json_field() {
    perl -MJSON::PP -e '
        local $/; my $d = eval { decode_json(<STDIN>) };
        $d = $d->{result} if ref $d eq "HASH" && ref $d->{result} eq "HASH";
        print $d->{$ARGV[0]} // "" if ref $d eq "HASH";' "$1"
}

# stdin: network-get-interfaces JSON → first usable IPv4 (prefers $1 prefix)
json_guest_ip() {
    perl -MJSON::PP -e '
        local $/; my $pref = shift // ""; my $d = eval { decode_json(<STDIN>) };
        $d = $d->{result} if ref $d eq "HASH";
        $d = [] unless ref $d eq "ARRAY";
        my @c;
        for my $if (@$d) {
            my $n = $if->{name} // "";
            next if $n =~ /^(lo|docker|br-|veth|virbr|tailscale|wg|zt|cni|flannel|podman|lxc|dummy)/;
            for my $a (@{ $if->{"ip-addresses"} // [] }) {
                next unless ($a->{"ip-address-type"} // "") eq "ipv4";
                my $ip = $a->{"ip-address"} // ""; next if $ip =~ /^(127\.|169\.254\.)/;
                push @c, $ip;
            }
        }
        my ($p) = $pref ne "" ? grep { index($_, $pref) == 0 } @c : ();
        print $p // $c[0] // "";' "$1"
}

# stdin: `qm guest exec` JSON → prints out-data + err-data, exits with the guest exit code
agent_exec_decode() {
    perl -MJSON::PP -e '
        local $/; my $raw = <STDIN>; my $d = eval { decode_json($raw) };
        if (!$d || ref $d ne "HASH") { print $raw; exit 97; }
        print $d->{"out-data"} // ""; print $d->{"err-data"} // "";
        exit 124 unless $d->{exited};
        exit($d->{exitcode} // 1);'
}

# ═══════════════════════════════════════════════════════════════════════
# Discovery & per-guest configuration
# ═══════════════════════════════════════════════════════════════════════

discover_guests() {
    local json
    json=$(timeout 60 pvesh get /cluster/resources --type vm --output-format json 2>/dev/null) || return 1
    [ -n "$json" ] || return 1
    printf '%s' "$json" | json_inventory "$NODE"
}

# Options for a guest from Proxmox tags + overrides.conf, printed as space-separated words.
# Words: skip no-apt no-docker no-snapshot ip=<addr>
guest_options() {
    local id="$1" tags="$2" opts="" t line oid oopts
    for t in ${tags//,/ }; do
        case "$t" in
            no-update|skip-update|noupdate) opts+=" skip" ;;
            no-apt|noapt)                   opts+=" no-apt" ;;
            no-docker|nodocker)             opts+=" no-docker" ;;
            no-snapshot|nosnapshot)         opts+=" no-snapshot" ;;
            no-apps|noapps)                 opts+=" no-apps" ;;
        esac
    done
    if [ -f "$OVERRIDES_FILE" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%%#*}"
            line="${line//[[:space:]]/}"
            [ -z "$line" ] && continue
            oid="${line%%|*}"; oopts="${line#*|}"
            [ "$oid" = "$id" ] || continue
            for t in ${oopts//,/ }; do
                case "$t" in
                    skip|no-update) opts+=" skip" ;;
                    no-apt|no-docker|no-snapshot|no-apps) opts+=" $t" ;;
                    ip=*) opts+=" $t" ;;
                    *) echo "WARN: overrides.conf: unknown option '$t' for $id (ignored)" >&2 ;;
                esac
            done
        done < "$OVERRIDES_FILE"
    fi
    echo "${opts# }"
}

has_opt() { local w; for w in $1; do [ "$w" = "$2" ] && return 0; done; return 1; }
opt_value() { local w; for w in $1; do case "$w" in "$2="*) echo "${w#*=}"; return 0 ;; esac; done; echo ""; }

guest_status() {
    local type="$1" id="$2"
    if [ "$type" = lxc ]; then
        timeout 30 pct status "$id" 2>/dev/null | awk '{print $2}'
    else
        timeout 30 qm status "$id" 2>/dev/null | awk '{print $2}'
    fi
}

# ═══════════════════════════════════════════════════════════════════════
# Executing scripts inside guests
# ═══════════════════════════════════════════════════════════════════════

# ── Interruptible, terminal-free execution ──
# Long commands run as a background child that we `wait` for, so SIGINT/SIGTERM
# (Ctrl-C, the watchdog, cron killing us) are handled immediately instead of after
# the command finishes. CHILD_PID is always a `timeout` process: it owns its own
# process group and forwards the signal to everything below it.
#
# `setsid -w` detaches the child from the controlling terminal. Guest commands and the
# community update script therefore behave exactly like under cron even when started
# by hand: nothing can open /dev/tty, grab the foreground process group, or make
# `pct exec` allocate a pty (which puts the console into raw mode and eats Ctrl-C).
CHILD_PID=""
run_child() {
    setsid -w "$@" 3>&- 9>&- &
    CHILD_PID=$!
    wait "$CHILD_PID"
    local rc=$?
    CHILD_PID=""
    return "$rc"
}
kill_child() {
    [ -n "$CHILD_PID" ] || return 0
    # CHILD_PID is a session/group leader (setsid): signal the whole group so that
    # scripts which trap SIGTERM without exiting (the community updater does) die too.
    kill -TERM -- "-$CHILD_PID" 2>/dev/null || kill -TERM "$CHILD_PID" 2>/dev/null
    sleep 3
    kill -KILL -- "-$CHILD_PID" 2>/dev/null || kill -KILL "$CHILD_PID" 2>/dev/null
    CHILD_PID=""
}

# ── VMs through the guest agent ──
# The agent kills everything it started when it restarts, and upgrading qemu-guest-agent (or a
# library it uses) restarts it: apt died halfway and left dpkg broken. So the script runs in its
# own scope (not a service: needrestart would restart that) and the host polls for the result.
read -r -d '' AGENT_LAUNCH <<'EOS' || true
umask 077; cd /run || exit 1
if [ -f pve-updater.pid ] && kill -0 "$(cat pve-updater.pid)" 2>/dev/null; then echo "a previous update is still running in this VM"; exit 1; fi
rm -f pve-updater.pid pve-updater.rc
printf '%s\n' "$1" > pve-updater.sh
cat > pve-updater-job.sh <<'EOF'
echo $$ > pve-updater.pid
HOME=/root sh ./pve-updater.sh > pve-updater.out 2>&1
echo $? > pve-updater.rc.tmp; mv pve-updater.rc.tmp pve-updater.rc
EOF
S=""; command -v systemd-run >/dev/null 2>&1 && S="systemd-run -q --scope --collect"
setsid $S sh ./pve-updater-job.sh </dev/null >/dev/null 2>&1 &
for i in 1 2 3 4 5; do [ -s pve-updater.pid ] && exit 0; sleep 1; done
echo "could not start the update job"; exit 1
EOS

read -r -d '' AGENT_POLL <<'EOS' || true
cd /run || exit 1
alive=no; kill -0 "$(cat pve-updater.pid)" 2>/dev/null && alive=yes
if [ -f pve-updater.rc ]; then cat pve-updater.out; exit "$(cat pve-updater.rc)"; fi
echo "##AGENT alive=$alive"
EOS

# agent_call <id> <script> [arg] → output in $GUEST_OUT, returns the script's exit code (97: agent unreachable)
agent_call() {
    local id="$1" raw rc; shift
    raw=$(mktemp "${TMPDIR:-/tmp}/pve-updater.raw.XXXXXX")
    run_child timeout -k 30 90 qm guest exec "$id" --timeout 30 -- sh -c "$1" sh "${2:-}" </dev/null >"$raw" 2>&1
    agent_exec_decode <"$raw" >"$GUEST_OUT" 2>&1
    rc=$?
    rm -f "$raw"
    return "$rc"
}

agent_exec() {
    local id="$1" script="$2" deadline=$(( SECONDS + $3 )) last_seen=$SECONDS rc
    agent_call "$id" "$AGENT_LAUNCH" "$script" || return
    while :; do
        run_child sleep 3
        agent_call "$id" "$AGENT_POLL"; rc=$?
        if [ "$rc" -ne 97 ]; then
            last_seen=$SECONDS
            case "$(tail -n 1 "$GUEST_OUT")" in
                "##AGENT alive=yes") ;;
                "##AGENT alive=no") echo "the update job in the VM died without a result" >"$GUEST_OUT"; return 98 ;;
                *) return "$rc" ;;
            esac
        elif [ $((SECONDS - last_seen)) -ge 300 ]; then
            return 97   # $GUEST_OUT holds the message from qm
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            agent_call "$id" 'kill -TERM -- "-$(cat /run/pve-updater.pid)"'
            echo "timed out" >"$GUEST_OUT"; return 124
        fi
    done
}

# guest_exec <type> <id> <script> <timeout>
# Output is written to the file $GUEST_OUT; the return code is the script's (124 on timeout).
GUEST_OUT=""
guest_exec() {
    local type="$1" id="$2" script="$3" t="$4" rc raw
    [ -n "$GUEST_OUT" ] || GUEST_OUT=$(mktemp "${TMPDIR:-/tmp}/pve-updater.out.XXXXXX")
    : > "$GUEST_OUT"
    # </dev/null nothing inside a guest may ever wait for keyboard input
    case "$type:${EXEC_METHOD:-}" in
        lxc:*)
            run_child timeout -k 30 $((t + 30)) pct exec "$id" -- sh -c "$script" </dev/null >"$GUEST_OUT" 2>&1
            ;;
        vm:agent)
            agent_exec "$id" "$script" "$t"
            ;;
        vm:ssh)
            raw=$(mktemp "${TMPDIR:-/tmp}/pve-updater.script.XXXXXX")
            printf '%s\n' "$script" >"$raw"
            run_child timeout -k 30 $((t + 30)) ssh -o ConnectTimeout=10 -o BatchMode=yes \
                -o StrictHostKeyChecking=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
                "$VM_SSH_USER@$EXEC_IP" sh -s <"$raw" >"$GUEST_OUT" 2>&1
            rc=$?
            rm -f "$raw"
            return "$rc"
            ;;
        *)
            echo "no execution method for VM $id" >"$GUEST_OUT"; return 96
            ;;
    esac
}

# Decide how to reach a VM. Sets EXEC_METHOD / EXEC_IP (and VM_REASON on failure).
# Returns: 0 ok, 1 skip, 2 fail.  Must NOT be called in a subshell.
VM_REASON=""
vm_prepare() {
    local id="$1" opts="$2" os_id="" ip agent_ok=false ssh_err
    EXEC_METHOD=""; EXEC_IP=""; VM_REASON=""
    ip=$(opt_value "$opts" ip)

    if timeout 20 qm guest cmd "$id" ping >/dev/null 2>&1; then
        agent_ok=true
        os_id=$(timeout 20 qm guest cmd "$id" get-osinfo 2>/dev/null | json_field id)
        case "$os_id" in
            debian|ubuntu|linuxmint|pop|raspbian|kali|devuan|alpine|"") ;;
            *)  # Non-apt OS (haos, mswindows, …) — only manage it if the user explicitly gave an IP
                if [ -z "$ip" ]; then VM_REASON="unsupported OS '$os_id' (tag no-update to silence)"; return 1; fi ;;
        esac
    fi

    if [ "$agent_ok" = true ] && [ "$VM_EXEC_METHOD" != ssh ]; then
        if timeout 60 qm guest exec "$id" --timeout 30 -- sh -c 'echo ok' 2>/dev/null | agent_exec_decode 2>/dev/null | grep -q '^ok'; then
            EXEC_METHOD=agent
            return 0
        fi
    fi
    if [ "$VM_EXEC_METHOD" = agent ]; then
        VM_REASON="guest agent unavailable and VM_EXEC_METHOD=agent"; return 1
    fi

    if [ -z "$ip" ] && [ "$agent_ok" = true ]; then
        ip=$(timeout 20 qm guest cmd "$id" network-get-interfaces 2>/dev/null | json_guest_ip "$VM_IP_PREFIX")
    fi
    if [ -z "$ip" ]; then
        if [ "$agent_ok" = true ]; then VM_REASON="guest agent has no exec support and no IP found (add ip=… in overrides.conf)"
        else VM_REASON="no guest agent and no ip=… in overrides.conf"; fi
        return 1
    fi

    ssh_err=$(timeout 20 ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=yes \
        "$VM_SSH_USER@$ip" 'echo ok' 2>&1)
    if printf '%s' "$ssh_err" | grep -q '^ok'; then
        EXEC_METHOD=ssh; EXEC_IP="$ip"
        return 0
    fi
    case "$ssh_err" in
        *"Permission denied"*)
            VM_REASON="SSH key not installed on $ip (run ./setup-ssh.sh $id)"; return 1 ;;
        *"Host key verification failed"*|*"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
            VM_REASON="SSH host key mismatch for $ip (run ./setup-ssh.sh $id)"; return 2 ;;
        *)
            VM_REASON="SSH unreachable at $ip ($(printf '%s' "$ssh_err" | tail -n 1))"; return 2 ;;
    esac
}

# ═══════════════════════════════════════════════════════════════════════
# Snapshots
# ═══════════════════════════════════════════════════════════════════════

# snapshot_guest <type> <id> <label> → prints snapshot name on success, "" on failure
snapshot_guest() {
    local type="$1" id="$2" label="$3" tool out rc
    tool=$([ "$type" = lxc ] && echo pct || echo qm)
    local -a extra=()
    [ "$type" = vm ] && extra=(--vmstate 0)
    out=$(timeout 300 "$tool" snapshot "$id" "$SNAP_NAME" --description "pve-updater pre-update snapshot" "${extra[@]}" 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ]; then
        log "WARN: $label -- snapshot failed: $(printf '%s' "$out" | tail -n 1)"
        return 1
    fi
    echo "$SNAP_NAME"
    # Prune: keep the newest $SNAPSHOT_KEEP autoupd-* snapshots (names sort chronologically)
    local snaps old
    snaps=$(timeout 60 "$tool" listsnapshot "$id" 2>/dev/null | grep -oE "$SNAP_REGEX" | sort -u)
    old=$(printf '%s\n' "$snaps" | head -n -"$SNAPSHOT_KEEP")
    for s in $old; do
        if timeout 300 "$tool" delsnapshot "$id" "$s" >/dev/null 2>&1; then
            log "SNAP: $label -- pruned old snapshot $s"
        else
            log "WARN: $label -- could not delete old snapshot $s"
        fi
    done
}

# ═══════════════════════════════════════════════════════════════════════
# Storage: thin pool check and cleanup
# ═══════════════════════════════════════════════════════════════════════

# Fullest LVM-thin pool in percent (data or metadata, whichever is higher), "" without thin pools
pool_percent() {
    LC_ALL=C lvs --noheadings -o data_percent,metadata_percent -S 'segtype=thin-pool' 2>/dev/null \
        | tr -s ' ' '\n' | sort -rn | head -n 1 | cut -d. -f1
}

# Hands blocks of deleted files back to the pool. Never touches files; bind mounts are left out.
trim_ct() {
    timeout 600 pct fstrim "$1" --ignore-mountpoints >> "$LOG_FILE" 2>&1 || log "WARN: $2 -- fstrim failed"
}

# A full thin pool breaks every guest on it, so do not write to a nearly full one.
check_pool() {
    local inventory="$1" p id type name status tags rest
    p=$(pool_percent)
    [ -n "$p" ] || return 0
    POOL_STATUS="$p%"
    log "POOL: thin pool $p% used"
    [ "$p" -ge "$POOL_MAX_PERCENT" ] || return 0
    if [ "$DRY_RUN" = true ]; then log "DRY-RUN: would trim all containers first"; return 0; fi
    log "POOL: at or above POOL_MAX_PERCENT=$POOL_MAX_PERCENT, trimming containers first"
    while IFS='|' read -r id type name status tags rest; do
        [ "$type" = lxc ] && [ "$status" = running ] || continue
        has_opt "$(guest_options "$id" "$tags")" skip || trim_ct "$id" "$name ($id)" </dev/null
    done <<< "$inventory"
    p=$(pool_percent); POOL_STATUS+=" -> $p%"
    log "POOL: $p% used after trimming"
    [ "$p" -ge "$POOL_MAX_PERCENT" ] || return 0
    log "FAIL: thin pool still $p% full, not updating any guest"
    FAIL_LIST+=("thin pool $p% full, no guest was updated")
    return 1
}

# Last visit to every guest: look for dead services, then clean up.
run_final_pass() {
    if [ "$DRY_RUN" = true ]; then log "DRY-RUN: would look for dead services, clean package caches and old journals, trim containers"; return 0; fi
    local entry type id opts label res freed down total=0 p
    local script="UPD_CLEANUP=$CLEANUP; UPD_JOURNAL_MB=$JOURNAL_MAX_MB"$'\n'"$GUEST_CLEAN_FN"$'\n'"$GUEST_FINAL_SCRIPT"
    log "FINAL: looking for dead services (cleanup: $CLEANUP)"
    for entry in "${CLEAN_QUEUE[@]}"; do
        IFS='|' read -r type id opts label <<< "$entry"
        if [ "$type" = vm ] && ! vm_prepare "$id" "$opts"; then log "WARN: $label -- final pass skipped: $VM_REASON"; continue; fi
        guest_exec "$type" "$id" "$script" 300
        res=$(grep '^##FINAL' "$GUEST_OUT" | tail -n 1)
        freed=$(kv "$res" freed); down=$(kv "$res" down)
        if [ -n "$freed" ]; then total=$((total + freed)); else log "WARN: $label -- final pass failed: $(tail -n 1 "$GUEST_OUT")"; fi
        if [ -n "$down" ]; then
            log "FAIL: $label -- not running properly: $down"
            FAIL_LIST+=("$label: service down: $down")
        fi
        [ "$CLEANUP" = true ] || continue
        # VMs trim themselves (fstrim.timer); that only reaches the pool with discard=on on the virtual disk
        [ "$type" = lxc ] && trim_ct "$id" "$label"
    done
    [ "$CLEANUP" = true ] || return 0
    if [ "$NO_HOST" = false ] && [ "$UPDATE_PVE_HOST" = true ]; then
        apt-get clean >> "$LOG_FILE" 2>&1
        [ "$JOURNAL_MAX_MB" -gt 0 ] && journalctl -q --vacuum-size="${JOURNAL_MAX_MB}M" >> "$LOG_FILE" 2>&1
    fi
    p=$(pool_percent)
    [ -n "$p" ] && POOL_STATUS+="${POOL_STATUS:+ -> }$p%"
    log "CLEAN: $total MB freed inside the guests${p:+, thin pool now $p%}"
}

# ═══════════════════════════════════════════════════════════════════════
# Hooks
# ═══════════════════════════════════════════════════════════════════════

run_hook() {
    local phase="$1" type="$2" id="$3" label="$4"
    local hook_file="$HOOKS_DIR/${id}-${phase}.sh"
    [ -f "$hook_file" ] || return 0

    local owner perms
    owner=$(stat -c '%u' "$hook_file")
    perms=$(stat -c '%a' "$hook_file")
    if [ "$owner" != "0" ]; then
        log "WARN: $label -- skipping $phase hook, not owned by root (uid $owner)"
        return 1
    fi
    local group_digit="${perms: -2:1}" other_digit="${perms: -1:1}"
    if (( group_digit & 2 )) || (( other_digit & 2 )); then
        log "WARN: $label -- skipping $phase hook, group/world-writable (mode $perms)"
        return 1
    fi

    log "HOOK: $label -- running $phase hook"
    local body out rc
    body=$(cat "$hook_file")
    guest_exec "$type" "$id" "$body" "$APT_TIMEOUT"
    rc=$?
    out=$(<"$GUEST_OUT")
    log_block "$out" 40
    if [ "$rc" -ne 0 ]; then
        if [ "$phase" = pre ]; then
            # A failed pre-hook (e.g. "stop service X") means the update must not proceed.
            log "FAIL: $label -- pre hook returned $rc, skipping update of this guest"
            FAIL_LIST+=("$label: pre hook rc $rc"); ((FAILED++))
            return 1
        fi
        log "WARN: $label -- $phase hook returned $rc"
        WARN_LIST+=("$label: $phase hook rc $rc")
    fi
    return 0
}

# ═══════════════════════════════════════════════════════════════════════
# Reboot handling (opt-in)
# ═══════════════════════════════════════════════════════════════════════

wait_running() {
    local type="$1" id="$2" max="$3" waited=0
    while [ "$waited" -lt "$max" ]; do
        if [ "$(guest_status "$type" "$id")" = running ]; then
            if [ "$type" = vm ] && [ "$EXEC_METHOD" = agent ]; then
                timeout 10 qm guest cmd "$id" ping >/dev/null 2>&1 && return 0
            else
                return 0
            fi
        fi
        sleep 5; waited=$((waited + 5))
    done
    return 1
}

reboot_guest() {
    local type="$1" id="$2" label="$3" tool
    tool=$([ "$type" = lxc ] && echo pct || echo qm)
    log "REBOOT: $label -- rebooting (reboot pending)"
    if ! timeout 300 "$tool" reboot "$id" --timeout 120 >> "$LOG_FILE" 2>&1; then
        log "WARN: $label -- reboot command failed"
        WARN_LIST+=("$label: reboot failed")
        return 1
    fi
    if wait_running "$type" "$id" 240; then
        log "OK: $label -- back up after reboot"
        REBOOTED_LIST+=("$label")
    else
        log "FAIL: $label -- did not come back within 240s after reboot"
        FAIL_LIST+=("$label: not back after reboot")
        return 1
    fi
}

# ═══════════════════════════════════════════════════════════════════════
# Per-guest processing
# ═══════════════════════════════════════════════════════════════════════

kv() { printf '%s\n' "$1" | sed -n "s/.*[[:space:]]$2=\([^[:space:]]*\).*/\1/p" | tail -n 1; }

in_only_filter() {
    [ -z "$ONLY_IDS" ] && return 0
    local w; for w in $ONLY_IDS; do [ "$w" = "$1" ] && return 0; done
    return 1
}

# process_guest <id> <type> <name> <status> <tags> <lock> <is_retry>
process_guest() {
    local id="$1" type="$2" name="$3" status="$4" tags="$5" lock="$6" is_retry="$7"
    local label="$name ($id)" opts
    [ -z "$name" ] && label="$type $id"

    in_only_filter "$id" || return 0
    [ "$is_retry" = 0 ] && ((TOTAL++))

    opts=$(guest_options "$id" "$tags")

    if has_opt "$opts" skip; then
        log "SKIP: $label -- disabled (tag no-update / overrides.conf)"
        SKIP_LIST+=("$label: disabled"); ((SKIPPED++)); return 0
    fi
    if [ "$status" != running ]; then
        log "SKIP: $label -- not running ($status)"
        ((STOPPED++)); ((SKIPPED++)); return 0
    fi
    if [ -n "$lock" ]; then
        if [ "$is_retry" = 0 ]; then
            log "DEFER: $label -- locked ($lock), will retry at the end"
            DEFERRED+=("$id")
        else
            log "SKIP: $label -- still locked ($lock)"
            SKIP_LIST+=("$label: locked ($lock)"); ((SKIPPED++))
        fi
        return 0
    fi

    local do_apt=true do_docker="$UPDATE_DOCKER" do_snap="$SNAPSHOT_BEFORE_UPDATE"
    has_opt "$opts" no-apt      && do_apt=false
    has_opt "$opts" no-docker   && do_docker=false
    has_opt "$opts" no-snapshot && do_snap=false
    if [ "$do_apt" = false ] && [ "$do_docker" = false ]; then
        log "SKIP: $label -- nothing to do (no-apt + no-docker)"
        SKIP_LIST+=("$label: no-apt+no-docker"); ((SKIPPED++)); return 0
    fi

    # ── VM reachability ──
    local rc
    if [ "$type" = vm ]; then
        vm_prepare "$id" "$opts"; rc=$?
        if [ "$rc" -eq 1 ]; then
            log "SKIP: $label -- $VM_REASON"
            SKIP_LIST+=("$label: $VM_REASON"); ((SKIPPED++)); return 0
        elif [ "$rc" -ne 0 ]; then
            log "FAIL: $label -- $VM_REASON"
            FAIL_LIST+=("$label: $VM_REASON"); ((FAILED++)); return 0
        fi
    fi
    local via=""
    [ "$type" = vm ] && via=" via ${EXEC_METHOD}${EXEC_IP:+ $EXEC_IP}"

    # ── Dry run: probe only ──
    if [ "$DRY_RUN" = true ]; then
        local probe
        guest_exec "$type" "$id" "$GUEST_PROBE_SCRIPT" 60; rc=$?
        probe=$(<"$GUEST_OUT")
        local pm docker stacks free_mb
        pm=$(kv "$probe" pm); docker=$(kv "$probe" docker); stacks=$(kv "$probe" stacks); free_mb=$(kv "$probe" free_mb)
        if [ "$rc" -ne 0 ] || [ -z "$pm" ]; then
            log "DRY-RUN: $label$via -- probe failed (rc $rc): $(printf '%s' "$probe" | tail -n 1)"
            FAIL_LIST+=("$label: probe failed"); ((FAILED++)); return 0
        fi
        local plan=""
        [ "$do_snap" = true ] && plan+="snapshot, "
        if [ "$do_apt" = true ]; then
            [ "$pm" = none ] && plan+="no apt/apk (skipped), " || plan+="$pm upgrade, "
        fi
        [ "$do_docker" = true ] && [ "$docker" = yes ] && plan+="docker ($stacks stacks), "
        [ -f "$HOOKS_DIR/$id-pre.sh" ] && plan+="pre-hook, "
        [ -f "$HOOKS_DIR/$id-post.sh" ] && plan+="post-hook, "
        local disk_note=" [free ${free_mb} MB]"
        [ "${free_mb:--1}" -ge 0 ] && [ "$free_mb" -lt "$MIN_FREE_MB" ] && disk_note=" [LOW DISK: ${free_mb} MB free < MIN_FREE_MB=$MIN_FREE_MB, would refuse]"
        log "DRY-RUN: $label$via -- would: ${plan%, }$disk_note"
        if [ "$type" = lxc ] && ! has_opt "$opts" no-apps; then
            case ",$tags," in *,community-script,*|*,proxmox-helper-scripts,*) APP_IDS+=("$id") ;; esac
        fi
        ((PLANNED++)); return 0
    fi

    log "START: $label$via"
    CLEAN_QUEUE+=("$type|$id|$opts|$label")
    local snap="" guest_failed=false pkgs=0 reboot=no cs_update=""

    # ── Snapshot ──
    if [ "$do_snap" = true ]; then
        snap=$(snapshot_guest "$type" "$id" "$label")
        if [ -n "$snap" ]; then
            log "SNAP: $label -- $snap"
        elif [ "$SNAPSHOT_REQUIRED" = true ]; then
            log "FAIL: $label -- snapshot required but failed, not updating"
            FAIL_LIST+=("$label: snapshot failed"); ((FAILED++)); return 0
        else
            WARN_LIST+=("$label: no snapshot")
        fi
    fi
    local snap_hint="${snap:+ [rollback: $([ "$type" = lxc ] && echo pct || echo qm) rollback $id $snap]}"

    run_hook pre "$type" "$id" "$label" || return 0

    # ── OS packages ──
    if [ "$do_apt" = true ]; then
        local is_vm=0; [ "$type" = vm ] && is_vm=1
        local script="UPD_TIMEOUT=$APT_TIMEOUT; UPD_IS_VM=$is_vm; UPD_AUTOREMOVE=$APT_AUTOREMOVE; UPD_MIN_FREE_MB=$MIN_FREE_MB; UPD_JOURNAL_MB=$JOURNAL_MAX_MB"$'\n'"$GUEST_CLEAN_FN"$'\n'"$GUEST_PKG_SCRIPT"
        local out res pm
        # APT_TIMEOUT applies per apt command inside the guest (update, upgrade, autoremove);
        # the outer budget only guards against a hung pct/qm/ssh.
        guest_exec "$type" "$id" "$script" $((APT_TIMEOUT * 3)); rc=$?
        out=$(<"$GUEST_OUT")
        res=$(printf '%s\n' "$out" | grep '^##RESULT' | tail -n 1)
        log_block "$(printf '%s\n' "$out" | grep -v '^##RESULT')" 60
        pm=$(kv "$res" pm)
        if [ -z "$res" ]; then
            log "FAIL: $label -- package update did not complete (rc $rc)$snap_hint"
            FAIL_LIST+=("$label: pkg update rc $rc$snap_hint"); guest_failed=true
        elif [ "$pm" = none ]; then
            log "INFO: $label -- no supported package manager (apt/apk), skipping OS packages"
            [ "$do_docker" = false ] && { SKIP_LIST+=("$label: no apt/apk"); ((SKIPPED++)); return 0; }
        elif [ "$(kv "$res" lowdisk)" = 1 ]; then
            log "FAIL: $label -- only $(kv "$res" free_mb) MB free on /, refusing to update (MIN_FREE_MB=$MIN_FREE_MB)"
            FAIL_LIST+=("$label: low disk ($(kv "$res" free_mb) MB free)"); guest_failed=true
        else
            local update_rc upgrade_rc newinst autoremove_rc
            update_rc=$(kv "$res" update_rc); upgrade_rc=$(kv "$res" upgrade_rc)
            pkgs=$(kv "$res" upgraded); newinst=$(kv "$res" newinst); autoremove_rc=$(kv "$res" autoremove_rc)
            reboot=$(kv "$res" reboot); cs_update=$(kv "$res" cs)
            if [ "${upgrade_rc:-1}" -ne 0 ]; then
                log "FAIL: $label -- $pm upgrade failed (rc $upgrade_rc)$snap_hint"
                FAIL_LIST+=("$label: $pm upgrade rc $upgrade_rc$snap_hint"); guest_failed=true
            else
                local note="$pm: ${pkgs:-0} upgraded"
                [ "${newinst:-0}" -gt 0 ] && note+=", $newinst new"
                [ "${update_rc:-0}" -ne 0 ] && { note+=", repo errors"; WARN_LIST+=("$label: apt update errors"); }
                [ "${autoremove_rc:-0}" -ne 0 ] && { note+=", autoremove failed"; }
                [ "$reboot" = yes ] && note+=", reboot pending"
                log "OK: $label -- $note"
                PKG_TOTAL=$((PKG_TOTAL + ${pkgs:-0}))
            fi
        fi
    fi

    # ── Docker stacks ──
    # Probe first: skip guests without Docker, and size the time budget by the number of running stacks.
    local stacks_n=1
    if [ "$do_docker" = true ] && [ "$guest_failed" = false ]; then
        local probe docker_present
        guest_exec "$type" "$id" "$GUEST_PROBE_SCRIPT" 60; rc=$?
        probe=$(<"$GUEST_OUT")
        docker_present=$(kv "$probe" docker)
        if [ -z "$docker_present" ]; then
            log "WARN: $label -- docker probe failed (rc $rc): $(printf '%s' "$probe" | tail -n 1)"
            WARN_LIST+=("$label: docker probe rc $rc")
            do_docker=false
        elif [ "$docker_present" != yes ]; then
            do_docker=false
        else
            stacks_n=$(kv "$probe" stacks); [ "${stacks_n:-0}" -ge 1 ] || stacks_n=1
        fi
    fi
    if [ "$do_docker" = true ] && [ "$guest_failed" = false ]; then
        local script out res
        script="UPD_TIMEOUT=$DOCKER_TIMEOUT"$'\n'"$GUEST_DOCKER_SCRIPT"
        guest_exec "$type" "$id" "$script" $((DOCKER_TIMEOUT * stacks_n + 60)); rc=$?
        out=$(<"$GUEST_OUT")
        res=$(printf '%s\n' "$out" | grep '^##DOCKER' | tail -n 1)
        if [ -z "$res" ]; then
            log_block "$out" 40
            if [ "$rc" -eq 124 ]; then
                log "FAIL: $label -- docker update timed out after ${DOCKER_TIMEOUT}s$snap_hint"
                FAIL_LIST+=("$label: docker timeout$snap_hint"); guest_failed=true
            else
                log "WARN: $label -- docker probe failed (rc $rc): $(printf '%s' "$out" | tail -n 1)"
                WARN_LIST+=("$label: docker probe rc $rc")
            fi
        elif [ "$(kv "$res" present)" = yes ] && [ "$(kv "$res" compose)" != no ]; then
            log_block "$(printf '%s\n' "$out" | grep -v '^##DOCKER')" 80
            local stacks updated errors
            stacks=$(kv "$res" stacks); updated=$(kv "$res" updated); errors=$(kv "$res" errors)
            if [ "${errors:-0}" -gt 0 ]; then
                local failed; failed=$(kv "$res" failed)
                log "FAIL: $label -- docker: $errors of $stacks stack(s) had errors: $failed$snap_hint"
                FAIL_LIST+=("$label: docker $errors/$stacks stacks failed ($failed)$snap_hint"); guest_failed=true
            else
                log "OK: $label -- docker: $stacks stack(s), $updated updated"
                [ "${updated:-0}" -gt 0 ] && DOCKER_LIST+=("$label: $updated/$stacks")
            fi
        elif [ "$(kv "$res" compose)" = no ]; then
            log "WARN: $label -- docker present but no compose plugin, stacks not updated"
            WARN_LIST+=("$label: no docker compose")
        fi
    fi

    run_hook post "$type" "$id" "$label"

    # ── Still alive? ──
    if [ "$(guest_status "$type" "$id")" != running ]; then
        log "WARN: $label -- not running after update, attempting start"
        if [ "$type" = lxc ]; then timeout 120 pct start "$id" >> "$LOG_FILE" 2>&1; else timeout 120 qm start "$id" >> "$LOG_FILE" 2>&1; fi
        if wait_running "$type" "$id" 90; then
            log "WARN: $label -- restarted successfully"
            WARN_LIST+=("$label: died during update, restarted")
        else
            log "FAIL: $label -- down after update and could not be started$snap_hint"
            FAIL_LIST+=("$label: DOWN after update$snap_hint"); guest_failed=true
        fi
    fi

    # Queued even if a Docker stack failed: the package upgrade itself went through.
    [ "$reboot" = yes ] && REBOOT_QUEUE+=("$type|$id|$opts|$label")

    if [ "$guest_failed" = true ]; then
        ((FAILED++)); return 0
    fi
    ((SUCCESS++))
    # Eligible for the community-scripts app update: tagged as such, or it carries the
    # community /usr/bin/update tool. update-apps.sh does not filter an explicit ID list itself.
    if [ "$type" = lxc ] && ! has_opt "$opts" no-apps; then
        case ",$tags," in
            *,community-script,*|*,proxmox-helper-scripts,*) APP_IDS+=("$id") ;;
            *) [ "$cs_update" = yes ] && APP_IDS+=("$id") ;;
        esac
    fi
    return 0
}

# ═══════════════════════════════════════════════════════════════════════
# Community-scripts app updates
# ═══════════════════════════════════════════════════════════════════════

run_app_updates() {
    if [ "$DRY_RUN" = true ]; then
        log "DRY-RUN: would run community-scripts update-apps.sh for: ${APP_IDS[*]:-none}"
        APP_STATUS="dry-run"; return 0
    fi
    if [ ${#APP_IDS[@]} -eq 0 ]; then
        log "APPS: no eligible containers, skipping update-apps.sh"
        APP_STATUS="skipped (no eligible containers)"; return 0
    fi

    local app_log="$LOG_DIR/app-update-$TIMESTAMP.log" tmp rc
    tmp=$(mktemp "${TMPDIR:-/tmp}/update-apps.XXXXXX")
    log "APPS: downloading update-apps.sh"
    if ! curl -fsSL --max-time 60 --retry 3 -o "$tmp" "$APP_UPDATE_URL" \
        || [ ! -s "$tmp" ] || ! head -n 1 "$tmp" | grep -q '^#!'; then
        log "FAIL: could not download a valid update-apps.sh from $APP_UPDATE_URL"
        FAIL_LIST+=("app-updates: download failed")
        APP_STATUS="download failed"; rm -f "$tmp"; return 1
    fi

    log "APPS: running update-apps.sh for $(join_by , "${APP_IDS[@]}")"
    log "APPS: this phase is silent here and can take a long time -- follow it with: tail -f $app_log"
    # Detached from the terminal (setsid), stdin from /dev/null, TERM=dumb: the community
    # script reads its prompts from /dev/tty and even re-takes the foreground process group,
    # so a manual run must look exactly like a cron run to it or it can hang the console.
    run_child env TERM=dumb \
        var_backup="$APP_UPDATE_BACKUP" \
        var_container="$(join_by , "${APP_IDS[@]}")" \
        var_unattended=yes \
        var_skip_confirm=yes \
        var_continue_on_error=yes \
        var_auto_reboot="$APP_UPDATE_REBOOT" \
        timeout -k 60 "$APP_UPDATE_TIMEOUT" bash "$tmp" </dev/null >"$app_log" 2>&1
    rc=$?
    rm -f "$tmp"
    sed -i 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r//g' "$app_log" 2>/dev/null

    # Summary table rows: "  <ctid>  <service>  <STATUS>  <details>"
    local ok skipped
    ok=$(grep -cE '^\s+[0-9]+\s+\S+\s+OK\b' "$app_log")
    skipped=$(grep -cE '^\s+[0-9]+\s+\S+\s+SKIPPED\b' "$app_log")

    # Some app updaters stop at a question ("Do you want to continue? (y/N)"). With no
    # terminal they fail at once instead of hanging. That is not a broken update, it is a
    # decision a human must make once, so report it separately with the command to run.
    local manual_ids
    manual_ids=" $(awk '
        /Updating container [0-9]+/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/) id = $i; ask = 0 }
        /read -r?p |\(y\/N\)|\(Y\/n\)|\[y\/N\]|\[Y\/n\]|interactive/ { ask = 1 }
        /failed for container [0-9]+/ { if (ask) print id; ask = 0 }
    ' "$app_log" | sort -u | tr '\n' ' ')"

    local id name status details manual_n=0 fail_n=0 manual_names="" fail_names=""
    while read -r id name status details; do
        case "$status:$details" in
            ERROR:*"missing service name"*)
                log "APPS: $id is not a community-scripts container, ignoring"; continue ;;
            SKIPPED:*interactive*) ;;
            SKIPPED:*)
                WARN_LIST+=("$name ($id): app update skipped: $details"); continue ;;
            FAILED:*|RESTORED:*|ERROR:*) ;;
            *) continue ;;
        esac
        if [ "$status" = SKIPPED ] || [[ "$manual_ids" == *" $id "* ]]; then
            manual_n=$((manual_n + 1)); manual_names+="${manual_names:+, }$name($id)"
            WARN_LIST+=("$name ($id): app update asks a question, run it once by hand: pct exec $id -- update")
        else
            fail_n=$((fail_n + 1)); fail_names+="${fail_names:+, }$name($id)${details:+ [$details]}"
        fi
    done < <(grep -E '^\s+[0-9]+\s+\S+\s+(FAILED|RESTORED|ERROR|SKIPPED)\b' "$app_log")
    local manual_note=""
    [ "$manual_n" -gt 0 ] && manual_note=", $manual_n need a manual run ($manual_names)"

    if [ "$rc" -eq 124 ]; then
        APP_STATUS="timed out after ${APP_UPDATE_TIMEOUT}s"
        FAIL_LIST+=("app-updates: timeout")
        log "FAIL: update-apps.sh timed out (see $app_log)"
    elif [ "$rc" -eq 234 ]; then
        APP_STATUS="no community-script containers"
        log "APPS: no containers matched (exit 234)"
    elif [ "$fail_n" -gt 0 ]; then
        APP_STATUS="$ok OK, $fail_n failed ($fail_names)$manual_note"
        FAIL_LIST+=("app-updates: $fail_names")
        log "FAIL: update-apps.sh -- $APP_STATUS (see $app_log)"
    elif [ "$rc" -ne 0 ]; then
        APP_STATUS="exit $rc, $ok OK$manual_note"
        FAIL_LIST+=("app-updates: exit $rc")
        log "FAIL: update-apps.sh exited $rc (see $app_log)"
    else
        APP_STATUS="$ok OK$manual_note"
        [ "$ok" -eq 0 ] && [ "$manual_n" -eq 0 ] && APP_STATUS="nothing to update"
        [ "$skipped" -gt "$manual_n" ] && APP_STATUS+=", $((skipped - manual_n)) skipped"
        log "APPS: $APP_STATUS"
    fi
}

# ═══════════════════════════════════════════════════════════════════════
# PVE host
# ═══════════════════════════════════════════════════════════════════════

host_reboot_pending() {
    [ -f /var/run/reboot-required ] && return 0
    local newest running pinned=""
    running=$(uname -r)
    # A kernel pinned with proxmox-boot-tool is the one that should be running, not the newest.
    if command -v proxmox-boot-tool >/dev/null 2>&1; then
        pinned=$(proxmox-boot-tool kernel list 2>/dev/null | awk '/^Pinned kernel/ { getline; if ($0 !~ /^None/ && NF) print $1; exit }')
    fi
    if [ -n "$pinned" ]; then
        [ "$pinned" != "$running" ]; return
    fi
    newest=$(for f in /boot/vmlinuz-*; do [ -e "$f" ] && echo "${f#/boot/vmlinuz-}"; done | sort -V | tail -n 1)
    [ -n "$newest" ] && [ "$newest" != "$running" ]
}

# AUTO_REBOOT_HOST: only when every running guest will come back on its own.
plan_host_reboot() {
    local inventory id type name status rest cfg missing=""
    inventory=$(discover_guests) || { WARN_LIST+=("PVE host reboot skipped: could not re-read the inventory"); return 1; }
    while IFS='|' read -r id type name status rest; do
        [ -n "$id" ] && [ "$status" = running ] || continue
        if [ "$type" = lxc ]; then cfg=$(timeout 30 pct config "$id" 2>/dev/null); else cfg=$(timeout 30 qm config "$id" 2>/dev/null); fi
        printf '%s\n' "$cfg" | grep -q '^onboot: 1' || missing+="${missing:+, }${name:-$type} ($id)"
    done <<< "$inventory"
    if [ -n "$missing" ]; then
        log "WARN: PVE host reboot skipped -- running guests without 'Start at boot': $missing"
        WARN_LIST+=("PVE host reboot skipped, these running guests lack 'Start at boot': $missing")
        return 1
    fi
    if ! wait_for_backups; then
        log "WARN: PVE host reboot skipped -- a backup is still running"
        WARN_LIST+=("PVE host reboot skipped: backup running")
        return 1
    fi
    crontab -l 2>/dev/null | grep -q -- '--after-reboot' \
        || WARN_LIST+=("nobody checks that all guests come back: add '@reboot $SCRIPT_DIR/pve-updater.sh --after-reboot' to the crontab")
    printf '%s\n' "$inventory" | awk -F'|' '$4=="running"' > "$EXPECTED_FILE"
    HOST_REBOOT=true
}

# Pending reboots come last. If the host reboots anyway, the guests go down only once.
run_reboots() {
    [ "$DRY_RUN" = false ] || return 0
    if [ "$AUTO_REBOOT_HOST" = true ] && [ "$HOST_REBOOT_PENDING" = true ] && [ -z "$ONLY_IDS" ] && plan_host_reboot; then
        REBOOT_LIST=()
        return 0
    fi
    local entry type id opts label allow
    for entry in "${REBOOT_QUEUE[@]}"; do
        IFS='|' read -r type id opts label <<< "$entry"
        allow="$AUTO_REBOOT_LXC"; [ "$type" = vm ] && allow="$AUTO_REBOOT_VM"
        if [ "$allow" != true ]; then REBOOT_LIST+=("$label"); continue; fi
        [ "$type" = vm ] && vm_prepare "$id" "$opts"
        reboot_guest "$type" "$id" "$label"
    done
}

# --after-reboot: Proxmox does not retry a guest that failed to start at boot (NAS not mounted yet, …).
after_reboot() {
    [ -f "$EXPECTED_FILE" ] || return 0   # not a reboot of ours
    local waited=0 id type name rest label
    # pve-guests.service becomes active once "start at boot" has been through all guests
    while { ! systemctl is-active -q pve-guests.service || pgrep -f ':startall:' >/dev/null; } && [ "$waited" -lt 1200 ]; do sleep 10; waited=$((waited + 10)); done
    while IFS='|' read -r id type name rest; do
        label="$name ($id)"
        [ "$(guest_status "$type" "$id")" = running ] && continue
        log "WARN: $label -- not running after the host reboot, starting it"
        if [ "$type" = lxc ]; then timeout 120 pct start "$id"; else timeout 120 qm start "$id"; fi >> "$LOG_FILE" 2>&1 </dev/null 9>&-
        if wait_running "$type" "$id" 90; then WARN_LIST+=("$label"); else FAIL_LIST+=("$label"); fi
    done < "$EXPECTED_FILE"
    rm -f "$EXPECTED_FILE"
    if [ ${#FAIL_LIST[@]} -gt 0 ]; then
        log "FAIL: still down after the host reboot: $(join_by ', ' "${FAIL_LIST[@]}")"
        ntfy_send "Proxmox: guests DOWN after reboot" 5 "rotating_light" "Could not be started: $(join_by ', ' "${FAIL_LIST[@]}")${WARN_LIST[*]:+$'\n'Started on the second try: $(join_by ', ' "${WARN_LIST[@]}")}"
        return 1
    elif [ ${#WARN_LIST[@]} -gt 0 ]; then
        ntfy_send "Proxmox: guests started late" 3 "warning" "Did not start at boot, running now: $(join_by ', ' "${WARN_LIST[@]}")"
    fi
    log "OK: all guests that ran before the reboot are running"
}

backup_running() {
    # manual `vzdump` CLI runs, or scheduled backups (pvescheduler workers named "task UPID:…:vzdump:…")
    pgrep -x vzdump >/dev/null 2>&1 || pgrep -f 'UPID:[^:]*:[^:]*:[^:]*:[^:]*:vzdump:' >/dev/null 2>&1
}

wait_for_backups() {
    command -v pgrep >/dev/null 2>&1 || return 0
    local waited=0
    while backup_running; do
        if [ "$waited" -ge "$BACKUP_WAIT_MAX" ]; then return 1; fi
        [ "$waited" -eq 0 ] && log "PVE: a vzdump backup is running, waiting up to ${BACKUP_WAIT_MAX}s"
        sleep 30; waited=$((waited + 30))
    done
    return 0
}

update_pve_host() {
    log "PVE: checking host for updates"
    if [ "$DRY_RUN" = true ]; then
        local n; n=$(apt-get -s -q dist-upgrade 2>/dev/null | grep -c '^Inst ')
        PVE_STATUS="dry-run ($n upgradable per last apt update)"
        log "DRY-RUN: PVE host -- $PVE_STATUS"; return 0
    fi

    local free_mb
    free_mb=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "$free_mb" ] && [ "$free_mb" -lt "$HOST_MIN_FREE_MB" ]; then
        PVE_STATUS="SKIPPED: only ${free_mb} MB free on / (HOST_MIN_FREE_MB=$HOST_MIN_FREE_MB)"
        FAIL_LIST+=("PVE host: low disk"); log "FAIL: PVE host -- $PVE_STATUS"; return 1
    fi
    if ! wait_for_backups; then
        PVE_STATUS="skipped: backup still running after ${BACKUP_WAIT_MAX}s"
        WARN_LIST+=("PVE host: $PVE_STATUS"); log "WARN: PVE host -- $PVE_STATUS"; return 1
    fi

    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    local apt_opts=(-o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef -o DPkg::Lock::Timeout=300)
    local update_warn=""
    if ! run_child timeout "$APT_TIMEOUT" apt-get -q update </dev/null >>"$LOG_FILE" 2>&1; then
        update_warn=", repo errors"
        WARN_LIST+=("PVE host: apt update errors (enterprise repo without subscription?)")
        log "WARN: PVE host -- apt-get update reported errors, continuing"
    fi

    # Simulate first: count, and refuse if core Proxmox packages would be removed.
    local sim sim_rc n_inst removals
    sim=$(apt-get -s -q "${apt_opts[@]}" dist-upgrade 2>&1); sim_rc=$?
    if [ "$sim_rc" -ne 0 ]; then
        PVE_STATUS="FAILED: dist-upgrade simulation failed (broken dependencies?)"
        log_block "$sim" 20
        FAIL_LIST+=("PVE host: apt simulation failed"); log "FAIL: PVE host -- $PVE_STATUS"; return 1
    fi
    n_inst=$(printf '%s\n' "$sim" | grep -c '^Inst ')
    removals=$(printf '%s\n' "$sim" | awk '/^Remv /{print $2}' | grep -E '^(proxmox-ve|pve-manager|pve-cluster|qemu-server|pve-container|pve-firewall|pve-ha-manager|proxmox-default-kernel|zfsutils-linux|zfs-initramfs|libpve-|corosync|proxmox-backup-client)' | paste -sd, -)
    if [ -n "$removals" ]; then
        PVE_STATUS="REFUSED: dist-upgrade would remove core packages ($removals) -- fix repos/deps manually"
        FAIL_LIST+=("PVE host: would remove $removals"); log "FAIL: PVE host -- $PVE_STATUS"; return 1
    fi

    if [ "$n_inst" -eq 0 ]; then
        PVE_STATUS="already up to date$update_warn"
        host_reboot_pending && { PVE_STATUS+=" -- REBOOT PENDING"; REBOOT_LIST+=("PVE host"); HOST_REBOOT_PENDING=true; }
        log "PVE: $PVE_STATUS"; return 0
    fi

    log "PVE: $n_inst package(s) to upgrade -- installing: $(printf '%s\n' "$sim" | awk '/^Inst /{print $2}' | paste -sd' ' -)"
    if run_child timeout "$APT_TIMEOUT" apt-get -y -q "${apt_opts[@]}" dist-upgrade </dev/null >>"$LOG_FILE" 2>&1; then
        PVE_STATUS="$n_inst upgraded$update_warn"
        if [ "$APT_AUTOREMOVE" = true ]; then
            run_child timeout "$APT_TIMEOUT" apt-get -y -q "${apt_opts[@]}" autoremove </dev/null >>"$LOG_FILE" 2>&1 || log "WARN: PVE host -- autoremove failed"
        fi
        if host_reboot_pending; then
            PVE_STATUS+=" -- REBOOT PENDING"; REBOOT_LIST+=("PVE host"); HOST_REBOOT_PENDING=true
        fi
    else
        PVE_STATUS="FAILED: apt dist-upgrade exited non-zero -- check log"
        FAIL_LIST+=("PVE host: dist-upgrade failed")
    fi
    log "PVE: $PVE_STATUS"
}

# ═══════════════════════════════════════════════════════════════════════
# Notification
# ═══════════════════════════════════════════════════════════════════════

ntfy_send() {
    local title="$1" priority="$2" tags="$3" body="${4:0:3900}"   # ntfy default message limit is 4096 bytes
    [ "$NTFY_ENABLED" = true ] || return 0
    local -a auth=()
    [ -n "$NTFY_TOKEN" ] && auth=(-H "Authorization: Bearer $NTFY_TOKEN")
    if curl -s --max-time 20 --retry 3 --retry-delay 10 --retry-connrefused "${auth[@]}" \
        -H "Title: $title" -H "Priority: $priority" -H "Tags: $tags" \
        --data-binary "$body" "$NTFY_URL/$NTFY_TOPIC" > /dev/null 2>&1; then
        log "NTFY: notification sent"
    else
        log "WARN: failed to send ntfy notification (curl exit $?)"
    fi
}

send_summary() {
    local duration=$(( $(date +%s) - START_TIME ))
    local priority=3 tags="package,white_check_mark" title="Proxmox Updates Complete"
    local n_fail=${#FAIL_LIST[@]}
    if [ "$n_fail" -gt 0 ]; then
        priority=4; tags="package,warning"; title="Proxmox Updates -- $n_fail Failed"
    elif [ "$DRY_RUN" = true ]; then
        title="Proxmox Updates (dry run)"
    fi

    local msg="Updated: $SUCCESS / $TOTAL"
    [ "$DRY_RUN" = true ] && msg="Would update: $PLANNED / $TOTAL"
    [ "$PKG_TOTAL" -gt 0 ] && msg+=" ($PKG_TOTAL pkgs)"
    [ "$SKIPPED" -gt 0 ] && msg+="  |  Skipped: $SKIPPED"
    [ "$n_fail" -gt 0 ]            && msg+=$'\n'"Failed: $(join_by '; ' "${FAIL_LIST[@]}")"
    [ ${#WARN_LIST[@]} -gt 0 ]     && msg+=$'\n'"Warnings: $(join_by '; ' "${WARN_LIST[@]}")"
    [ ${#REBOOT_LIST[@]} -gt 0 ]   && msg+=$'\n'"Reboot pending (not done automatically): $(join_by ', ' "${REBOOT_LIST[@]}")"
    [ ${#REBOOTED_LIST[@]} -gt 0 ] && msg+=$'\n'"Rebooted: $(join_by ', ' "${REBOOTED_LIST[@]}")"
    [ ${#DOCKER_LIST[@]} -gt 0 ]   && msg+=$'\n'"Docker updated: $(join_by ', ' "${DOCKER_LIST[@]}")"
    if [ ${#SKIP_LIST[@]} -gt 0 ] || [ "$STOPPED" -gt 0 ]; then
        local sk=""
        [ "$STOPPED" -gt 0 ] && sk="$STOPPED stopped"
        [ ${#SKIP_LIST[@]} -gt 0 ] && sk+="${sk:+; }$(join_by '; ' "${SKIP_LIST[@]}")"
        msg+=$'\n'"Skipped: $sk"
    fi
    [ -n "$APP_STATUS" ] && msg+=$'\n'"App updates: $APP_STATUS"
    msg+=$'\n'"PVE host: $PVE_STATUS"
    [ -n "$POOL_STATUS" ] && msg+=$'\n'"Thin pool: $POOL_STATUS"
    [ "$HOST_REBOOT" = true ] && msg+=" -- REBOOTING in 1 minute (AUTO_REBOOT_HOST)"
    msg+=$'\n'"Duration: $((duration / 60))m $((duration % 60))s"

    ntfy_send "$title" "$priority" "$tags" "$msg"
}

# ═══════════════════════════════════════════════════════════════════════
# Housekeeping
# ═══════════════════════════════════════════════════════════════════════

cleanup_old_logs() {
    find "$LOG_DIR" -name "update-*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
    find "$LOG_DIR" -name "app-update-*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
    find /usr/local/community-scripts/update_apps -name "*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
    local cron_log="$LOG_DIR/cron.log"
    if [ -f "$cron_log" ] && [ "$(stat -c '%s' "$cron_log" 2>/dev/null || echo 0)" -gt 2000000 ]; then
        tail -n 2000 "$cron_log" > "$cron_log.tmp" && mv "$cron_log.tmp" "$cron_log"
    fi
}

print_inventory() {
    local inventory="$1"
    printf '%-6s %-4s %-24s %-8s %-28s %s\n' ID TYPE NAME STATUS TAGS PLAN
    while IFS='|' read -r id type name status tags lock template; do
        [ -z "$id" ] && continue
        in_only_filter "$id" || continue
        local plan="" opts
        opts=$(guest_options "$id" "$tags")
        if [ "$template" = 1 ]; then plan="template (ignored)"
        elif has_opt "$opts" skip; then plan="skip (disabled)"
        elif [ "$status" != running ]; then plan="skip (not running)"
        elif [ -n "$lock" ]; then plan="locked ($lock)"
        else
            EXEC_METHOD=""
            if [ "$type" = vm ]; then
                if vm_prepare "$id" "$opts"; then plan="via $EXEC_METHOD${EXEC_IP:+ $EXEC_IP}: "; else plan="$VM_REASON"; fi
            fi
            if [ "$type" = lxc ] || [ -n "$EXEC_METHOD" ]; then
                local probe pm docker stacks
                guest_exec "$type" "$id" "$GUEST_PROBE_SCRIPT" 60
                probe=$(<"$GUEST_OUT")
                pm=$(kv "$probe" pm); docker=$(kv "$probe" docker); stacks=$(kv "$probe" stacks)
                [ "$pm" = none ] && pm="no-apt/apk"
                has_opt "$opts" no-apt || plan+="${pm:-probe-failed} "
                if [ "$docker" = yes ] && [ "$UPDATE_DOCKER" = true ] && ! has_opt "$opts" no-docker; then plan+="docker($stacks) "; fi
                has_opt "$opts" no-snapshot || [ "$SNAPSHOT_BEFORE_UPDATE" != true ] || plan+="snapshot"
            fi
        fi
        printf '%-6s %-4s %-24s %-8s %-28s %s\n' "$id" "$type" "${name:0:24}" "$status" "${tags:0:28}" "${plan% }"
    done <<< "$inventory"
}

# ═══════════════════════════════════════════════════════════════════════
# Main
# ═══════════════════════════════════════════════════════════════════════

main() {
    local inventory
    if [ "$LIST_ONLY" = true ]; then
        inventory=$(discover_guests) || die "could not discover guests via pvesh (is this a PVE host?)"
        print_inventory "$inventory"
        RUN_COMPLETED=true
        return 0
    fi

    mkdir -p "$LOG_DIR" "$HOOKS_DIR"
    acquire_lock
    if [ "$AFTER_REBOOT" = true ]; then after_reboot; return; fi
    trap on_exit EXIT
    trap on_term TERM INT
    start_watchdog
    [ "$DRY_RUN" = false ] && cleanup_old_logs
    ln -sfn "$LOG_FILE" "$LOG_DIR/latest.log" 2>/dev/null || true

    log "════════════════════════════════════════════════════"
    log "  PVE Updater started  $(date '+%Y-%m-%d %H:%M:%S')  node: $NODE"
    [ "$DRY_RUN" = true ] && log "  *** DRY RUN -- no changes will be made ***"
    [ -n "$ONLY_IDS" ] && log "  only: $ONLY_IDS"
    [ "$NTFY_ENABLED" = false ] && log "  (ntfy notifications disabled)"
    log "════════════════════════════════════════════════════"

    inventory=$(discover_guests) || { log "FAIL: could not discover guests via pvesh"; exit 1; }
    log "Discovered $(printf '%s\n' "$inventory" | grep -c .) guest(s) on $NODE"
    check_pool "$inventory" || { inventory=""; UPDATE_APPS=false; }

    while IFS='|' read -r id type name status tags lock template; do
        [ -z "$id" ] && continue
        [ "$template" = 1 ] && continue
        process_guest "$id" "$type" "$name" "$status" "$tags" "$lock" 0
    done <<< "$inventory"

    if [ ${#DEFERRED[@]} -gt 0 ]; then
        log "Retrying ${#DEFERRED[@]} locked guest(s)"
        inventory=$(discover_guests) || inventory=""
        local did
        for did in "${DEFERRED[@]}"; do
            local line
            line=$(printf '%s\n' "$inventory" | grep "^$did|" | head -n 1)
            if [ -z "$line" ]; then
                log "SKIP: $did -- disappeared from inventory"; SKIP_LIST+=("$did: gone"); ((SKIPPED++)); continue
            fi
            IFS='|' read -r id type name status tags lock template <<< "$line"
            process_guest "$id" "$type" "$name" "$status" "$tags" "$lock" 1
        done
    fi

    if [ "$NO_APPS" = true ]; then
        APP_STATUS="skipped (--no-apps)"
        log "APPS: skipped (--no-apps)"
    elif [ "$UPDATE_APPS" = true ]; then
        run_app_updates
    fi

    if [ "$NO_HOST" = true ]; then
        PVE_STATUS="skipped (--no-host)"
        log "PVE: host update skipped (--no-host)"
    elif [ "$UPDATE_PVE_HOST" = true ]; then
        update_pve_host
    else
        PVE_STATUS="skipped (disabled in settings)"
        log "PVE: host update skipped (disabled in settings.conf)"
    fi

    run_final_pass
    run_reboots

    log ""
    log "════════════════════════════════════════════════════"
    log "  SUMMARY"
    if [ "$DRY_RUN" = true ]; then
        log "  Guests: $TOTAL  |  Would update: $PLANNED  |  Failed: $FAILED  |  Skipped: $SKIPPED ($STOPPED stopped)"
    else
        log "  Guests: $TOTAL  |  OK: $SUCCESS  |  Failed: $FAILED  |  Skipped: $SKIPPED ($STOPPED stopped)  |  Packages: $PKG_TOTAL"
    fi
    [ ${#FAIL_LIST[@]} -gt 0 ]     && log "  Failures: $(join_by '; ' "${FAIL_LIST[@]}")"
    [ ${#WARN_LIST[@]} -gt 0 ]     && log "  Warnings: $(join_by '; ' "${WARN_LIST[@]}")"
    [ ${#SKIP_LIST[@]} -gt 0 ]     && log "  Skipped: $(join_by '; ' "${SKIP_LIST[@]}")"
    [ ${#REBOOT_LIST[@]} -gt 0 ]   && log "  Reboot pending: $(join_by ', ' "${REBOOT_LIST[@]}")"
    [ ${#REBOOTED_LIST[@]} -gt 0 ] && log "  Rebooted: $(join_by ', ' "${REBOOTED_LIST[@]}")"
    [ ${#DOCKER_LIST[@]} -gt 0 ]   && log "  Docker updated: $(join_by ', ' "${DOCKER_LIST[@]}")"
    [ -n "$APP_STATUS" ]           && log "  App updates: $APP_STATUS"
    log "  PVE host: $PVE_STATUS"
    [ -n "$POOL_STATUS" ] && log "  Thin pool: $POOL_STATUS"
    log "  Log: $LOG_FILE"
    log "════════════════════════════════════════════════════"

    send_summary
    RUN_COMPLETED=true

    if [ "$HOST_REBOOT" = true ]; then
        log "PVE: rebooting the host in 1 minute (AUTO_REBOOT_HOST=true); cancel with: shutdown -c"
        shutdown -r +1 "pve-updater: rebooting into the updated kernel" >> "$LOG_FILE" 2>&1 \
            || log "WARN: PVE host -- shutdown command failed"
    fi
    log "Done."
    [ ${#FAIL_LIST[@]} -eq 0 ]
}

main
