#!/usr/bin/env bash
#
# install.sh - one-shot installer for dell-fan-ctl on Ubuntu / Debian
#
#   sudo ./install.sh              install, enable, start, verify
#   sudo ./install.sh --dry-run    show what would happen
#   sudo ./install.sh --no-start   install but leave the service stopped
#   sudo ./install.sh --force-config   overwrite /etc/default/dell-fan-ctl
#   sudo ./install.sh --no-deps    do not apt-get install ipmitool
#   sudo ./install.sh --uninstall  remove everything (fans -> iDRAC automatic)
#
# Network is needed ONLY to apt-get install ipmitool on a box that lacks it.
# After that the running controller needs nothing external, ever.
#
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_SRC="$SRC/bin/dell-fan-ctl"
DEF_SRC="$SRC/etc/default/dell-fan-ctl"
UNIT_SRC="$SRC/etc/systemd/system/dell-fan-ctl.service"

BIN_DST=/usr/local/bin/dell-fan-ctl
DEF_DST=/etc/default/dell-fan-ctl
UNIT_DST=/etc/systemd/system/dell-fan-ctl.service
SERVICE=dell-fan-ctl
MODULES_LOAD=/etc/modules-load.d/dell-ipmi.conf

DRY=0 START=1 FORCE_CONFIG=0 GET_DEPS=1
for a in "$@"; do
  case "$a" in
    --dry-run)      DRY=1 ;;
    --no-start)     START=0 ;;
    --force-config) FORCE_CONFIG=1 ;;
    --no-deps)      GET_DEPS=0 ;;
    --uninstall)    exec "$SRC/uninstall.sh" ;;
    -h|--help)      sed -n '3,14p' "$0"; exit 0 ;;
    *) echo "unknown option: $a (try --help)" >&2; exit 2 ;;
  esac
done

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok()   { printf '    \033[32mok\033[0m     %s\n' "$*"; }
warn() { printf '    \033[33mwarn\033[0m   %s\n' "$*"; }
bad()  { printf '    \033[31mFAIL\033[0m   %s\n' "$*"; }
run()  { if [ "$DRY" = 1 ]; then echo "    DRY: $*"; else "$@"; fi; }

# ---------------------------------------------------------------- preflight
[ "$(id -u)" = 0 ] || { echo "run as root:  sudo $0 $*" >&2; exit 1; }

for f in "$BIN_SRC" "$DEF_SRC" "$UNIT_SRC"; do
  [ -r "$f" ] || { echo "missing $f - run this from inside the repo" >&2; exit 1; }
done

VEND="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || echo unknown)"
PROD="$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo unknown)"
say "host: $VEND $PROD"
case "$VEND" in
  *[Dd]ell*) ok "Dell system detected" ;;
  *) bad "$VEND is not Dell - these raw 0x30 fan commands are Dell-private"
     echo "      (uninstall other fan control first; then re-run with ALLOW_NON_DELL=1 in $DEF_DST)"
     exit 1 ;;
esac

if ! bash -n "$BIN_SRC"; then bad "installer script failed syntax check"; exit 1; fi
ok "syntax of dell-fan-ctl is valid"

# ------------------------------------------------------------------ deps
if ! command -v ipmitool >/dev/null 2>&1; then
  if [ "$GET_DEPS" = 1 ]; then
    say "installing ipmitool"
    export DEBIAN_FRONTEND=noninteractive
    run apt-get update -qq
    run apt-get install -y -qq ipmitool
    command -v ipmitool >/dev/null 2>&1 || { bad "ipmitool still missing"; exit 1; }
    ok "ipmitool $(ipmitool -V 2>&1 | awk '{print $3}')"
  else
    bad "ipmitool missing and --no-deps given"; exit 1
  fi
else
  ok "ipmitool already present ($(ipmitool -V 2>&1 | awk '{print $3}'))"
fi

if command -v nvidia-smi >/dev/null 2>&1; then
  ok "nvidia-smi found - GPU temperature will drive the loop"
else
  warn "no nvidia-smi - falling back to CPU + exhaust only (fine for CPU-only boxes)"
fi

# --------------------------------------------------- IPMI kernel modules
say "IPMI system interface (KCS)"
run modprobe ipmi_msghandler
run modprobe ipmi_devintf
run modprobe ipmi_si
if [ "$DRY" = 0 ]; then
  printf 'ipmi_msghandler\nipmi_devintf\nipmi_si\n' > "$MODULES_LOAD"
fi
ok "module autoload pinned in $MODULES_LOAD"

if [ "$DRY" = 0 ]; then
  for i in 1 2 3 4 5 6 7 8 9 10; do [ -e /dev/ipmi0 ] && break; sleep 1; done
