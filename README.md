# dell-r720-ubuntu-fancontrol

Chassis fan control for Dell 12G PowerEdge servers (iDRAC7) on Linux, for
machines carrying **passively-cooled third-party GPUs** (Tesla P40, K80, M40,
M60, similar AIC cards).

Talks to the iDRAC over the **local KCS IPMI interface** (`ipmitool -I open`) —
no iDRAC address, no credentials, no DNS, no network dependency. Control is
unaffected by moving the server to another network, losing DHCP, a wrong static
IP, or both NICs being unplugged.

Two behaviours define it:

- **Adaptive ownership** — iDRAC keeps the fans while the GPU is idle or merely
  cool; this controller takes over only when the GPU is loaded *and* hot, the one
  condition iDRAC cannot observe. Handing back is deliberate: for CPU and chassis
  heat iDRAC is the better controller, so the service is idle most of the time.
- **Smooth output** — continuously interpolated curve plus an asymmetric slew
  limiter (fast up, very slow down), so there are no speed steps.

```bash
sudo ./install.sh        # install, enable, start, verify
```

---

## 1. Quick start

```bash
sudo ./install.sh                     # idempotent
sudo dell-fan-ctl doctor              # drivers, devices, KCS round-trip
sudo dell-fan-ctl status              # applied state, fan RPM, all temperatures
journalctl -u dell-fan-ctl -f         # the loop's decisions
sudo ./tests/verify.sh                # 14 groups / 21 assertions, safe on a busy box
sudo ./uninstall.sh                   # releases fans to iDRAC, then removes files
```

`install.sh` options: `--dry-run`, `--no-start`, `--force-config` (backs up the old
one), `--no-deps`, `--uninstall`. It checks the system vendor, installs `ipmitool`,
loads and pins the `ipmi_*` kernel modules, does a **live KCS round-trip before
writing anything**, warns about competing fan controllers, then installs, enables,
verifies the unit and runs diagnostics.

Requirements: Dell 12G PowerEdge (iDRAC7, firmware 2.x), Linux with `ipmi_si`
available (`/dev/ipmi0` must appear), root, `ipmitool`, optionally `nvidia-smi`.
Network is needed only to install `ipmitool`.

Makefile: `make install | dryrun | test | check | status | logs | release | uninstall`.

Not for 13G+ (R730/R740/…): those expose thermal control through Redfish.

---

## 2. Why KCS, and not `-I lanplus -H <ip>`

The usual recipes reach the iDRAC over the network:

```bash
ipmitool -I lanplus -H 192.168.1.50 -U root -P 'secret' raw 0x30 0x30 0x02 0xff 0x1e
```

Four independent failure modes, all of which fail silently in practice:

| Failure | Mechanism |
|---|---|
| iDRAC address changes | address hardcoded; control dies on renumbering |
| IPMI-over-LAN disabled | UDP/TCP 623 refused — frequently off by default |
| Credential rotation | control dies; nothing reports it until something overheats |
| Secrets | password on disk and in `ps` output on every poll |

KCS is the LPC-bus bridge between host CPU and BMC. No address, no auth surface.

| | `-I open` (KCS) | `-I lanplus -H <ip>` |
|---|---|---|
| Survives network change | yes | no |
| Requires credentials | no | yes |
| Works with NICs unplugged | yes | no |
| Works before network is up | yes | no |
| Requires root on the host | yes | no |
| Reachable from another machine | **no** | yes |

Local-only is the trade-off: run it as a service on the server, reach the server
over SSH as usual.

**Verify there is no network dependency:**

```bash
sudo strace -f -e trace=network /usr/local/bin/dell-fan-ctl once 2>&1 | grep -c AF_INET
# 0   (only AF_UNIX to /dev/log, from logger)
```

Or harder: `ip route del default`, run `once`, then
`ip route replace default via <gw> dev <if>`.

### Transport reference

| Transport | Path | Requires |
|---|---|---|
| `-I open` | host CPU → LPC → BMC (KCS, `/dev/ipmi0`) | root, `ipmi_si` |
| `-I lanplus -H <ip>` | NIC → switch → BMC, RMCP+ UDP 623 | address + user + password + IPMI-over-LAN enabled |
| OS-to-iDRAC pass-through | internal USB NIC `169.254.0.1` ↔ `169.254.0.2` | enabled on both sides |

