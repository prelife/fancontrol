# Makefile - convenience wrapper around install.sh / uninstall.sh / tests
#
#   make install     sudo install, enable, start, verify
#   make check       syntax + shellcheck + systemd unit verification
#   make test        run the hardware verification suite
#   make status      show applied state, fan RPM, temperatures
#   make logs        follow the journal
#   make release     hand the fans back to iDRAC automatic
#   make uninstall   remove everything (fans released first)

SERVICE  ?= dell-fan-ctl
BIN      ?= /usr/local/bin/dell-fan-ctl
SUDO     ?= sudo

.PHONY: install install-nostart dryrun uninstall check test status logs release help

help:
	@sed -n '2,11p' Makefile

install:
	$(SUDO) ./install.sh

install-nostart:
	$(SUDO) ./install.sh --no-start

dryrun:
	$(SUDO) ./install.sh --dry-run

test:
	$(SUDO) ./tests/verify.sh

check:
	@bash -n bin/dell-fan-ctl install.sh uninstall.sh tests/verify.sh && echo "bash syntax: ok"
	@command -v shellcheck >/dev/null 2>&1 \
	  && shellcheck -S warning bin/dell-fan-ctl install.sh uninstall.sh \
	  || echo "shellcheck: not installed, skipped"
	@systemd-analyze verify etc/systemd/system/$(SERVICE).service 2>&1 \
	  | grep -F '$(SERVICE).service' \
	  && echo "unit: PROBLEMS" || echo "systemd unit: ok"

status:
	$(SUDO) $(BIN) status

logs:
	$(SUDO) journalctl -u $(SERVICE) -f

release:
	$(SUDO) $(BIN) auto

uninstall:
	$(SUDO) ./uninstall.sh
