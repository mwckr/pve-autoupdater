#!/usr/bin/env bash
# checks.sh — asserts the behaviour that went wrong in production at least once.
set -u
cd "$(dirname "$0")"
bash make-harness.sh >/dev/null
bad=0
run() { out=$(bash run-test.sh "$@" 2>&1); calls=$(cat state/calls.log); ntfy=$(cat state/ntfy.log); }
has()  { if grep -qE -- "$2" <<< "$1"; then echo "ok    $3"; else echo "FAIL  $3"; bad=1; fi; }
hasnt(){ if grep -qE -- "$2" <<< "$1"; then echo "FAIL  $3"; bad=1; else echo "ok    $3"; fi; }
line() { grep -nE -- "$2" <<< "$1" | head -n 1 | cut -d: -f1; }

# full run, host reboots
export EXTRA_SETTINGS=$'AUTO_REBOOT_LXC=true\nAUTO_REBOOT_HOST=true\nAUTO_REBOOT_VM=true'
sed -i 's/"name":"python-ct","status":"running"/"name":"python-ct","status":"stopped"/' state/inventory.json   # has no onboot
run
has   "$out"   'OK: webserver-deb \(123\) -- apt: 4 upgraded' "VM upgrade survives a restarting guest agent"
has   "$out"   'docker: 1 of 3 stack\(s\) had errors: komodo' "failed Docker stack is named"
has   "$calls" 'pct fstrim 101 --ignore-mountpoints'          "containers are trimmed, bind mounts left out"
has   "$calls" '\[127\] journalctl .*vacuum-size=500M'        "journals are limited"
hasnt "$calls" 'fstrim 108|\[108\]'                           "no-update guest is left alone"
hasnt "$calls" '(pct|qm) reboot'                              "guests are not rebooted separately before a host reboot"
has   "$calls" 'shutdown -r'                                  "host reboots"
has   "$ntfy"  'nobody checks that all guests come back'      "missing @reboot entry is reported"
has   "$(cat sandbox/logs/expected-running)" '^101\|lxc'      "running guests are remembered"
[ "$(line "$calls" 'update-apps')" -lt "$(line "$calls" 'pct fstrim')" ] && [ "$(line "$calls" '\[host\] apt-get -y')" -lt "$(line "$calls" 'pct fstrim')" ] \
    && echo "ok    cleanup runs after apps and host update" || { echo "FAIL  cleanup order"; bad=1; }

# no host reboot: guests reboot at the end, also when only a Docker stack failed
export EXTRA_SETTINGS=$'AUTO_REBOOT_LXC=true'
run --no-host --no-apps
has   "$calls" 'pct reboot 127'   "guest with a failed Docker stack still gets its reboot"
hasnt "$calls" 'pct reboot 104'   "guest whose upgrade failed is not rebooted"
[ "$(line "$calls" 'pct reboot')" -gt "$(line "$calls" 'pct fstrim 127')" ] && echo "ok    reboots come last" || { echo "FAIL  reboot order"; bad=1; }

# low disk
export EXTRA_SETTINGS=""
touch state/clean-helps; run --only 109 --no-host --no-apps
has   "$out" 'OK: pairdrop \(109\)'                "low disk: cleans first, then updates"
rm state/clean-helps;    run --only 109 --no-host --no-apps
has   "$out" 'only 120 MB free on /, refusing'     "low disk: refuses if cleaning was not enough"

# thin pool
echo 96.40 > state/pool; run --no-host
has   "$out"   'thin pool still 96% full'          "full pool: nothing is updated"
hasnt "$calls" '\] apt-get|update-apps'            "full pool: no guest is written to"
echo 70.00 > state/pool-after-trim; run --only 101 --no-host --no-apps
has   "$out"   'POOL: 70% used after trimming'     "full pool: trimming first makes room"
has   "$out"   'OK: audiomuse-ai \(101\)'          "full pool: update continues after trimming"
rm state/pool-after-trim; echo 72.01 > state/pool

# dead services
unit() { printf 'Type=%s\nNRestarts=%s\nId=%s.service\nActiveState=%s\nSubState=%s\n\n' "$@"; }
{ unit simple 0 fine active running; unit simple 31 crashloop active running; unit simple 2 waiting activating auto-restart
  unit oneshot 0 motd-news failed failed; unit idle 9 console-getty active running; unit notify 0 broken failed failed; } > state/services-101
run --only 101,103,127 --no-host --no-apps
has   "$ntfy"  'audiomuse-ai \(101\): service down: crashloop,waiting,broken(;|$)' "failed and crash-looping services are reported, harmless ones are not"
has   "$ntfy"  'komodo-docker \(127\): service down: immich-server-1' "restarting Docker container is reported"
hasnt "$ntfy"  'adguard \(103\): service'          "healthy guest is not mentioned"
EXTRA_SETTINGS="CLEANUP=false" run --only 101 --no-host --no-apps
has   "$ntfy"  'service down: crashloop'           "service check also works with CLEANUP=false"
hasnt "$calls" 'pct fstrim|\] journalctl'                "CLEANUP=false cleans nothing"
rm state/services-101

# after the reboot
echo stopped > state/status-102
EXPECTED=$'101|lxc|audiomuse-ai|running\n102|lxc|radio|running' run --after-reboot
has   "$calls" 'pct start 102'                     "guest that did not come back is started"
hasnt "$calls" 'pct start 101'                     "running guest is left alone"
has   "$ntfy"  'running now: radio \(102\)'        "and reported"
run --after-reboot
hasnt "$ntfy$calls" 'BODY|start'                   "silent when there is nothing to do"

# watchdog: a hanging guest must end the whole run
sed -i '2i [ "${MOCK_CT:-}" = 101 ] \&\& sleep 120' guest-deb/apt-get
export EXTRA_SETTINGS="MAX_RUNTIME=30"; t0=$SECONDS; run --no-host
has   "$ntfy" 'ABORTED'                            "watchdog aborts the run"
hasnt "$out"  'START: radio'                       "watchdog: no further guest is started"
[ $((SECONDS - t0)) -lt 60 ] || { echo "FAIL  watchdog took $((SECONDS - t0))s"; bad=1; }

hasnt "$(cat make-harness.sh | grep 'export PATH')" '/usr/bin' "guests cannot reach real system tools"
bash make-harness.sh >/dev/null
exit "$bad"