`169.254.0.1`/`.2` are a fixed link-local pair defined by Dell, not configuration
to invent; `.3` and `.4` are reserved. The device appears as `413c:a102` "iDRAC
Virtual NIC" behind an internal `413c:a001` hub, driven by `cdc_ether`. It gives
the OS a route to the iDRAC's *services* (web, Redfish, SSH) and **is not required
for fan control**. Warning: `ip link set <iface> down` on it can make the virtual
NIC disappear from the USB bus entirely, returning only after the pass-through is
re-applied from the iDRAC side or a host reboot.

`RAC0750` in the iDRAC web UI is an error from that pass-through feature. It is
unrelated to fan control — KCS does not use that interface.

---

## 3. Measured cost on iDRAC7 over KCS

| Operation | Time | Note |
|---|---|---|
| `sdr type temperature` | **1.3 – 1.7 s** | full SDR repository walk |
| `raw 0x30 0x30 ...` fan write | 0.11 s | |
| `nvidia-smi` query | 0.06 s | NVML, no BMC traffic |
| `Get Sensor Reading` (`raw 0x04 0x2D`) | **unsupported** | completion code `0xc7` at both valid request lengths |

That last row decides the design: per-sensor cheap reads are the obvious way to
poll fast, and this BMC does not implement them, so the full SDR walk is the only
read path — ~20× the cost of everything else in the loop. **So the walk is cached
(`SDR_TTL_SEC`) and the GPU is sampled every tick (`TICK_SEC`).**

At `TICK_SEC=5`, `SDR_TTL_SEC=15` (one walk per 3 ticks): KCS channel busy ≈**9 %**,
service ≈1–7 % of one core, zero journal errors. A cold-cache tick measures
1.7–2.0 s, a warm-cache tick ~0.1 s.

**How fast may you poll?** `TICK_SEC=2 / SDR_TTL_SEC=10` → ~13 % of the channel,
fine. `TICK_SEC=1 / SDR_TTL_SEC=2` → the walk saturates most of the channel; the
iDRAC7 BMC is a slow ARM core and you will degrade its web UI, Redfish and any
other monitoring. Below ~one walk per 2 s there is nothing new to see either: fans
and a passive heatsink respond over tens of seconds.

Faster polling is **not** what buys smoothness — that comes from the curve and the
slew limiter, which work at any poll interval. Fast polling only shortens
detection latency, and the cheap GPU path already covers that every tick.

---

## 4. Mode policy — who owns the fans

`MODE_POLICY=adaptive` (default):

| GPU state | Owner | Why |
|---|---|---|
| idle (`< LOAD_OFF_W`) | **iDRAC automatic** | nothing to add |
| loaded, cool (`< GPU_MANUAL_ABOVE`) | **iDRAC automatic** | iDRAC handles CPU/chassis heat competently |
| loaded **and** ≥ `GPU_MANUAL_ABOVE` | **this controller** | the only case iDRAC cannot detect |

The justification is concrete: **iDRAC has no thermal table entry for a
third-party PCIe card and will not ramp the fans for it.** Observed directly:
under sustained load the GPU climbed 50 → 64 °C while fans sat at exactly
5160 RPM and exhaust stayed at 30 °C — the BMC never reacted. Meanwhile
`nvidia-smi` reports no fan on a P40 (`Fan Speed: N/A`): there is nothing local to
speed up, so the chassis fans are the only actuator.

**Hotter means more manual control, not less.** Releasing to iDRAC above a
threshold is correct for CPU heat but wrong for GPU heat: at 88 °C the BMC cannot
see the cause and may cool *less* than we would. So GPU heat ramps our own control
up to `MAX_PCT=100`, and `GPU_CRITICAL` slams to 100 %. CPU or exhaust at/above
`CPU_AUTO_ABOVE` *does* hand over to iDRAC — correct owner for that domain, and it
runs full tilt by itself.

**Hysteresis** prevents the two owners flapping (take over at 65, cool to 64, hand
back, rise to 65 …):

```
enter manual : GPU >= GPU_MANUAL_ABOVE  AND load confirmed for LOAD_ON_SAMPLES ticks
leave manual : GPU <  GPU_MANUAL_BELOW  AND power < LOAD_OFF_W
```

Load is debounced both ways, so a one-tick power blip cannot change ownership.