fi
if [ -e /dev/ipmi0 ]; then
  ok "/dev/ipmi0 present"
else
  bad "/dev/ipmi0 absent - iDRAC System Interface may be disabled in BIOS"
  echo "      BIOS: System BIOS -> iDRAC Settings -> IPMI -> System Interface"
  exit 1
fi

# a real round-trip before we touch anything
if [ "$DRY" = 0 ]; then
  if ipmitool -I open mc info >/dev/null 2>&1; then
    ok "KCS round-trip to iDRAC succeeded"
  else
    bad "no answer over KCS - is another IPMI consumer (OMSA/srvadmin) holding it?"
    echo "      try:  ipmitool -I open mc info"
    exit 1
  fi
fi

# --------------------------------------------------- release any old setup
if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
  say "stopping a running $SERVICE so it releases the IPMI lock"
  systemctl stop "$SERVICE"
fi
# Warn about anything else that could write fan setpoints behind our back.
# Detection is generic on purpose: competing controllers are usually ad-hoc
# scripts, cron jobs or vendor agents, not files with predictable names.
found_other=0
for unit in $(systemctl list-unit-files --no-legend --no-pager 2>/dev/null | awk '{print $1}'); do
  case "$unit" in
    "$SERVICE".*) continue ;;
    *fan*.service|*Fan*.service) warn "other fan unit present: $unit"; found_other=1 ;;
  esac
done
if pgrep -af ipmitool 2>/dev/null | grep -q 'raw 0x30 0x30'; then
  warn "a running process is issuing Dell fan commands:"
  pgrep -af ipmitool | grep '0x30 0x30' | sed 's/^/         /'
  found_other=1
fi
# No match is the normal case, and grep exits 1 on no match. Under pipefail that
# makes the pipeline fail, the assignment inherit the failure, and set -e abort the
# installer here - after the KCS round-trip, before anything is installed. Keep the
# `|| true`; without it a clean box installs nothing and reports no error.
OTHER_CRON=$(grep -rl '0x30 0x30' /etc/cron.d /etc/crontab /var/spool/cron 2>/dev/null | head -3 || true)
if [ -n "$OTHER_CRON" ]; then
  warn "cron jobs issuing Dell fan commands:"
  echo "$OTHER_CRON" | sed 's/^/         /'
  found_other=1
fi
if pgrep -f 'srvadmin|dataeng|omservicelayer' >/dev/null 2>&1; then
  warn "Dell OMSA is running; its thermal controller will fight this one"
  found_other=1
fi
if [ "$found_other" = 1 ]; then
  echo "    Two controllers writing fan setpoints will oscillate - the last poll wins."
  echo "    Disable the other one, or this service will appear to have no effect."
fi

# ------------------------------------------------------------------ copy
say "installing files"
run install -D -m 0755 "$BIN_SRC" "$BIN_DST"
run install -D -m 0644 "$UNIT_SRC" "$UNIT_DST"

if [ -e "$DEF_DST" ] && [ "$FORCE_CONFIG" = 0 ]; then
  ok "kept your existing $DEF_DST (use --force-config to overwrite)"
else
  [ -e "$DEF_DST" ] && run cp -a "$DEF_DST" "$DEF_DST.bak.$(date +%Y%m%d%H%M%S)"
  run install -D -m 0644 "$DEF_SRC" "$DEF_DST"
  ok "wrote default config to $DEF_DST"
fi

# ---------------------------------------------------- verify + enable
say "unit verification"
if [ "$DRY" = 0 ]; then
  systemd-analyze verify "$UNIT_DST" 2>&1 | grep -F "$UNIT_DST" && \
    { bad "systemd unit has problems"; exit 1; } || ok "unit is clean"
  systemctl daemon-reload
  if [ "$START" = 1 ]; then
    systemctl enable --now "$SERVICE"
    sleep 4
    systemctl is-active --quiet "$SERVICE" && ok "$SERVICE is running" \
      || { bad "$SERVICE failed to start"; journalctl -u "$SERVICE" --no-pager -n 20; exit 1; }
  else
    systemctl disable "$SERVICE" 2>/dev/null || true
    ok "installed, left stopped (--no-start)"
  fi
fi

echo
say "diagnostics"
[ "$DRY" = 0 ] && "$BIN_DST" doctor || echo "    DRY: $BIN_DST doctor"

echo
if [ "$DRY" = 0 ] && [ "$START" = 1 ]; then
  say "what it decided"
  journalctl -u "$SERVICE" --no-pager -n 4 -o cat | sed 's/^/    /'
  echo
  ok "follow it with:  journalctl -u $SERVICE -f"
  ok "fans back to stock:  sudo $BIN_DST auto   (or: sudo systemctl stop $SERVICE)"
fi
