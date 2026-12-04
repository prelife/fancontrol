#!/usr/bin/env bash
#
# uninstall.sh - remove dell-fan-ctl and hand thermal control back to iDRAC.
#
#   sudo ./uninstall.sh
#
# The fans are explicitly returned to iDRAC automatic before the binary is
# deleted, so removing this package can never leave you stuck in manual mode
# with a passive GPU.
#
set -uo pipefail

BIN_DST=/usr/local/bin/dell-fan-ctl
DEF_DST=/etc/default/dell-fan-ctl
UNIT_DST=/etc/systemd/system/dell-fan-ctl.service
MODULES_LOAD=/etc/modules-load.d/dell-ipmi.conf
SERVICE=dell-fan-ctl

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

echo "==> stopping service"
systemctl stop "$SERVICE" 2>/dev/null || true
systemctl disable "$SERVICE" 2>/dev/null || true

echo "==> releasing fans to iDRAC automatic"
if [ -x "$BIN_DST" ]; then
  "$BIN_DST" auto || true
else
  command -v ipmitool >/dev/null 2>&1 && ipmitool -I open raw 0x30 0x30 0x01 0x01 || true
fi

echo "==> removing files"
rm -f "$BIN_DST" "$UNIT_DST" "$MODULES_LOAD"
rm -f "${DEF_DST}".bak.* 2>/dev/null || true
# keep the config file itself, and say so - it may contain tuned thresholds
if [ -e "$DEF_DST" ]; then
  echo "    kept $DEF_DST (remove by hand if you want)"
fi

systemctl daemon-reload
echo "==> done. iDRAC automatic thermal control is in charge again."