**`LOAD_OFF_W` has to clear the card's idle draw.** Plenty of passively-cooled
cards sit well above the default 40 W while idle — a Tesla P40 measures 47–49 W.
When idle draw never falls below `LOAD_OFF_W`, the hand-back half can never be
met: the service keeps the fans after the first hot run, iDRAC never gets them
back, and nothing reports it, because every individual decision still looks
correct. `dell-fan-ctl doctor` samples the idle draw and warns — with a suggested
value — when the threshold is unreachable, and flags `LOAD_OFF_W >= LOAD_ON_W`,
which removes the hysteresis outright.

CPUs are covered: control input is `max(CPU1, CPU2, exhaust, GPU)`, and
`CPU_AUTO_ABOVE` (85 °C) is at or before the point where an E5-2600 v1/v2 asserts
PROCHOT (~85–90 °C, Tjmax ~95–96 °C). CPUs also self-protect — worst case is
throttle then shutdown, not silicon damage. The passive GPU has no such fallback,
which is why it drives the design.

---

## 5. Smoothing

**Continuous curve** — `CURVE` anchors joined by linear interpolation, so the
target moves with temperature instead of stepping at breakpoints. First and last
anchors are the low/high clamps; keep it monotonic:

```
CURVE="55:30 65:45 72:60 80:80 88:100"
```

**Asymmetric slew limiter** — noise annoyance is dominated by *change*, not level:

```
RAMP_UP_PCT_PER_S="1.5"      # 30 -> 100% in ~47 s
RAMP_DOWN_PCT_PER_S="0.25"   # 100 -> 30% in ~4.7 min
```

Rising stays responsive (full speed inside a minute; the card cannot go from safe
to dangerous faster). Falling is limited far harder because a slow decay is
inaudible while a fast one is a whoosh.

Two exceptions, both deliberate:

- `GPU_CRITICAL` bypasses the limiter **upward only** — it may delay protection,
  never reduce speed while the card is in danger.
- On taking over from iDRAC, or after a restart, the current fan speed is unknown,
  so the first write goes **straight to target**. Slewing from an unknown value is
  guesswork. Consequence, measured: takeover produced a single-step
  5160 → 8640 RPM jump. If that is too abrupt for you, the fix is to seed the
  current percentage from the last fan RPM seen before takeover so the ramp starts
  where the fans already are.

**Trap worth knowing:** measuring the slew window from the *last write* is wrong.
Because changes inside `APPLY_DEADBAND_PCT` are not written, every suppressed tick
inflates the window and makes the next permitted move **larger** — the limiter
fights the smoothing it exists to provide. The window is a fixed `SLEW_DT_SEC` per
tick, and the tests pin both directions.

---

## 6. Configuration

`/etc/default/dell-fan-ctl`, then `systemctl restart dell-fan-ctl`.
Syntax: quote the value and keep a space before `#` — `FOO="8"# comment` makes
bash run `# comment` as a command substitution.

**Loop cost** (walk is cached, GPU sampled every tick):

| Key | Default | Notes |
|---|---|---|
| `TICK_SEC` | `5` | control loop period |
| `SDR_TTL_SEC` | `15` | how often the expensive iDRAC walk runs |

**Mode policy:**

| Key | Default | Notes |
|---|---|---|
| `MODE_POLICY` | `adaptive` | `always` = own the fans continuously |
| `GPU_MANUAL_ABOVE` | `65` | take over when loaded and GPU at/above this |
| `GPU_MANUAL_BELOW` | `55` | hand back only below this — dead band |
| `LOAD_ON_W` / `LOAD_OFF_W` | `60` / `40` | GPU power counted as loaded / unloaded |
| `LOAD_ON_SAMPLES` / `LOAD_OFF_SAMPLES` | `2` / `3` | ownership debounce |
| `CPU_AUTO_ABOVE` | `85` | CPU or exhaust this hot → iDRAC owns it |
| `GPU_CRITICAL` | `85` | GPU this hot → 100 % at once, bypasses slew |

**Smoothing:**

| Key | Default | Notes |
|---|---|---|
| `CURVE` | `55:30 65:45 72:60 80:80 88:100` | interpolated anchors; first/last are clamps |
| `RAMP_UP_PCT_PER_S` | `1.5` | 30 → 100 % in ~47 s |
| `RAMP_DOWN_PCT_PER_S` | `0.25` | 100 → 30 % in ~4.7 min |
| `SLEW_DT_SEC` | `5` | slew advances per tick, **not** per write |
| `APPLY_DEADBAND_PCT` | `1` | ignore smaller requests |
| `EMA_ALPHA` | `0.4` | GPU temperature smoothing; lower = smoother, slower |
| `REASSERT_SEC` | `120` | re-proclaim setpoint; iDRAC can reclaim control |

**Limits and misc:**

| Key | Default | Notes |
|---|---|---|
| `MIN_PCT` | `30` | hard floor — the 20 % in CPU-only guides is unsafe here |
| `MAX_PCT` | `100` | |
| `HIGH_POWER_W` / `MIN_RAMP_PCT` | `100` / `55` | while the GPU draws ≥100 W, never below 55 % |
| `FAILS_ALLOWED` | `2` | consecutive unreadable passes before releasing |
| `USE_GPU` | `1` | `0` ignores `nvidia-smi` (then iDRAC automatic is used) |
| `ALLOW_NON_DELL` | `0` | raw `netfn 0x30` is Dell-private |
| `IPMI_TIMEOUT` | `20` | per-command timeout |

### Choosing thresholds

- Tesla P40 maximum operating temperature is **93 °C**, with slow-down just under.
  `GPU_AUTO_ABOVE`/`GPU_CRITICAL` default 85 leaves margin.
- **Never** adopt the 20 % floor from Dell fan threads: those are CPU-only advice.
- Sustained >150 W on a passive card: consider `MIN_PCT=40` and accept the noise.
  Silence is cheaper to buy than a board.
- A hot aisle, closed cabinet or blocked bezel all shift these numbers.
- `%`→RPM is **not linear** on this chassis: 30 % ≈ 5160 RPM while 55 % ≈ 8640 RPM.
  That is why the takeover threshold matters acoustically.
- Verify any tuning under real load:
  `journalctl -u dell-fan-ctl -f` plus
  `watch -n5 'nvidia-smi --query-gpu=temperature.gpu,power.draw --format=csv'`.

---

## 7. Operation

```bash
dell-fan-ctl status     # applied state, fan RPM, every temperature in use
dell-fan-ctl doctor     # drivers, devices, KCS round-trip, current decision
dell-fan-ctl selftest   # curve / mode / slew logic, no BMC needed
dell-fan-ctl auto       # release control to iDRAC automatic   <- the safe state
dell-fan-ctl version
sudo systemctl stop dell-fan-ctl
dell-fan-ctl set 60     # fixed speed; daemon must be stopped
```

`status`, `doctor` and `selftest` are read-only and lock-free, so they work while
the daemon runs. `once` and `set` need the daemon stopped, because it re-asserts
its setpoint every `TICK_SEC` and would overwrite a manual value.

State lives in `/run/dell-fan-ctl` (`auto` or `manual:<pct>`).

---

## 8. Safety model

Manual fan control on a server with a 250 W passive accelerator can destroy
hardware, so the bias is strictly one-directional — this project only ever owns
the *reduced-speed* direction, and every failure path returns control to iDRAC
automatic, Dell's own aggressive behaviour:

- Unreadable sensors for `FAILS_ALLOWED` ticks, or no GPU data at all → automatic.
- `ExecStopPost=... auto` fires on clean stop, crash, `SIGKILL` and watchdog
  timeout; `WatchdogSec=180` restarts a wedged loop, which itself releases them.
- `assert_dell` refuses to run when `sys_vendor` is not Dell.
- One `flock` serialises all BMC writes, so two controllers cannot interleave.
- The setpoint is re-asserted every `REASSERT_SEC` because iDRAC can reclaim
  control after firmware events or PCIe population changes.
- The unit **keeps systemd's default dependencies**. Adding `DefaultDependencies=no`
  drops `Conflicts=shutdown.target`, so the service would not stop at power-off and
  the fans could stay in manual across a reboot.

To get out of a bad thermal state at any time:

```bash
sudo /usr/local/bin/dell-fan-ctl auto
sudo ipmitool -I open raw 0x30 0x30 0x01 0x01     # belt and braces
```

---

## 9. IPMI commands decoded

All of these are Dell-private: **netfn `0x30`** is Dell's OEM command space, so
they do nothing on other vendors (hence the vendor check). Documented in Dell
community posts rather than an IPMI spec. Shown over KCS, which needs no address
or password.

```bash
# hand thermal control BACK to iDRAC   (safe / factory state)
ipmitool -I open raw 0x30 0x30 0x01 0x01
# take control away from iDRAC (manual mode)
ipmitool -I open raw 0x30 0x30 0x01 0x00
# set all fans to a percentage   (0x1e = 30 %)
ipmitool -I open raw 0x30 0x30 0x02 0xff 0x1e
#                     ^^^  ^^^  ^^^  ^^^^  ^^^^
#                     |    |    |    |    +-- duty cycle 0x00-0x64
#                     |    |    |    +------- 0xff = every fan; 0x00..0x05 = one fan
#                     |    |    +------------ 0x00 = manual / 0x01 = automatic
#                     |    +----------------- OEM fan-control sub-command
#                     +---------------------- Dell netfn
```

**Order matters:** set manual mode *first*, then the speed. Setting a speed while
in automatic appears to succeed and is then overridden. Percentage → hex:
`printf '0x%02x' 45` → `0x2d`.

```bash
ipmitool -I open sdr type fan            # fan RPM
ipmitool -I open sdr type temperature    # all temperature sensors
ipmitool -I open sdr get "Inlet Temp"    # one sensor, verbose
ipmitool -I open sensor list             # compact
ipmitool -I open mc info                 # BMC liveness + firmware revision
ipmitool -I open chassis status          # power state
ipmitool -I open sel elist               # System Event Log (power faults etc.)
ipmitool -I open user list 1             # IPMI users and privileges
ipmitool -I open lan print 1             # IPMI-over-LAN state, iDRAC IP, MAC
ipmitool -I open channel info 1
```

`Temp` with no name is a CPU socket sensor on 12G, which is why sensors are
classified by elimination: inlet → exhaust → everything else is a CPU.

### iDRAC7 quirks

- **Redfish omits `ReadingC` for temperatures**, and fan `Reading` can be missing
  on the first sample after the BMC has been idle. Parse with `.get()`, never
  `d["ReadingC"]`. SDR over IPMI (used here) is unaffected.
- `/Managers/iDRAC.Embedded.1/Attributes` returns **404** — the attribute tree is
  13G+. Fan control is not exposed via Redfish on this generation at all, which is
  why raw IPMI is the way in.
- The web server stalls badly (20–30 s) on a cold first request and repeated
  session `POST`s make it worse. Use `curl --max-time 60`, warm it with one cheap
  `GET`, and prefer Basic auth over sessions.
- **There is a hardware floor.** Asking for 20 % often still yields ~4800 RPM,
  governed by inlet temperature and PSU requirements. Percentage is not a linear
  RPM mapping; compare relative change, and check that the scatter disappears
  (iDRAC automatic idles unevenly, a working manual setting looks uniform).
- "Read the current fan mode" probes (`0x30 0x30 0x01 0x02`) are not reliably
  implemented. Never probe mode — re-assert your own decision instead.

---

## 10. Verification and tests

```bash
./bin/dell-fan-ctl selftest        # pure logic, no BMC — runs on a laptop
sudo ./tests/verify.sh             # 14 groups / 21 assertions against the real BMC
sudo FORCE=1 ./tests/verify.sh     # also run tests that would lower fan speed
```

`selftest` (23 assertions): curve interpolation at anchors and midpoints, clamping,
**monotonicity** across the range, the whole mode table, and the slew limiter in
both directions plus the emergency bypass.

`verify.sh` drives GPU conditions through a **stub `nvidia-smi`** placed on
`$PATH`, so takeover, emergency, hysteresis and slew are all exercised while the
installed card stays cool — safe to run on a machine that is working. iDRAC
sensors and fan writes are real. The suite reads the live GPU first and skips any
test that would lower fan speed while the card is working, reporting
`passed / failed / skipped`.

Covered: idle→automatic · loaded-cool→automatic · loaded-hot→takeover · slew caps
the rise · emergency bypass to 100 % · hysteresis holds · descent rate · hand-back
· CPU-side heat hands control to iDRAC · decimal `power.draw` survives parsing ·
bad percent rejected · lock contention reported · stop releases fans · zero
`AF_INET`.

---

## 11. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `/dev/ipmi0` absent | `modprobe ipmi_msghandler ipmi_devintf ipmi_si`; `dmesg \| grep -i ipmi`. Still missing → BMC **System Interface disabled in BIOS** (*System BIOS → iDRAC Settings → IPMI → System Interface*) or a blacklist in `/etc/modprobe.d/`. |
| Fan commands accepted but nothing changes | Another IPMI consumer owns the loop — Dell OMSA (`srvadmin`, `dataeng`, `omservicelayer`). Or you set speed while still in automatic (order matters). Or iDRAC reclaimed control — run it as a service so the value is re-asserted. Or you are below the hardware floor. |
| Asked for 20 %, fans at ~4800 RPM | Normal hardware floor. Compare relative change, not absolute. |
| `Unable to establish IPMI v2 / RMCP+ session` | You used `-I lanplus`: **IPMI-over-LAN is disabled** (623 refused). Not a password problem, no network debugging will help. Use `-I open`. |
| `RAC0750` in the web UI | The OS-to-iDRAC pass-through feature. Unrelated to fan control; KCS does not use it. |
| iDRAC web UI hangs, Redfish returns nothing / HTTP 000 | Normal iDRAC7 cold-start stall. `--max-time 60`, warm-up `GET`, Basic auth not sessions. |
| Service won't start / restarts | `journalctl -u dell-fan-ctl -n 50`. Lock held by a stray `once`/`set` → `pkill -f dell-fan-ctl`. `REFUSING: system vendor …` → correct on non-Dell. `FATAL no /dev/ipmi0` → see above. |
| `once` / `set` say the lock is held | By design: `systemctl stop dell-fan-ctl` first. `status`, `doctor`, `selftest` always work. |
| Fans stuck loud after removal | `dell-fan-ctl auto`, or `ipmitool -I open raw 0x30 0x30 0x01 0x01`. A power cycle also returns to automatic. |
| `gpu=0` in the log | No `nvidia-smi`, no driver, or `USE_GPU=0`. With a passive accelerator you have lost the most important signal — check `nvidia-smi` runs as root and the daemon's `PATH` reaches it. |
| Two controllers oscillate | `pgrep -af ipmitool \| grep '0x30 0x30'`; `grep -rl '0x30 0x30' /etc/cron.d /etc/crontab /var/spool/cron`; `systemctl list-units --type=service \| grep -i fan`. Last poll wins — disable the other. |

---

## 12. Results

`selftest` 23/23 · `verify.sh` 21/21 on live hardware · installed files
md5-identical to this repo · zero journal errors over sustained running.

End-to-end on a real sustained load (iDRAC7 `2.65.65.65`, Ubuntu 26.04,
`ipmitool 1.8.19`, Tesla P40), sampled every 5–7 s:

| GPU | Power | Mode | Fan1 |
|---|---|---|---|
| 44–47 °C | 11 W | auto | 5160 |
| 50 → 64 °C | 116–121 W | auto | **5160 (never moved)** |
| 65 °C | 122 W | **takeover → manual 55 %** | 8640 |
| 67–70 °C for 4.5 min | 122 W | manual 55 % | 8640, stable |
| 64 → 55 °C | 13 W | manual 54 → 50 % | slow decay |
| 51 °C | 11 W | **handed back → auto** | 5160 |
| 37–40 °C | 10 W | auto | stable |

Takeover latency **8 s**; hand-back correctly required *both* <55 °C and <40 W;
decay stepped exactly one percent per ~6 s tick — the 0.25 %/s limit under a
target that was falling much faster, which simulation could not demonstrate.

The "never moved" row is the point of the project: iDRAC let a P40 climb 14 °C
under load without touching the fans.

Known rough edge: the initial write on takeover goes straight to target, so the
step was 5160 → 8640 RPM. See §5 for the suggested seeding fix.

---

## 13. Layout

```
bin/dell-fan-ctl                       controller, single self-contained file
etc/default/dell-fan-ctl               configuration
etc/systemd/system/dell-fan-ctl.service
install.sh  uninstall.sh  Makefile
tests/verify.sh                        14 groups on live BMC; GPU conditions stubbed
```

## License

MIT — see [`LICENSE`](LICENSE). The raw commands used are Dell-private
(`netfn 0x30`), documented by the community rather than by a specification; use at
your own risk on hardware you own.
