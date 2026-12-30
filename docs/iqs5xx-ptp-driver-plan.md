# ZMK PTP Driver for Azoteq IQS5xx — Implementation Plan

**Status:** proposal, ready for review
**Date:** 2026-12-31 (Rev 4)
**Trees:** ZMK @ `D:\code\zmk` (Zephyr `v4.1.0+zmk-fixes`, per `app/west.yml`) · config repo @ `D:\code\keyboard\zmk-config-swept`
**Hardware:** Azoteq IQS5xx-B000 family trackpad (IQS550 / IQS572 / IQS525), datasheet Rev 2.1 (Sep 2019)
**Scope note — blank slate:** this plan was written *without* consulting the existing `zmk-driver-azoteq-iqs5xx` module implementation. Only its externally visible surface (the devicetree node in `swept_right.overlay`, the `CONFIG_INPUT_AZOTEQ_IQS5XX` symbol in `swept.conf`, and the `west.yml` wiring) is referenced, for the migration section (§8).

**Rev 3 (2026-12-30, owner decision):** single product path — **OS-native Windows Precision Touchpad only**. The driver's only output is the absolute multitouch stream (protocol-B `ABS_MT_*`); a central **PTP sink** on the ZMK side serializes them into a Windows Precision Touchpad HID collection, and **Windows shows Settings → Bluetooth & devices → Touchpad and performs all gesture recognition itself** (gap plan §5–§8). **Retired:** chip-gesture-engine usage (0x06B7/0x06B8 enables, 0x06B9–0x06CE params, 0x000D/0x000E events — disabled at init, kept as hardware reference in §4.4/Appendix B), driver-side gesture recognizer, ZMK gesture processors, mouse-emulation output modes and all REL/BTN emission. The overlay target keeps hardware + orientation properties only (§6.2, §8). This note supersedes contradicting sections (§4.4, §5.2–§5.3, §6.6–§6.8, §7, §9.3, §11). *Rev 2 history: the PTP core was established as the absolute multitouch stream; gesture recognition was to move to the consumer layer.*

**Rev 4 (2026-12-31, design review 3):** three P0 corrections folded. (1) **Descriptor budget:** the composite BLE Report Map overflows the 512-byte ATT attribute limit (PoC PTP descriptor alone = 493 B counted; ZMK map ≈ 233 B) — G4a must build/parse the full map with a `sizeof ≤ 512` assert and initialize HID globals at collection boundaries (§5.4, §8; gap plan §8). (2) **Snapshot transport:** the split path carries each completed touch frame as one 46-byte delivery unit through a dedicated queue path instead of per-event triplets through three lossy queues — new work item G2b (gap plan §7.1); Type B events remain for local consumers. (3) **Slot decode:** the frame state machine scans **all five hardware slots** with a strength≠0 presence test instead of iterating `0..finger_count-1` (§6.6). Also folded: stationary-contact polling schedule (§6.5/§6.6 — `TP_EVENT` is change-triggered only), overflow latch resume condition (§6.6 R9), End-Comm-Window encoding resolved (§3.4/§6.5), report-period write policy resolved (§4.2), Kconfig gating by DT node (§6.3), init ATI wait + frame-state-before-IRQ ordering (§6.4), lifecycle/close-contacts-before-reset (§6.9/§6.10), west.yml ZMK pin (§8), Linux iqs5xx.c hot-path semantics consulted (§3.2 reference).

---

## 1. Goal and non-goals

### Goal

A from-scratch Zephyr input driver module that makes an IQS5xx-based multitouch trackpad work as a ZMK pointing device on the Swept split keyboard:

- right half (peripheral, `nice_nano`) hosts the chip on `pro_micro_i2c` @ 0x74, RDY on `pro_micro 1`, NRST on `pro_micro 0`;
- dongle (central, `xiao_ble`, BLE central + USB HID) consumes the touch frames through the split transport and a dedicated **PTP sink** (new `zmk,input-ptp` consumer — gap plan §5) and serializes them into the Windows PTP HID collection; the `zmk,input-listener` chain is **not** this device's consumer (mouse-emulation era retired, Rev 3);
- the driver feeds ZMK's roadmap item **"Multitouch Touchpads (PTP)"** (`docs/docs/intro.mdx`, status 🚧) through a single path (owner decision 2026-12-30): protocol-B `ABS_MT_*` frames → ZMK central PTP sink → Windows Precision Touchpad HID collection → **native Windows touchpad settings and gestures** (ZMK-side design: companion gap plan).

### Non-goals

- Sensor/electrode tuning: that is the Azoteq ProxSense GUI's job (non-volatile defaults). The driver is a host *master*, not a sensor configurator; it only touches the runtime registers listed in §6.2.
- Chip-gesture-engine usage and in-firmware gesture recognition (owner decision: Windows performs all gestures from raw contacts; the engine is disabled at init — gap plan §6).
- DFU/bootloader interaction (bootloader-status register is read and logged only).
- Changes to kscan, keymaps, displays, or the dongle-screen module.

### Success criteria

1. All existing build targets (`build.yaml`: `dongle-screen`, `swept_left`, `swept_right`, `settings_reset` ×2 boards) compile with the new module swapped in.
2. Windows-native checklist (§9.3 M5) passes on flashed hardware: **Settings → Bluetooth & devices → Touchpad shows the device**; native gestures (tap-to-click, two-finger scroll, pinch, multi-finger swipes) work; 5 contacts reportable; palm/too-many-fingers hygiene clean; clean behavior across BLE disconnect; keyboard unaffected.
3. Idle: no I2C traffic (event mode), RDY quiet, chip in its low-power modes.
4. Keyboard function is unaffected (regression).

---

## 2. Background: the ZMK pointing stack and the "PTP" gap

ZMK pointing is built on the Zephyr input API. The chain for a split keyboard peripheral:

```
[iqs5xx driver]                (right half / peripheral)
   input_report(dev, type, code, value, sync, ...)
        │  dev = the driver's own DT device object
        ▼
[zmk,input-split]              app/src/pointing/input_split.c  (peripheral branch)
   INPUT_CALLBACK_DEFINE(DEVICE_DT_GET(DT_INST_PHANDLE(n, device)), ...)
   wraps event → zmk_split_transport_peripheral_event.data.input_event
   { reg = DT_INST_REG_ADDR(split node), sync, type, code, value(int32) }  (packed)
        │  over BLE split link
        ▼
[zmk,input-split]              (central branch, dongle)
   zmk_input_split_report_peripheral_event(reg, type, code, value, sync)
   matches by reg → input_report(proxy_dev, ...)   (proxy_dev = the split device object itself)
   tracks INPUT_EV_KEY presses (max CONFIG_ZMK_INPUT_SPLIT_MAX_TRACKED_KEYS=5),
   releases them on zmk_input_split_peripheral_disconnected(reg)
        ▼
[zmk,input-listener]           app/src/pointing/input_listener.c  (dongle)
   per-instance INPUT_CALLBACK_DEFINE on its `device` phandle
   consumes today:  REL_X / REL_Y      → accumulated mouse x/y (int, per frame)
                    REL_WHEEL          → wheel_data.y
                    REL_HWHEEL         → wheel_data.x
                    BTN_TOUCH          → mouse button 0 (left)
                    BTN_0 … BTN_4      → mouse buttons 0…4
                    evt->sync          → frame boundary: flush accumulated data
   DISCARDS today:  INPUT_EV_ABS       → handle_abs_code() is an EMPTY stub
                                        (input_listener.c:123-124, verified)
        ▼
[zmk_hid_mouse_report]         app/include/zmk/hid.h
   report 0x03: 5 buttons (bitmask) + int16 d_x, d_y, d_scroll_y, d_scroll_x
   → USB (dongle) or BLE HID to host. No touch/multitouch collection exists.
```

Consequences that shape this driver:

- **The stack's REL + KEY vocabulary is no longer used by the pad:** the driver emits ABS_MT frames only; a new central **PTP sink** consumer (gap plan §5) turns them into Windows PTP HID reports. The listener stays untouched (it still drops ABS).
- **ABS events are silently dropped** by the listener — that gap is closed by a dedicated **PTP sink** (not listener MT support): it assembles frames and serializes Windows PTP reports. The full ZMK-side design — sink (§5), gesture decision record (§6), transport + disconnect hygiene (§7), HID serialization (§8), work items (§10) — is the **gap plan** (`docs/ptp-gap-plan.md`).
- **Design principle (Rev 2, finalized Rev 3):** the driver's contract is absolute per-finger data; gesture recognition belongs to the host OS (Windows), not the driver or ZMK.
- **The host-facing PTP HID collection is the core deliverable** (descriptor + serialization + feature reports + endpoint path in ZMK core): gap plan §8 — required collections (PTP 0x0D/0x05 + Configuration 0x0D/0x0E), the proven 49-byte report layout (gap plan §8.1), tip-up dwell, scan time; BLE recognition is PoC-proven — G4a validates ZMK-side HOGP conformance (gap plan §10).
- The `device` phandle of `zmk,input-split` (peripheral side) points at the **driver's DT node** (`swept_right.overlay`: `device = <&tps43>`), and `input_split.c` registers its callback on `DEVICE_DT_GET(...)` of that phandle. → **The driver must report all input events on its own DT device object** (the `const struct device *` it was instantiated with). Creating a separate hidden input device would break the phandle chain. This is a hard contract (§5.1).
- The split transport struct carries `type u8 / code u16 / value int32` per event — arbitrary ABS_MT triplets fit without protocol changes (§5.5).

Reference implementations in-tree:

- `zephyr/drivers/input/input_pinnacle.c` — Cirque GlidePoint; the closest in-tree pattern. Relative mode emits `REL_X` (sync=false), `REL_Y` (sync = !primary_tap), optional `BTN_TOUCH` with sync=true; absolute mode uses `ABS_X/ABS_Y` with `ABS_Z` as the sync carrier. Report calls use `K_FOREVER`.
- `app/src/pointing/input_processor_{transform,scaler,code_mapper,temp_layer,behaviors}.c` — the processor chain available per listener/split instance.
- Zephyr event codes: `zephyr/include/zephyr/dt-bindings/input/input-event-codes.h` — `INPUT_EV_ABS 0x03`; of the multitouch codes only `INPUT_ABS_MT_SLOT 0x2f` exists. `MT_POSITION_X/Y`, `MT_TRACKING_ID`, etc. are **missing** and must be added (Zephyr-side header change or module-local defines; values follow Linux `input-event-codes.h` — confirm at implementation time).

---

## 3. Hardware context

### 3.1 The chip family

| Variant | Product number (0x0000) | Module (Azoteq TPS series) | Sensor matrix | Notes |
|---|---|---|---|---|
| IQS550 | 40 | **TPS65** — 65×49 mm pad, 3072×2048 counts | 15×10 | max resolution 3584×2304 |
| IQS572 | 58 | **TPS43** — 43×40 mm pad, 2048×1792 counts | 9×8 | `RxToTx` register (0x065D) applies |
| IQS525 | 52 | — | 5×5 | `RxToTx` register (0x065D) applies |

Module facts (ProxSense Standard Trackpad Module datasheet v1.06, Aug 2025): both modules give filtered XY for up to 5 fingers, Fast I²C 400 kHz, overlays up to 3 mm (optimised for 1 mm); TPS65 typical report rate ~100 Hz, LP2 report rate 160 ms (power reference for §6.9); TPS43-only overlay options include metal dome and printed rubber with snap keys (mechanical button via snap output — possible future add, out of Rev 3 scope).

- Up to 5 fingers tracked; "Number of fingers" (0x0011) plus per-finger absolute X/Y, strength, area.
- XY data: each row/column provides 256 points; `Resolution X/Y` registers (0x066E–0x0671) give the total output range; relative values are signed 16-bit deltas in these units (§5.2.2).
- Autonomous sensing-mode machine (§4): Active → Idle-Touch → Idle → LP1 → LP2, driven by per-mode report rates (0x057A–0x0583) and timeouts (0x0584–0x0587). `CHARGING_MODE` (System Info 0 bits 2–0) reports the current mode: 000 Active, 001 Idle-Touch, 010 Idle, 011 LP1, 100 LP2.
- Report rates depend on variant/matrix — typical single-touch, all-channels-active: datasheet overview cites 100/135/190 Hz and the module datasheet confirms IQS550 ≈ 100 Hz (TPS65); smaller matrices scan faster (exact per-variant mapping confirmed at M1 via 0x000C). Per-mode rates are GUI-configurable (addresses verified against the §8.10 register table 2026-12-31: Active **0x057A–0x057B**, Idle-touch **0x057C–0x057D**, Idle 0x057E–0x057F, LP1 0x0580–0x0581, LP2 0x0582–0x0583 — 2-byte registers, high byte first). **Write policy (review 3 resolution of the §3.3/§4.2 contradiction):** GUI values stand unless a devicetree property overrides them (`report-rate-active-ms` → 0x057A, `report-rate-idle-touch-ms` → 0x057C — §6.2); the driver reads back and logs the effective values at init. Mode timeouts (0x0584–0x0587) and the I²C timeout (0x058A) stay GUI-owned in v1.
- **Firmware-generation gate:** these variants ship with **B000** platform firmware (generic project number = 15, datasheet §7.9.2). Pre-B000 modules (A000 generation; legacy protocol per AZD067, Nov 2012) use 8-bit address-commands and a different 7-byte finger layout (ID+X+Y+TouchStrength vs B000's AbsX+AbsY+strength+area — same stride, silently incompatible). Init gates on the project number (§6.4 step 3), never on product number alone.
- **Mainline validation reference:** Linux mainline carries `drivers/input/touchscreen/iqs5xx.c` (+ `azoteq,iqs5xx.yaml` DT binding, maintainer Jeff LaBundy) covering IQS550/572/525 — up to five independent contacts, absolute multitouch reporting. An independently merged implementation of this exact chip family. **Consulted 2026-12-31 (review 3)** for hot-path semantics only — the blank-slate rule applies to the existing *ZMK azoteq module*, not to mainline: all-slot iteration with nonzero big-endian strength as the presence test, `SHOW_RESET` checked before decoding, End-Comm-Window as a single byte to 0xEEEE, and a ~250 ms post-init wait for auto-ATI clock stretching are all folded into §6.4–§6.6 on the review's recommendation. Register semantics (finger stride, byte order, rate handling) remain an M1 cross-check item.

### 3.2 Wiring on the Swept (from `swept_right.overlay`, unchanged by this plan)

```dts
&pro_micro_i2c {
    status = "okay";
    clock-frequency = <400000>;

    tps43: iqs5xx@74 {
        status = "okay";
        compatible = "azoteq,iqs5xx";
        reg = <0x74>;
        reset-gpios = <&pro_micro 0 GPIO_ACTIVE_LOW>;
        rdy-gpios = <&pro_micro 1 (GPIO_ACTIVE_HIGH | GPIO_PULL_DOWN)>;
        ... hardware + orientation properties only (§6.2, Rev 3) ...
    };
};
```

- I2C 7-bit address `0x74` (datasheet default `1110100b`; full address byte 0xE8 write / 0xE9 read).
- 400 kHz is within spec: chip supports Standard (100 kHz) and Fast (400 kHz) mode; Fast-mode rise time ≤ 300 ns, bus capacitance ≤ 400 pF (§10.2.9). The chip supports clock stretching (§8) — verify the nRF52840 TWIM handling in the Zephyr tree during bring-up.
- I²C pull-ups: 4.7 kΩ recommended on SDA/SCL (AZD067 §1.1.3; larger values reduce power at lower clock speeds). Verify the Swept bus carries them (module FPC + nice_nano side) — waveform check at M1 bring-up.
- `reset-gpios` drives NRST (active low). NRST has a permanent internal ~45 kΩ pull-up and a 50 ns input filter (§10.2.8) — the chip stays out of reset while the MCU GPIO floats at boot. Keep the reset pulse ≥ 10 ms (confirm minimum pulse width in §10.2.2 at implementation).
- `rdy-gpios`: RDY is a push-pull active-high output from the chip, high while a communication window is open (§8.1). The MCU-side pull-down only defines the level while the chip is unpowered.
- Topology: dongle = BLE central (`ZMK_SPLIT_BLE_ROLE_CENTRAL` in `Kconfig.defconfig`), left + right = peripherals; only the right half has I2C enabled (`swept_left.overlay` disables `pro_micro_i2c` and `tps43_split`). `swept.dtsi` enables `tps43_split` by default; the dongle overlay enables the pointing consumer (Rev 3: a `zmk,input-ptp` sink node replaces `tps43_listener` — gap plan §5).

### 3.3 Division of responsibility: GUI vs driver

The chip ships with non-volatile defaults programmed by the Azoteq ProxSense GUI (electrode mapping, thresholds, filters, gesture parameters, report rates, timeouts, WDT setting). After power-up the device auto-starts with those defaults; **no master setup is required** (§7.1–7.2). Therefore:

- The driver reads and logs identity/tuning state (product number, versions, export file version, unique ID) but does **not** reprogram sensing.
- The driver may write the *runtime* registers in §6.2 (XY config/orientation, palm reject, filters/betas, max contacts, event mode, report rate) — only what devicetree explicitly requests; everything else stays at GUI defaults. **Rev 3 addition:** the driver explicitly *disables* the chip gesture engine at init (0x06B7/0x06B8 ← 0, GESTURE_EVENT cleared) regardless of GUI defaults — gestures are the host's job.
- Bring-up must discover the actual GUI defaults by read-back (they are unknown until the first boot); the export file version number (0x0677–0x0678) identifies the shipped configuration.

### 3.4 I²C protocol essentials (datasheet §8)

- **16-bit register addressing.** Random read: write reg-high, reg-low, repeated start, read N bytes, NACK. Current-address read also supported; `Default read address` (0x0675–0x0676) can be set to 0x0000 so a plain read starts there (optional optimization; v1 uses random reads).
- **RDY / communication windows.** RDY goes high when the chip has new data (or when enabled events occur in event mode). The master must service the window; an `I2C timeout` (0x058A, ms) closes it unilaterally if not serviced (§8.6).
- **End Communication Window.** A STOP does *not* close the window; the master must write **a single byte (any data)** to address `0xEEEE`, then STOP (§8.7 — encoding resolved 2026-12-31: "write End Communication Window command, a single byte (any data) to the address 0xEEEE, followed by a STOP"; the Linux driver writes 0x00). RDY drops after the write, closing the window and letting the next sensing cycle start. The driver does this after **every read and every write transaction** (including init writes and recovery paths), not just reads.
- **Event mode** (System Config 1, 0x058F): `EVENT_MODE` (bit 0) gates window opening to enabled events — `TP_EVENT` (bit 2, touch activity), `GESTURE_EVENT` (bit 1), plus PROX/TOUCH/SNAP/ALP_PROX/REATI events and `SW_INPUT_EVENT` (System Config 0 bit 4). Default driver setup (Rev 3): `EVENT_MODE=1, TP_EVENT=1`, `GESTURE_EVENT=0`, all others cleared → RDY fires on touch activity only.
- **Forced communication / low-power wake:** in a low-power state the chip NACKs the first address attempt; the master must retry after ≥ 150 µs (§8.8.2). Same pattern applies after `SUSPEND` wake (§7.3).
- **Suspend:** System Control 1 bit 0 → < 1 µA; wake via I²C addressing (NACK→ACK pattern) or SW_IN pin (§7.3.2, not wired on this board); auto-reseed after wake; the suspend bit must be cleared in the waking session.
- **Watchdog:** ~500 ms WDT prevents stuck conditions; it can only be disabled via non-volatile GUI programming (§7.5). `SHOW_RESET` (System Info 0 bit 7) + `ACK_RESET` (System Control 0 bit 7) implement the reset handshake (§7.4). **Bring-up must observe whether idle event-mode operation triggers the WDT** — if it does, the fix is a GUI re-flash with WDT disabled (hardware action item), not a driver change.

---

## 4. Register map (verified against datasheet pp. 30–36)

> **Rev 3 note:** gesture-related registers — event registers 0x000D/0x000E, Gesture Enables 0x06B7/0x06B8, gesture parameters 0x06B9–0x06CE (Appendix B) — are hardware reference only. The driver disables the gesture engine at init and never reads gesture events. System Info 0/1 (0x000F/0x0010) remain in use (palm / too-many-fingers flags).

Verified by text extraction cross-checked against rendered page images (pp. 31, 32, 35). Multi-byte values are **high byte first** (per the §8.10.6 count/delta convention: "X = count value[0][0] – high byte, X+1 = low byte"); confirm empirically at bring-up (§10 risk 1; cross-evidence: Zephyr's in-tree gt911 driver assembles 16-bit coordinates as `high << 8 | low` — same convention, different vendor). Relative X/Y are signed 16-bit two's complement (§5.2.2).

### 4.1 Read-only region

| Address | Size | Content |
|---|---|---|
| 0x0000–0x0001 | 2 | Product number (IQS550=40, IQS572=58, IQS525=52) |
| 0x0002–0x0003 | 2 | Project number (= 15) |
| 0x0004 / 0x0005 | 1+1 | Major / minor version |
| 0x0006 | 1 | Bootloader status (0xA5 available, 0xEE not) |
| 0x0007–0x000A | 4 | Reserved |
| 0x000B | 1 | Max touch column (bits 7–4) / max touch row (bits 3–0) |
| 0x000C | 1 | Previous cycle time [ms] |
| 0x000D | 1 | **Gesture Events 0** (§4.4) |
| 0x000E | 1 | **Gesture Events 1** (§4.4) |
| 0x000F | 1 | **System Info 0** (§4.3) |
| 0x0010 | 1 | **System Info 1** (§4.3) |
| 0x0011 | 1 | **Number of fingers** |
| 0x0012–0x0013 | 2 | **Relative X** [pixels], signed 16 |
| 0x0014–0x0015 | 2 | **Relative Y** [pixels], signed 16 |
| 0x0016–0x0017 | 2 | Absolute X, finger 1 |
| 0x0018–0x0019 | 2 | Absolute Y, finger 1 |
| 0x001A–0x001B | 2 | Touch strength, finger 1 |
| 0x001C | 1 | **Touch area/size, finger 1 (1 byte!)** |
| 0x001D–0x0038 | 28 | **Repeat of {Abs X, Abs Y, strength, area} for fingers 2–5 — 7-byte stride each** (verified: 4 × 7 = 28 exactly) |
| 0x0039–0x0058 | 32 | Prox status (15 rows × 2 B + 2 B ALP) |
| 0x0059–0x0076 | 30 | Touch status (15 rows × 2 B) |
| 0x0077–0x0094 | 30 | Snap status |
| 0x0095–0x01C0 | 300 | Count values |
| 0x01C1–0x02EC | 300 | Delta values |
| 0x02ED–0x02EE | 2 | ALP count value |
| 0x02EF–0x0302 | 20 | ALP individual count values |
| 0x0303–0x042E | 300 | Reference values |
| 0x042F–0x0430 | 2 | ALP LTA value |
| 0xF000–0xF00B | 12 | Unique device ID (log at init) |

**Finger stride arithmetic** (needed by the decoder): finger *n* (n = 2…5) block starts at `0x001D + (n−2)·7`; within a 7-byte block: Abs X (2), Abs Y (2), strength (2), area (1).

### 4.2 Write region (registers the driver may touch — full map in Appendix A)

| Address | Content |
|---|---|
| 0x0431 | **System Control 0**: b7 ACK_RESET, b5 AUTO_ATI, b4 ALP_RESEED, b3 RESEED, b2–0 MODE_SELECT |
| 0x0432 | **System Control 1**: b1 RESET, b0 SUSPEND |
| 0x058E | **System Config 0**: b7 MANUAL_CONTROL, b6 SETUP_COMPLETE, b5 WDT, b4 SW_INPUT_EVENT, b3 ALP_REATI, b2 REATI, b1 SW_INPUT_SELECT, b0 SW_INPUT |
| 0x058F | **System Config 1**: b7 PROX_EVENT … b2 TP_EVENT, b1 GESTURE_EVENT, b0 EVENT_MODE |
| 0x0592–0x0593 | Snap threshold |
| 0x0632 | Filter Config 0: b0 IIR_FILTER, b1 MAV_FILTER, b2 IIR_SELECT, b3 ALP_COUNT_FILTER *(bit order verified 2026-12-31 against §8.10.11 "Filter Settings 0", p. 43 — review 3 closes the garbled-extraction caveat)* |
| 0x0633–0x063A | Beta registers: XY static (0x0633), ALP count (0x0634), ALP1/ALP2 LTA (0x0635–36), XY dynamic bottom beta (0x0637), lower speed (0x0638), upper speed (0x0639–3A) |
| 0x065E–0x0665 | Hardware Settings A–D (GUI territory — driver never writes) |
| 0x0669 | **XY Config 0**: b3 PALM_REJECT, b2 SWITCH_XY_AXIS, b1 FLIP_Y, b0 FLIP_X |
| 0x066A | Max multitouches (≤ 5) |
| 0x066B | Finger split aggression factor |
| 0x066C / 0x066D | Palm reject threshold / timeout (units: ×32 ms) |
| 0x066E–0x0671 | X / Y resolution (read-mostly sanity values) |
| 0x0672 | Stationary touch movement threshold |
| 0x0675–0x0676 | Default read address |
| 0x0677–0x0678 | Export file version number |
| 0x0679 / 0x067A | PROX_DB / TOUCH_DB+SNAP_DB set-clear |
| 0x06B7 | **Single Finger Gestures**: b0 TAP, b1 PRESS_AND_HOLD (table alias: TAP_AND_HOLD), b2 SWIPE_X−, b3 SWIPE_X+, b4 SWIPE_Y+, b5 SWIPE_Y− |
| 0x06B8 | **Multi Finger Gestures**: b0 2_FINGER_TAP, b1 SCROLL, b2 ZOOM |
| 0x06B9–0x06CE | Gesture parameters (Appendix B) |

Registers the driver deliberately does **not** touch in v1: mode timeouts (0x0584–0x0587), I²C timeout (0x058A), tuning multipliers (0x0596–0x062E), channel mappings (0x063D–0x065D), hardware settings (0x065E–0x0665), debounce (0x0679–0x067A). Report *rates* (0x057A–0x0583) follow the §4.2 policy: GUI values stand unless a DT property overrides them; effective values read back at init.

### 4.3 Status bit definitions

**System Info 0 (0x000F):** b7 SHOW_RESET · b6 ALP_REATI_OCCURRED · b5 ALP_ATI_ERROR · b4 REATI_OCCURRED · b3 ATI_ERROR · b2–0 CHARGING_MODE (000 Active, 001 Idle-Touch, 010 Idle, 011 LP1, 100 LP2).

**System Info 1 (0x0010):** b5 SWITCH_STATE (SW_IN pin) · b4 SNAP_TOGGLE · b3 RR_MISSED · b2 TOO_MANY_FINGERS · b1 PALM_DETECT · b0 TP_MOVEMENT.

### 4.4 Gesture semantics (datasheet §6) and event reporting — *hardware reference only (Rev 3: engine disabled at init; never read)*

**Gesture Events 0 (0x000D):** b5 SWIPE_Y− · b4 SWIPE_Y+ · b3 SWIPE_X+ · b2 SWIPE_X− · b1 PRESS_AND_HOLD · b0 SINGLE_TAP.
**Gesture Events 1 (0x000E):** b2 ZOOM · b1 SCROLL · b0 2_FINGER_TAP.

Key behavioral facts the frame state machine (§6.6) must respect:

- **SINGLE_TAP:** reported in the *release* cycle; `Number of fingers` = 0, Absolute X/Y = tap location, Relative X/Y = no movement. Cleared the next cycle.
- **PRESS_AND_HOLD:** reported after tap distance/time bounds are exceeded within tap time + hold time; persists until release or a second touch; relative data flows *during* the hold → drag-and-drop support.
- **SWIPE_X/Y±:** single-finger fast movement; reported for 1 cycle; Relative X/Y carry the distance traveled; direction relative to channel 0 (Rx0/Tx0); consecutive swipes governed by consecutive distance/time parameters.
- **SCROLL:** two parallel same-direction fingers; event fires when average distance exceeds `Scroll initial distance`; continues while held or until a zoom validates; only the axis parallel to finger motion carries data (motion parallel to X → Relative X non-zero); angle bounded by `Scroll angle`.
- **ZOOM:** two fingers toward/away from each other; sign on Relative X (+ = zoom in); consecutive pinches via `Zoom consecutive distance`.
- **Gesture invalidation rules (§6.7):** single-finger gestures require all touches released before a new one validates; scroll/zoom may alternate axes/directions without revalidation; swipe↔scroll/zoom switching has defined rules. The chip does the arbitration — the driver just consumes event bits.
- **Too many fingers (> Max multitouches, 0x066A):** `TOO_MANY_FINGERS` flag set and XY data cleared (datasheet §5.3).
- **Palm detect (datasheet §5.5):** XY suppressed while a palm is detected; palm-reject latches for the palm-reject timeout.
- **Stationary touch:** a still finger moves the chip to Idle-Touch mode (datasheet §5.6); `TP_MOVEMENT` reflects movement state.
- **Finger tracking (datasheet §5.2.6):** the same physical finger keeps the same memory-map position across cycles → each slot index is a stable position anchor; the driver-side allocator (gap plan §4.2) provides the per-contact unique tracking IDs Windows requires (chip slots are positions, reused across lift/re-touch).

---

## 5. Integration contract with ZMK (what the driver must do)

### 5.1 Report on your own DT device object

`input_split.c` (peripheral branch) does `INPUT_CALLBACK_DEFINE(DEVICE_DT_GET(DT_INST_PHANDLE(n, device)), ...)` and the Swept config points `device = <&tps43>` at the driver's node. `input_listener.c` does the same for its `device` phandle. **Every `input_report()` the driver makes must use the driver's own `const struct device *`** (the I2C node device), not a synthesized input device. For a unibody board the listener would phandle the driver node directly — same contract.

### 5.2 Event vocabulary (Rev 3: ABS_MT only)

The pad emits a single vocabulary — protocol-B multitouch events (normative spec: gap plan §3–§4). The REL/KEY listener table (mouse-emulation era) is retired; the listener is no longer this device's consumer.

| Emitted event | PTP sink effect (gap plan §5) |
|---|---|
| `INPUT_EV_ABS` / `INPUT_ABS_MT_SLOT` | selects the active contact slot |
| `INPUT_EV_ABS` / `INPUT_ABS_MT_TRACKING_ID` | ≥ 0: open/replace contact; −1: release → one-frame tip-up dwell in serialization (gap plan §8.1) |
| `INPUT_EV_ABS` / `INPUT_ABS_MT_POSITION_X` / `_Y` | update contact position (raw chip units) |
| `INPUT_EV_ABS` / `INPUT_ABS_MT_PRESSURE` | optional strength field (forwarded or dropped by the sink per §8.1) |
| `evt->sync = true` on the frame's last event | serialize one Windows PTP report → endpoint send |
| `INPUT_EV_KEY` / `INPUT_EV_REL` | **never emitted by the driver** — no click or cursor state exists to leak |

Disconnect note: the old constraint "all click state must use BTN_* codes" (split-central key-tracking auto-release) is moot — there are no KEY events. The sink resets its slot table and emits one all-tip-up report on peripheral disconnect (gap plan §7.2).

### 5.3 Orientation, scaling, feel — where they live (Rev 3)

- **All axis handling is chip-side:** FLIP_X/FLIP_Y/SWITCH_XY_AXIS (0x0669) via `flip-x`/`flip-y`/`switch-xy` properties; the driver emits raw chip units after chip orientation. No ZMK transform/scaler processors touch this device (the sink is a callback consumer, not a processor-chain member — gap plan §5).
- **User feel = Windows settings:** scroll speed, tap sensitivity, gesture thresholds are host-side OS features of the native touchpad experience — the point of the OS-native decision.
- Descriptor coordinate items (logical/physical ranges) derive from Resolution registers (0x066E/0x0670) + per-module pad dimensions (TPS43: 43×40 mm; TPS65: 65×49 mm — gap plan §8.1); native counts yield ~1060–1210 DPI on both modules (≥300 DPI gate ✓). The driver does no scaling and no clamping of absolute values; the descriptor is built per board (each build targets one module).

### 5.4 Split transport capacity (Rev 4: snapshot transport — review 3 P0)

`struct zmk_split_transport_peripheral_event.data.input_event` = `{reg u8, sync u8, type u8, code u16, value i32}` packed (8 bytes — `service.h`) — per-event forwarding is **retired for the host-facing touch stream**: the triplet crosses three lossy queues on the way to the dongle (Zephyr input queue 16 — silent drops in syswq context; split peripheral input queue 32 — oldest evicted; central event queue **5** — shared with key events, `K_NO_WAIT` puts unchecked), and a five-finger frame at 100–125 Hz is 13–33 events/frame ≈ 1.3–4 k notifications/s ≈ 13–30 kB/s (arithmetic, corrected — the Rev 3 "1.6–4 kB/s" figure was ~8× too low). One lost SLOT, TRACKING_ID or final release corrupts sink state irreparably. Instead the driver emits each completed frame as **one 46-byte snapshot** (seq / capture time / active mask / status + 5 × {32-bit tracking ID, X16, Y16}) through a new split characteristic with a dedicated queue path that bypasses the event queues (design: gap plan §7.1, work item **G2b**; split ATT MTU ≥ 49 — both ends are Zephyr, configurable). Type B `ABS_MT_*` events remain on the existing path for **local consumers only** (debug, processors); pressure stays local (the PTP report omits it). After the change: ~5–7 kB/s and ~125 notifications/s at HCK rates — link load and keyboard p95/p99 latency stay measured acceptance items (§9.3 M5, gap plan §9.2).

### 5.5 Input thread context

Events are reported from driver work context into the Zephyr input thread (`CONFIG_INPUT_THREAD_STACK_SIZE` default 512, **1024 on split peripherals** — already handled by ZMK's pointing Kconfig). The listener/split handlers run in that thread; BLE forwarding happens there. The driver must never do I2C in ISR context.

---

## 6. Driver design

### 6.1 Module layout and naming

New module repo **`zmk-driver-iqs5xx`** (sibling of the config repo under `D:\code\keyboard\`, so `scripts/win/build.ps1` auto-discovers it via its `west.yml` project scan into `ZMK_EXTRA_MODULES`):

```
zmk-driver-iqs5xx/
├── zephyr/
│   ├── module.yml                  # west/Zephyr module metadata
│   ├── CMakeLists.txt              # zephyr_library, gated on CONFIG_INPUT_IQS5XX
│   ├── Kconfig                     # CONFIG_INPUT_IQS5XX (+ sub-options, §6.3)
│   ├── dts/bindings/
│   │   └── input/azoteq,iqs5xx.yaml
│   ├── include/drivers/iqs5xx.h    # public API (§6.12)
│   └── src/
│       ├── iqs5xx.c                # device, init, hot path, frame state machine
│       ├── iqs5xx_regs.h           # register/bit definitions (Appendix A)
│       └── iqs5xx_decode.c         # burst-read decode helpers (finger blocks etc.)
└── README.md                       # wiring, properties, GUI-defaults caveat
```

Decisions (defaults; alternatives noted):

- **compatible:** keep `azoteq,iqs5xx` (vendor prefix already registered in `zephyr/dts/bindings/vendor-prefixes.txt`). One binding file; no per-variant compatibles (variant is runtime-detected via product number).
- **Kconfig symbol:** `CONFIG_INPUT_IQS5XX` (blank slate). The old symbol `CONFIG_INPUT_AZOTEQ_IQS5XX` currently sits in `swept.conf` → one-line conf change in §8. (Alternative: keep the old symbol for zero-churn migration — acceptable, slightly less clean.)
- **Devicetree labels:** keep `tps43` / `tps43_split` / `tps43_listener` (zero churn across 5 DT files). Optional rename to `iqs5xx*` touches `swept.dtsi`, `swept_common.dtsi`, and the three overlays only — no keymap references exist (verified).

### 6.2 Devicetree binding `azoteq,iqs5xx`

Required-ish: `reg` (I2C address). `rdy-gpios` recommended (polling fallback exists, §6.3). `reset-gpios` optional.

Properties (each maps to exactly one runtime write unless noted; **absence = leave GUI default untouched**):

| Property | Type | → Register | Notes |
|---|---|---|---|
| `reset-gpios` / `rdy-gpios` | gpio-specs | — | NRST / RDY wiring |
| `flip-x`, `flip-y`, `switch-xy` | bool | 0x0669 b0/b1/b2 | mounting orientation (Rev 3: the only axis handling) |
| `palm-reject` | bool | 0x0669 b3 | |
| `palm-reject-threshold` | uint | 0x066C | |
| `palm-reject-timeout` | uint (×32 ms units) | 0x066D | or accept ms and convert |
| `max-multitouches` | uint 1–5 | 0x066A | default 5 — Windows PTP: ≥3 concurrent, ≤5 reported (gap plan §4.5) |
| `report-rate-active-ms` | uint (ms) | 0x057A | report period; target ≤ 8 ms (125 Hz) / ≤ 10 ms (100 Hz multi) per HCK; verify chip minimum period at M1 (idle-touch/idle rates at 0x057C/0x057E adjacent) |
| `finger-split-aggression` | uint | 0x066B | |
| `mav-filter`, `iir-filter`, `iir-select` | bool | 0x0632 b1/b0/b2 | bit order per §4.2 caveat |
| `xy-static-beta` | uint | 0x0633 | |
| `xy-dynamic-bottom-beta` | uint | 0x0637 | (old overlay: `bottom-beta = <25>`) |
| `xy-dynamic-lower-speed` | uint | 0x0638 | |
| `xy-dynamic-upper-speed` | uint | 0x0639–3A | |
| `stationary-threshold` | uint | 0x0672 | (old overlay: `<5>`) |
| `no-event-mode` | bool | — | disable event mode (polling/debug) |
| `sw-in-enable`, `sw-in-active-low` | bool | 0x058E b0/b1 | optional SW_IN button (§6.9) |

**Rev 3 removals (no mapping — gesture engine disabled at init, §6.4 step 8a):** `single-finger-tap`, `press-and-hold`, `swipe-*`, `two-finger-tap`, `scroll`, `zoom`, all gesture parameter properties (`tap-*`, `hold-time`, `swipe-*`, `scroll-*`, `zoom-*`), `scroll-invert-x/y`, `scroll-pixels-per-tick`.

Binding YAML skeleton:

```yaml
compatible: "azoteq,iqs5xx"
include: [base.yaml, i2c-device.yaml]
properties:
  reg: { required: true }
  reset-gpios: { type: phandle-array }
  rdy-gpios: { type: phandle-array }
  # ... booleans/uints per table above ...
```

### 6.3 Kconfig

```
menuconfig INPUT_IQS5XX
    bool "Azoteq IQS5xx trackpad input driver"
    depends on DT_HAS_AZOTEQ_IQS5XX_ENABLED
                          # gate on the DT node, not the bus (review 3): the Swept
                          # shield enables I2C for ALL roles (Kconfig.defconfig
                          # SHIELD_SWEPT_*), so I2C cannot identify the right half
    select INPUT            # no `depends on INPUT` — that combination is circular

config INPUT_IQS5XX_POLLING
    bool "Poll RDY instead of interrupt (no rdy-gpios)"
    depends on INPUT_IQS5XX
    default n

config INPUT_IQS5XX_LOG_FRAME_DATA
    bool "Log raw decoded frames at debug level"
    depends on INPUT_IQS5XX
    default n
```

Init priority: `CONFIG_INPUT_IQS5XX_INIT_PRIORITY` (default 50, POST_KERNEL — after the I2C bus device is ready; review 3: verify bus ordering at bring-up rather than assuming it). Workqueue: system workqueue (short transfers); no dedicated thread. Context note: driver work runs in syswq context — `input_report` from there is nonblocking (Zephyr `input.c` forces `K_NO_WAIT` and silently drops on a full queue), so the driver must tolerate local event drops; the snapshot transport (gap plan §7.1) removes that exposure for the host-facing path.

### 6.4 Init sequence (`DEVICE_DT_INST_DEFINE`, POST_KERNEL)

1. Acquire I2C target (`DEVICE_DT_GET` of the bus), verify device ready.
2. Hardware reset if `reset-gpios` present: assert ≥ 10 ms, deassert. (Software reset via System Control 1 b1 only as fallback when no GPIO.)
3. Boot wait: poll product number (0x0000) with backoff (e.g., 20 × 10 ms) until one of {40, 58, 52}; store variant; else `-ENODEV`. Auto-ATI after reset stretches the clock and can NACK/extend early accesses — budget ≥ 250 ms of bounded retry before declaring failure (Linux precedent: `msleep(250)` after init — "extended clock stretching" during ATI; review 3). Then the firmware-generation gate: project number (0x0002) must be 15 (B000 generic project, §7.9.2) — mismatch → LOG_ERR("pre-B000 firmware — incompatible protocol") + `-ENODEV` (legacy AZD067-generation parts share product number 40 but speak an incompatible address-command protocol with a different finger layout — silent-misparse trap, §3.1). (Confirm power-up timing in §10.2.2 during implementation.)
4. Identity log (LOG_INF): product number, project/major/minor version, unique ID (0xF000–0xF00B), export file version (0x0677), bootloader status (0x0006), previous cycle time (0x000C).
5. Reset handshake: if SHOW_RESET (0x000F b7) → write ACK_RESET (0x0431 b7).
6. Setup check: read System Config 0 (0x058E); if SETUP_COMPLETE (b6) == 0 → set it (starts the auto-start procedure).
7. Apply devicetree properties (§6.2) — read-modify-write where bits share a register; log every write at DBG level. Unknown/unsupported property values → `-EINVAL` at init (fail fast).
8. Event mode: read System Config 1 (0x058F); set EVENT_MODE|TP_EVENT, clear GESTURE_EVENT + PROX/TOUCH/SNAP/ALP_PROX/REATI events (unless `no-event-mode`).
8a. **Disable chip gesture engine (Rev 3):** write 0 to Gesture Enables 0x06B7/0x06B8 (overrides any GUI-default enables); gesture parameters 0x06B9–0x06CE untouched.
9. **Initialize frame state first** (no contacts tracked, per-slot previous state invalid, tracking-ID allocator fresh, snapshot seq/epoch zeroed) — before any interrupt can fire (review 3: the state must exist before the IRQ path is live).
10. Arm input: `gpio_add_callback` on RDY **rising** edge for reads (the falling edge only closes the window — bookkeeping handled separately); or start polling `k_work_delayable` at ~10 ms if `rdy-gpios` absent / `CONFIG_INPUT_IQS5XX_POLLING`. LOG_INF "ready".

### 6.5 Hot path: RDY → burst read → decode → emit

- **ISR:** GPIO callback sets `window_open` flag, submits `k_work`. Never touches I2C.
- **Work item:**
  1. Burst read (one I2C transaction): reg **0x000F**, length **42 B** (0x000F–0x0038: System Info 0/1, finger count, Relative X/Y, finger 1–5 blocks — gesture event registers 0x000D/0x000E excluded, Rev 3). At 400 kHz ≈ 1.1 ms — well inside the ≥ 8 ms report period at the 125 Hz target. (Relative X/Y is no longer consumed — absolute-only stream; the bytes ride along harmlessly.)
  2. On NACK/timeout: retry once respecting the ≥ 150 µs low-power retry rule (§8.8.2); on second failure: log (throttled), still send End-Window, keep last known state (fail-safe release after N consecutive failures, §6.10). Retries stay bounded; the chip I²C-timeout register (0x058A) backstops a stuck window, and a permanently stuck RDY line must not wedge the driver (review 3).
  3. Send **End Communication Window**: write a single byte (0x00) to register 0xEEEE, then STOP (§8.7 — "a single byte (any data)"; the Linux driver writes 0x00). This drops RDY and lets the next cycle start.
  4. Missed-edge guard: if RDY still reads high after the transaction, re-submit work (never drop a window).
  5. Decode (§4.1 layout; high-byte-first), run the frame state machine (§6.6), emit events with `input_report(dev, ..., K_NO_WAIT)` — `dev` = the driver's own device object (§5.1).
- **Stationary-contact polling (review 3 P1):** `TP_EVENT` fires only on coordinate change or finger add/remove (§8.8.1) — a stationary finger produces no RDY edge, and once contacts are down the chip may descend into Idle-Touch mode with its own lower duty cycle (§5.6; period 0x057C–0x057D, timeout 0x0585). While any contact is active, a `k_work_delayable` re-reads on a bounded schedule at the target report period regardless of RDY, so every frame carries fresh (or repeated) coordinates; event mode stays for the idle state. The last valid sample is tracked independently of IRQs, and stale contacts expire after a measured deadline (gap plan §4.4/§7.1) — the dongle never replays old frames indefinitely.
- **Timing budget:** report period ≥ 5 ms (≤ 190 Hz); work + I2C + decode ≪ period. Input thread (1024 B stack on peripherals) handles listener/split/BLE.

### 6.6 Frame state machine and emission rules (Rev 3: contact lifecycle only)

Single output mode: protocol-B `ABS_MT_*` (normative spec: gap plan §4). Per-frame pseudo-code:

```
decode frame → {sysinfo0, sysinfo1, finger_count,
                finger[0..4] = {abs_x, abs_y, strength, area}}   # burst 0x000F, 42 B

# status gates BEFORE decoding contacts (review 3):
if sysinfo0.SHOW_RESET:
    → ACK_RESET + close all contacts + re-apply volatile config + discard stale work
      + re-arm; do NOT decode stale contact data (§6.10)

R9  if sysinfo1.TOO_MANY_FINGERS:
        latch overflow; if any contact active: emit_release_all()   # HCK: report all-up,
        log_wrn throttled; return                                   # cease all reporting
        # resume ONLY on a valid zero-contact scan with the flag clear:
        # finger_count == 0 && !TOO_MANY_FINGERS. §5.3 clears XY data during
        # overflow, so "count fits again" cannot prove release — resuming
        # there would reopen contacts that never lifted (review 3).
R8  if sysinfo1.PALM_DETECT:
        if any contact active: emit_release_all()
        return                       # suppress while palm latched; chip clears XY data
                                     # (HCK: spurious contacts never reach the host)

# presence scan over ALL FIVE slots — never iterate 0..finger_count-1 (review 3 P0):
# slot positions are stable per §5.2.6 ("the same finger will be located in the same
# position in the memory map"), so lifting finger A in slot 0 leaves B in slot 1 while
# finger_count == 1; block i lives at 0x0016 + 7*i.
seen = {}
for slot in 0 .. 4:
    present = (finger[slot].strength != 0)        # big-endian strength = presence test
                                                  # (Linux iqs5xx precedent; verify on
                                                  # TPS43 traces at M1)
    if present && slot >= configured_max_multitouches:
        log_wrn throttled; continue               # reject out-of-range slots — never
                                                  # clamp them onto another finger
    if present:
        if slot not in prev_state:                 # new contact (or slot recycled)
            id = alloc_tracking_id()               # monotonic; nonnegative through
                                                   # wrap; -1 reserved for release; R2b
            emit SLOT(slot); emit TRACKING_ID(id); emit POSITION_X; emit POSITION_Y;
            [emit PRESSURE]                        # always both axes on start
        else:                                      # existing contact — the slot
            id = prev_state[slot].id                # selection precedes EVERY changed
            if slot != current_emitted_slot:        # group, including single-axis moves
                emit SLOT(slot)                     # (line-426 omission fixed, review
            emit changed axes only (deadband,       #  3): POSITION_X/Y, [PRESSURE]
            seen[slot] = id
    cross-check: present-count == finger_count (0x0011); mismatch → LOG_WRN,
                 trust the presence scan
for slot in prev_state not in seen:                # finger lifted / lost
    emit SLOT(slot); emit TRACKING_ID(-1)          # release; sink keeps one-frame
                                                   # tip-up dwell in serialization (§8.1)
prev_state = seen

emit sync on the frame's last emitted event (R2); no events → no sync, no frame (R1)
# snapshot transport (Rev 4): the completed frame ALSO goes out as one 46-byte
# snapshot record (gap plan §7.1 / G2b) — the Type B events above serve local
# consumers only; the host path is the atomic snapshot.
```

Rules (Rev 3 set; the mouse-era R3–R6/R10–R13/R15 are retired with the REL/BTN path):

- **R1** Idle frames emit nothing (no sync) — keeps the split link and dongle CPU quiet. Event mode covers the idle state only: while contacts are active the §6.5 polling schedule keeps frames flowing even when coordinates repeat (HCK stationary-contact rule — gap plan §4.4/§8.1; review 3 P1).
- **R2** Exactly one `sync=true` per emitted frame, on its last event; the sink serializes one PTP report per sync.
- **R2b (IDs)** Monotonic tracking-ID allocator; IDs constant for the contact's lifetime, reusable after release (Windows Contact ID semantics + HCK contact reliability — gap plan §4.2).
- **R7** `finger_count == 0` → release all active contacts (TRACKING_ID −1) + sync.
- **R8** PALM_DETECT → one release-all frame, then suppress frames while latched; on clear, contacts reopen fresh. Never leave phantom contacts (HCK: spurious contacts never reported — chip palm detection is the filter layer).
- **R9** TOO_MANY_FINGERS → HCK verbatim: "report an up for all contacts and buttons, and cease all reporting until all contacts have been removed" — then **latch**: resume only on a valid zero-contact scan with the overflow flag clear (`finger_count == 0 && !TOO_MANY_FINGERS`), not merely "count fits again" (§5.3 clears XY during overflow, so a re-fit count with fingers still on the pad cannot prove release — review 3). LOG_WRN throttled.
- **R14** I2C failure → no state change, except fail-safe release-all after N consecutive failures (§6.10), emitted as TRACKING_ID −1 frames.
- **R15 (Rev 3)** No KEY or REL events are ever emitted by the pad; the gesture engine is disabled at init (0x06B7/0x06B8 ← 0; GESTURE_EVENT cleared from 0x058F).
- **R16 (Rev 3)** Report rate: chip configured to the target period (0x057A, ms — ≤ 8 ms / 125 Hz single-contact, ≤ 10 ms / 100 Hz multi per HCK). Typical rates scale inversely with matrix size (datasheet overview cites 100/135/190 Hz; the module datasheet confirms IQS550 ≈ 100 Hz — exact per-variant mapping checked at M1 via Previous Cycle Time 0x000C). HCK figures are **certification** targets, not recognition gates. **Do not chase an unachievable rate:** writing a period below chip capability only sets RR_MISSED — keep the GUI default or an achievable value, and verify the achieved period via 0x000C + the RR_MISSED flag (System Info 1 b3, 0 = achieved). Current-cost reference (§10.2.5): trackpad config @ 10 ms ≈ 2.73 mA (IQS572) vs ≈ 174 µA @ 160 ms.

### 6.7 Gesture handling — none (Rev 3)

The chip gesture engine is disabled at init (R15); gesture event registers 0x000D/0x000E are never read; gesture parameter registers 0x06B9–0x06CE (Appendix B) stay untouched — hardware reference only. **All gesture recognition happens in Windows** from the contact stream (gap plan §6 decision record): tap-to-click, two-finger scroll, pinch, multi-finger swipes are OS features, user-configurable in Settings.

Bring-up consequence: the old module's gesture cross-check is no longer available as a debug aid — visibility comes from `CONFIG_INPUT_IQS5XX_LOG_FRAME_DATA` frame dumps and the synthetic test pattern (gap plan §4.7/§9.1) instead.

### 6.8 Orientation, scaling, clamping (Rev 3)

- **Chip-side only:** FLIP_X/FLIP_Y/SWITCH_XY_AXIS via properties (§6.2); the driver applies no axis transform and no scaling.
- No clamping needed: absolute positions are bounded by sensor resolution; int32 event values carry them safely. The REL-era ±16384 clamp and scroll divisor are retired with the mouse path.

### 6.9 Power management

- **Default strategy = the chip's own autonomy:** event mode (RDY only on activity) + automatic mode descent Active → Idle-Touch → Idle → LP1/LP2 with GUI-default timeouts. In low-power proximity the chip is in the < 10 µA class (§10.2.5 notes); exact idle draw depends on GUI defaults — measure at bring-up.
- **Driver API** (public header, §6.12): `iqs5xx_suspend()` / `iqs5xx_resume()`:
  - suspend: close all contacts first (release frame — the host must never see a contact survive a power transition), discard stale work items, then write SUSPEND (0x0432 b0) (review 3).
  - resume: I²C wake pattern (first access NACKs, retry ≥ 150 µs), clear suspend bit in the waking session, optional RESEED (auto-reseed happens per §7.3 anyway), re-apply volatile DT settings (rates/beta/orientation — they may not survive), re-verify event-mode config, re-arm RDY work + the polling schedule, and **require a fresh sample before emitting** (the first frame after resume is read, not replayed; the sink's epoch invalidates pre-suspend state — gap plan §7.1/§7.2).
- **ZMK integration:** `CONFIG_ZMK_SLEEP=n` today (and `PM_DEVICE=y`), so there is no deep-sleep hook yet — the API exists for future integration (peripheral idle behavior / ZMK power framework). Note: ZMK peripheral VCC-off power behaviors cut chip power entirely; suspend is for MCU-level sleep scenarios only.
- **SW_IN (optional):** if wired in future, `sw-in-enable` property configures 0x058E b0/b1; SWITCH_STATE (0x0010 b5) can be emitted as a button event; SW_IN also serves as suspend-wake source (§7.3.2). Not wired on the current Swept board — document only.

### 6.10 Robustness and error handling

- **SHOW_RESET** observed at init *or* in any frame → handled **before normal decoding** (the frame's contact data is stale — review 3): ACK_RESET + close all contacts + re-apply volatile DT config + discard stale work + re-arm; require a fresh sample before emitting again; count occurrences, LOG_WRN throttled.
- **WDT (~500 ms, §7.5):** if SHOW_RESET appears without host action, suspect the WDT; it can only be disabled via GUI non-volatile programming → hardware action item. Bring-up observation item (§10 risk 4).
- **I²C errors:** single retry with ≥ 150 µs spacing (low-power NACK rule); after N=5 consecutive failed frames: fail-safe `emit_release_all()` + sync (no stuck buttons), then enter slow-retry backoff (e.g., 100 ms polling) until recovery. Note (review 3): an unplugged RDY line produces zero failed I²C transactions, so this counter never advances — the polling scheduler (§6.5) plus the sink-side freshness deadline (gap plan §7.1) bound recovery in that case.
- **Throttled logging:** RR_MISSED, ATI_ERROR, REATI_OCCURRED, ALP error bits → LOG_WRN at most 1/s.
- **RDY stuck high:** End-Window write every frame + chip I2C-timeout backstop (0x058A).
- **Boot race:** init retry loop (§6.4 step 3); never assume RDY works before setup-complete.

### 6.11 Threading and resources

- GPIO ISR → `k_work` (system workqueue) → I²C in work context → `input_report(..., K_NO_WAIT)` → Zephyr input thread (1024 B stack on split peripherals) → listener/split → BLE.
- All state in the driver's static data struct (DT-derived config copied at init); no dynamic allocation after init; one work item + one delayable (polling mode).

### 6.12 Public API (`include/drivers/iqs5xx.h`)

```c
struct iqs5xx_info {
    uint8_t product_number;   /* 40 / 58 / 52 */
    uint8_t major_version, minor_version;
    uint16_t export_file_version;
    uint8_t unique_id[12];
    uint8_t charging_mode;    /* last seen */
};

int iqs5xx_get_info(const struct device *dev, struct iqs5xx_info *info);
int iqs5xx_suspend(const struct device *dev);
int iqs5xx_resume(const struct device *dev);
int iqs5xx_dump_regs(const struct device *dev);   /* debug: log read-only region */
```

---

## 7. Roadmap: one path, three stages (Rev 3)

The mouse-emulation ladder (old Phases 1–3) is retired; the product path is OS-native Windows PTP (owner decision 2026-12-30), staged for risk management. Stage 2–3 scope lives in the companion **gap plan** (`docs/ptp-gap-plan.md`): PTP sink (§5), gesture decision record (§6), transport + disconnect (§7), HID serialization (§8), work items (§10).

### Stage 1 — Driver MT emission (no ZMK dependencies)

Module per §6: chip configured for hardware + orientation only, gesture engine disabled at init, protocol-B emission per §6.6 (normative spec: gap plan §4), `CONFIG_INPUT_IQS5XX_LOG_FRAME_DATA` + synthetic test pattern (gap plan §4.7). MT codes: add to `zephyr/include/zephyr/dt-bindings/input/input-event-codes.h` (upstream-style patch) or module-local header with `#ifndef` guards — decide at implementation; upstream patch preferred for reuse. Vendor-range events remain rejected (non-standard, custom parsing anyway).

**Acceptance:** correct frames in logs at target rate; IDs stable for contact lifetimes; palm/too-many hygiene; M1–M3 checklists.

### Stage 2 — ZMK PTP sink + HID collection (gap plan G4a → G1 → G4)

Gating investigation first (re-scoped 2026-12-30): BLE PTP inbox recognition is **proven** (PeronGH/BLE-PTP-PoC — Windows 11 pairs over HOGP, reads the feature reports, sets Input Mode = 3, no host driver); G4a is now ZMK-side HOGP **conformance** validation (GATT property parity source-decoded — holds, ZMK's sets match/exceed the proven esp_hidd (gap plan §8.2); per-report characteristic instances + report-ref descriptors for 0x04–0x08; ATT MTU vs the 256-byte certification blob) + buttonless/mode-0 hard acceptance + host matrix beyond Win11; wired USB from the dongle remains the fallback, still OS-native. Then the `zmk,input-ptp` sink consumer (gap plan §5) + PTP HID collection (descriptor per the proven PoC report-ID scheme — gap plan §8.2; serialization per gap plan §8; feature reports incl. the MS default certification blob; endpoint path). **Rev 4 gating additions (review 3):** (1) **Descriptor budget** — the composite BLE Report Map (ZMK map ≈ 233 B + PoC PTP descriptor 493 B ≈ 726 B) exceeds the 512-byte ATT attribute cap; G4a must build + parse the complete map first, assert `sizeof(ble_report_map) <= 512`, explicitly initialize HID globals at collection boundaries (ZMK's mouse collection ends with Logical Min −32768 — `hid.h:211–230`; HID globals persist across collections), and budget the existing collections (gate off the ZMK_POINTING mouse collection for the PTP-only product) before compacting the PTP descriptor — gap plan §8. (2) **Transfer sizes** — the 49-B touch notification needs ATT MTU ≥ 52 (the PoC's truncation log is read-path only; if Windows stays at MTU 23 during live touch the BLE touch path is dead — G4a viability gate), the certification read must be offset-aware (+ Read Blob reconstruction), and USB `HID_INTERRUPT_EP_MPS` must be ≥ 64 (Zephyr default 16) — gap plan §8.2. (3) **Synthetic source** — a 1–5-contact generator runs directly on the dongle with the complete HID map, USB and BLE checked independently, in parallel with M1 (gap plan §9.5 sequencing).

**Acceptance:** valid PTP reports on the wire (analyzer / Windows).

### Stage 3 — Windows verification + tuning (gap plan G2/G5)

Settings → Touchpad shows the device; native gestures; rate/latency tuned (chip report rate, split BLE parameters); disconnect hygiene; keyboard regression.

**Acceptance:** owner sign-off on daily use.

**Alignment note:** ZMK upstream lists PTP as 🚧 with no code in this tree. Standard ABS_MT vocabulary + standard HID PTP descriptor maximize reuse when upstream work lands; revisit before any upstream PR.

---

## 8. Config repo integration (Swept migration)

1. **Module repo:** create `D:\code\keyboard\zmk-driver-iqs5xx` (git; remote `TooManyLs`), contents per §6.1.
2. **`config/west.yml`:** replace the `zmk-driver-azoteq-iqs5xx` entry with `zmk-driver-iqs5xx` (same remote pattern, revision `main`). `scripts/win/build.ps1` discovers sibling module dirs *by west.yml project name* → `ZMK_EXTRA_MODULES` picks the new dir up automatically. **Critical:** remove the old west.yml entry when the new module lands — both dirs on disk is fine (build.ps1 only includes west.yml projects), but two modules declaring the same `azoteq,iqs5xx` compatible in the build would be a DT binding conflict. **Review 3 addition — pin the ZMK revision too:** the manifest currently tracks `zmk: revision: main` (zmkfirmware upstream). The sink, the snapshot split transport (G2b) and the MT event codes (G0) live in our patched ZMK tree — CI building from west.yml would not see them, while the local `build.ps1` flow (`$ZMK_ROOT` = sibling `zmk` checkout) masks the gap. When G0/G1/G2b land, pin the patched ZMK revision (or point the `zmk` project at our fork remote) alongside the module swap, and run the build matrix from a **clean manifest** (gap plan §9.5/§10).
3. **Old module dir** `D:\code\keyboard\zmk-driver-azoteq-iqs5xx`: keep on disk until Stage 1 (MT emission) is proven on hardware, then delete (or archive).
4. **`boards/shields/swept/swept_right.overlay`:** keep node `tps43: iqs5xx@74` (same compatible, same reg/GPIOs). **Rev 3 target: hardware + orientation properties only** — gesture properties are dropped (no mapping; chip gesture engine disabled at init):

   | Old property (current overlay) | Rev 3 disposition | Register |
   |---|---|---|
   | `one-finger-tap` | **dropped** | — (0x06B7 b0 forced 0 at init) |
   | `press-and-hold` | **dropped** | — (0x06B7 b1) |
   | `press-and-hold-time = <180>` | **dropped** | — |
   | `two-finger-tap` | **dropped** | — (0x06B8 b0) |
   | `scroll` | **dropped** | — (0x06B8 b1) |
   | `bottom-beta = <25>` | keep → `xy-dynamic-bottom-beta = <25>` (sensing) | 0x0637 |
   | `stationary-threshold = <5>` | keep (sensing) | 0x0672 |
   | `switch-xy` | keep → `switch-xy` (orientation; chip bit — not a ZMK processor) | 0x0669 b2 |

   Target node (plus any further hardware properties from §6.2 — e.g., `max-multitouches = <5>`, `report-rate-active-ms`):

   ```dts
   tps43: iqs5xx@74 {
       status = "okay";
       compatible = "azoteq,iqs5xx";
       reg = <0x74>;
       reset-gpios = <&pro_micro 0 GPIO_ACTIVE_LOW>;
       rdy-gpios = <&pro_micro 1 (GPIO_ACTIVE_HIGH | GPIO_PULL_DOWN)>;
       switch-xy;                     /* orientation */
       xy-dynamic-bottom-beta = <25>; /* sensing */
       stationary-threshold = <5>;    /* sensing */
   };
   ```

   **Timing note:** the physical overlay edit lands atomically with the west.yml module swap — removing gesture properties while the old module is still in the build would change the currently-working firmware's behavior (chip gestures feed the old REL/BTN path).

5. **`config/swept.conf`:** `CONFIG_INPUT_AZOTEQ_IQS5XX=y` → `CONFIG_INPUT_IQS5XX=y`. (`CONFIG_ZMK_POINTING=y`, `CONFIG_ZMK_POINTING_SMOOTH_SCROLLING=y`, `CONFIG_INPUT=y` already present.)
6. **Changed (Stage 2, with the ZMK fork):** `swept_dongle.overlay` — `tps43_listener` (okay) is replaced by the PTP sink node (`compatible = "zmk,input-ptp"; device = <&tps43_split>;`); `swept_common.dtsi` node definitions move accordingly. **Unchanged:** `swept.dtsi` (split enable), `swept_left.overlay` (I2C/split disabled), `build.yaml`, keymaps (no touchpad references — verified). Note: the split node's `reg = <0x74>` is a *routing ID* stamped into transport events, not the I2C address; it must stay unique per pointing device if a second one is ever added.
7. **Build:** `scripts/win/build.sh` (bash wrapper → `build.ps1`) from the config repo root; artifacts to `build_artifacts/`.

---

## 9. Build and verification

### 9.1 Builds

Via existing scripts only (no new wrapper indirection):

```bash
cd /d/code/keyboard/zmk-config-swept
./scripts/win/build.sh          # → build.ps1: west build from D:\code\zmk\app
```

Targets from `build.yaml`: `dongle-screen` (xiao_ble//zmk + `swept_dongle dongle_screen`), `swept_left`, `swept_right` (nice_nano//zmk), `settings_reset` ×2. Zero-new-warnings policy; `-DSHIELD_DIRS`/`ZMK_EXTRA_MODULES` handled by the script.

### 9.2 Bring-up instrumentation

- `CONFIG_ZMK_LOG_LEVEL` / module log: init identity block (product number, versions, unique ID, export version, cycle time), every register write at DBG, frame dumps behind `CONFIG_INPUT_IQS5XX_LOG_FRAME_DATA`.
- Dongle-side log visible over USB serial (dongle is the USB-connected central) — the primary observation point for split behavior.

### 9.3 Per-phase acceptance checklists

**M1 (transport):** frames logged while touching at the expected rate (previous-cycle-time ≈ report period); **stationary finger → frames continue at the polling schedule with repeated coordinates (§6.5)**; RDY quiet at idle (event mode); End-Window confirmed (RDY drops after each read and write; encoding = single byte to 0xEEEE + STOP); manual NRST pulse → SHOW_RESET/ACK_RESET cycle logged with contacts closed before re-arm; no I2C errors during 10 min of touching; all five slot blocks logged with presence/strength values — verify the strength≠0 presence test on TPS43 traces and the 0x0016+7×slot stride.

**M2 (MT emission, flashed right half + dongle):**
- frame logs show protocol-B sequences with correct slots + tracking IDs: touch 1…5 fingers, lift each, re-touch (IDs stable during lifetime, new IDs after release);
- palm rest → one release-all frame, then silence until cleared;
- too-many-fingers → one release-all, then silence until a valid zero-contact scan with the overflow flag clear (latched resume — §6.6 R9); a six-contact report never appears;
- finger lost mid-sequence → TRACKING_ID −1 for that slot only;
- idle → no frames (RDY quiet); report period at target (previous-cycle-time ≈ period, 125 Hz single-contact capable);
- absolute ranges sane vs Resolution registers (endianness cross-check, risk 1).

**M3 (config surface):** each binding property exercised → read-back log confirms the register write (property matrix test).

**M4 (power/robustness):** idle current measurement (optional, power profiler) vs §10.2.5 expectations; suspend/resume cycle via API (active contacts released via fail-safe frame, RDY re-armed, event mode intact); I²C failure injection review (code-level; unplug RDY during touch → fail-safe release after N failures).

**M5 (Windows-native, Stages 2–3):** PTP reports observed on the wire (HID analyzer or Windows behavior); **Settings → Bluetooth & devices → Touchpad shows the device**; native gestures work (tap-to-click, two-finger scroll, pinch, multi-finger swipes); tip-up dwell frame matches gap plan §8.1 (one report, tip=0, last position, counted in Contact Count); 5 concurrent contacts; split disconnect mid-gesture → one all-tip-up report then silence, no stuck contacts host-side; reconnect → fresh operation; split-link load measured at full touch rate with no keyboard latency regression.

---

## 10. Risks and open questions

| # | Risk / question | Mitigation / resolution path |
|---|---|---|
| 1 | ~~Endianness~~ **Largely resolved by docs**: §8.10.6 explicitly defines high-byte-first for 16-bit channel values (High Byte at X, Low at X+1) and pins the origin — value[0][0] = first Tx + first Rx = **top left**, last = bottom right. The finger XY blocks follow the same datasheet-wide convention. | Residual M1 check is one line: absolute X/Y within 0…Resolution and the origin corner as expected. Decoder isolates the swap point. |
| 2 | **7-byte finger stride** (touch area = 1 byte) | Verified from table geometry (0x001D–0x0038 = 28 = 4×7); confirm on silicon at M1 (finger-2 absolute values plausible). |
| 3 | **Chip variant unknown** (550/572/525 → different resolution/matrix) | Runtime product-number detection; per-variant defaults only where unavoidable. |
| 4 | **WDT vs event-mode idle** (~500 ms WDT; disable is GUI-only) | Bring-up observation; if it fires in idle, re-flash GUI hex with WDT off (hardware action item). |
| 5 | **End-Communication-Window encoding** (0xEEEE + data byte?) | Confirm against Fig 8.5 (§8.7) at implementation; trivial to adjust. |
| 6 | **Split-link load at HCK-target rates** (~26 events/frame worst case; 125 Hz single / 100 Hz multi) | Idle suppression + deadband (gap plan §4.4); connection-interval/latency tuning; measure at M5. |
| 7 | ~~Relative XY semantics during multi-finger frames~~ | Moot in Rev 3: absolute-only stream; the chip Relative X/Y register is no longer consumed. |
| 8 | **GUI hex unknown until first boot** (thresholds, gesture params, report rates) | Read-back + logging at init; driver writes only explicit DT properties. |
| 9 | **Duplicate compatible during migration** (old + new module both in build) | west.yml swap discipline (§8.2); old dir out of build once entry removed. |
| 10 | **I²C signal integrity at 400 kHz** (rise ≤ 300 ns, Cbus ≤ 400 pF, §10.2.9) | Hardware check if M1 shows errors; bus node already at 400 kHz. |
| 11 | **Clock stretching on nRF52840 TWIM** via Zephyr | Chip supports stretching (§8); verify Zephyr nRF I2C driver behavior during M1. |
| 12 | **Upstream ZMK PTP direction may diverge** from our ABS_MT vocabulary | Standard ABS_MT (Linux values) minimizes rework; revisit before upstream PR. |
| 13 | **Palm-during-touch edge case** (R8 policy) | Observe at M2: release-all frame then suppress while latched; Windows aborts host-side gestures from the tip-up stream. |
| 14 | **Boot timing** (NRST release → I²C ready) | §10.2.2 to be read at implementation; retry loop covers uncertainty. |
| 15 | Filter Config 0 (0x0632) **bit order** from garbled extraction | Confirm vs p. 33 table at implementation (low risk: property is opt-in). |
| 16 | ~~Windows PTP recognition over BLE HID unproven~~ **Proven by public PoC** (PeronGH/BLE-PTP-PoC, verified 2026-12-30): ESP32-S3 advertising a standard PTP descriptor over BLE HOGP — Windows 11 pairs, reads the PTP feature reports, sets Input Mode = 3, cursor moves from touch reports, **no host driver**. Residual risk narrows to ZMK-side HOGP conformance (GATT characteristic properties — **source-decoded 2026-12-30: parity holds, ZMK's per-report characteristic sets match/exceed the proven esp_hidd** (gap plan §8.2); per-report characteristic instances + report-ref descriptors for 0x04–0x08; ATT MTU vs the 256-byte certification blob) and hosts beyond Win11. | G4a re-scoped from go/no-go to a conformance delta list (gap plan §10). Wired USB from the dongle (nRF52840 USB HID — established recognition path) remains the fallback, still OS-native. |
| 17 | ~~Feature-report support unknown~~ **Resolved — support exists in-tree**: `usb_hid.c` services `HID_REPORT_TYPE_FEATURE` (0x300) GET/SET; `hog.c` exposes per-report `HIDS_REPORT` (0x2A4D) characteristics with read/write handlers (HIDS_FEATURE 0x03 = report-type tag in the Report Reference descriptor); the smooth-scrolling **Resolution Multiplier** is a working end-to-end precedent on both transports; `hid.h` provides the `HID_FEATURE()` descriptor macro + report-body structs. **Caveat (source-resolved 2026-12-30):** the current `hog.c` feature characteristic declares READ\|WRITE\|WRITE_WITHOUT_RESP — no NOTIFY; the proven esp_hidd stack's feature characteristic decodes to READ\|WRITE (`ble_hidd.c` attribute records) — ZMK's set is a conforming superset, so PTP needs **no property changes**; G4a = device confirmation only. ZMK PTP prior art exists (`badjeff/zmk-hid-ptp`, `latincompass/zmk-hid-ptp` — secondary USB HID instance shape); borrow their tested descriptor/feature details before G4 (gap plan §8.2). | G4 work = extension, not investigation: Configuration-collection feature reports (Input Mode, Selective Reporting) + capabilities get new report IDs/bodies/descriptor items via the existing macro vocabulary. Prefer the proven PoC's report-ID scheme (imbushuo `WellspringT2.h` translation, verified byte-level: 0x05 input; 0x04 input-mode; 0x06 "Function Switch" = Selective Reporting 0x57/0x58; 0x07 device-caps [Max Contacts, Button Type]; 0x08 PTPHQA cert) over a single invented ID — ZMK claims only 0x01–0x03 (`hid.h`, verified), so 0x04–0x08 are free. |

Decisions confirmed by the owner (2026-12-30): **OS-native Windows PTP only** — mouse-emulation phases, driver recognizer, chip-gesture fallback all retired (Rev 3); `swept_right.overlay` keeps hardware + orientation properties only. Still open (defaults chosen so work can start): module name `zmk-driver-iqs5xx`; Kconfig `CONFIG_INPUT_IQS5XX` (+ conf edit); keep DT labels `tps43*`; BLE-vs-USB presentation decided by the G4a investigation.

---

## 11. Milestones

| Milestone | Contents | Acceptance |
|---|---|---|
| **M0** Scaffolding | Module repo, binding, Kconfig, empty driver registering + init log | All targets build; init logs product number/unique ID |
| **M1** Transport | Reset/boot/identity, RDY work path, burst read (0x000F/42 B), End-Window, reset handshake, gesture-engine disable, frame logging | M1 checklist (§9.3) |
| **M2** MT emission | Contact-lifecycle state machine (§6.6): protocol-B frames, ID allocator, palm/too-many policies, report-rate config, test pattern | M2 checklist on flashed hardware |
| **M3** Config surface | All DT properties → register writes, read-back verification | M3 property matrix |
| **M4** Power + robustness | Event-mode idle, suspend/resume API, error recovery, fail-safe release | M4 checklist; idle RDY quiet |
| **M5** Windows-native (ZMK side, gap plan) | G4a recognition investigation → PTP sink + HID collection → Windows verification + tuning | Settings → Touchpad shows the device; native gestures; M5 checklist |
| **M6** Docs + upstream prep | README, binding docs, sample overlay, migration notes | Repo-ready; optional ZMK/module PRs |

Estimated effort: M0–M2 is the driver critical path (MT emission + on-hardware bring-up); M3–M4 hardening can interleave; M5 is the larger ZMK-side change set, gated by the G4a recognition investigation.

---

## Appendix A — Full register map (verified)

### Read-only

```
0x0000  Product number (2 B)            IQS550=40, IQS572=58, IQS525=52
0x0002  Project number (2 B)            = 15
0x0004  Major version (1 B)
0x0005  Minor version (1 B)
0x0006  Bootloader status (1 B)         0xA5 = available, 0xEE = not
0x0007  Reserved (4 B)
0x000B  Max touch column (b7-4) | Max touch row (b3-0)
0x000C  Previous cycle time [ms] (1 B)
0x000D  Gesture Events 0 (1 B)
0x000E  Gesture Events 1 (1 B)
0x000F  System Info 0 (1 B)
0x0010  System Info 1 (1 B)
0x0011  Number of fingers (1 B)
0x0012  Relative X [pixels] (2 B, signed 16)
0x0014  Relative Y [pixels] (2 B, signed 16)
0x0016  Absolute X, finger 1 (2 B)
0x0018  Absolute Y, finger 1 (2 B)
0x001A  Touch strength, finger 1 (2 B)
0x001C  Touch area/size, finger 1 (1 B)
0x001D  Repeat {Abs X, Abs Y, strength, area} for fingers 2-5 (28 B, 7 B stride)
0x0039  Prox status (32 B)
0x0059  Touch status (30 B)
0x0077  Snap status (30 B)
0x0095  Count values (300 B)
0x01C1  Delta values (300 B)
0x02ED  ALP count value (2 B)
0x02EF  ALP individual count values (20 B)
0x0303  Reference values (300 B)
0x042F  ALP LTA value (2 B)
0xF000  Unique device ID (12 B)
```

### Read/write (driver-relevant subset; full table in datasheet §8.9)

```
0x0431  System Control 0   b7 ACK_RESET | b5 AUTO_ATI | b4 ALP_RESEED | b3 RESEED | b2-0 MODE_SELECT
0x0432  System Control 1   b1 RESET | b0 SUSPEND
0x0435  ALP ATI compensation (10 B)
0x043F  ATI compensation (150 B)
0x04D5  ATI C individual adjust (150 B)
0x056B  Global ATI C | 0x056C ALP ATI C
0x056D  ATI target (2 B) | 0x056F ALP ATI target (2 B)
0x0571  Reference drift limit | 0x0572 ALP LTA drift limit
0x0573  Re-ATI lower compensation limit | 0x0574 Re-ATI upper compensation limit
0x0575  Maximum count limit (2 B)
0x0577  Re-ATI retry time [s]
0x057A  Report rate active [ms] (2 B)      0x057C idle-touch      0x057E idle
0x0580  Report rate LP1 (2 B)              0x0582 LP2
0x0584  Timeout active [s]                 0x0585 idle-touch      0x0586 idle
0x0587  Timeout LP1 [x20 s]                0x0588 Reference update time [s]
0x0589  Snap timeout [s]                   0x058A I2C timeout [ms]
0x058E  System Config 0    b7 MANUAL_CONTROL | b6 SETUP_COMPLETE | b5 WDT | b4 SW_INPUT_EVENT
                           b3 ALP_REATI | b2 REATI | b1 SW_INPUT_SELECT | b0 SW_INPUT
0x058F  System Config 1    b7 PROX_EVENT | b6 TOUCH_EVENT | b5 SNAP_EVENT | b4 ALP_PROX_EVENT
                           b3 REATI_EVENT | b2 TP_EVENT | b1 GESTURE_EVENT | b0 EVENT_MODE
0x0592  Snap threshold (2 B)
0x0594  Prox threshold trackpad | 0x0595 Prox threshold ALP
0x0596  Global touch multiplier set | 0x0597 clear
0x0598  Individual touch multiplier adjust (150 B)
0x062E  Minimum count Re-ATI delta
0x0632  Filter Config 0    b0 IIR_FILTER | b1 MAV_FILTER | b2 IIR_SELECT | b3 ALP_COUNT_FILTER
0x0633  XY static beta     0x0634 ALP count beta     0x0635 ALP1 LTA beta   0x0636 ALP2 LTA beta
0x0637  XY dynamic bottom beta | 0x0638 XY dynamic bottom speed
0x0639  XY dynamic upper speed (2 B)
0x063D  Total Rx | 0x063E Total Tx
0x063F  Rx mapping (10 B)  0x0649 Tx mapping (15 B)
0x0658  ALP channel setup 0 | 0x0659 ALP Rx select (2 B) | 0x065B ALP Tx select (2 B)
0x065D  RxToTx (IQS572/IQS525 only)
0x065E  Hardware Settings A | 0x065F-0x0665 Hardware Settings B/B2/C1/C2/D1/D2  (GUI territory)
0x0666  Reserved (3 B)
0x0669  XY Config 0        b3 PALM_REJECT | b2 SWITCH_XY_AXIS | b1 FLIP_Y | b0 FLIP_X
0x066A  Max multitouches   0x066B Finger split aggression factor
0x066C  Palm reject threshold | 0x066D Palm reject timeout [x32 ms]
0x066E  X resolution (2 B) | 0x0670 Y resolution (2 B)
0x0672  Stationary touch movement threshold
0x0675  Default read address (2 B) | 0x0677 Export file version number (2 B)
0x0679  PROX_DB set/clear | 0x067A TOUCH_DB / SNAP_DB set/clear
0x067B  Active channels (30 B) | 0x0699 Snap enabled channels (30 B)
0x06B7  Single Finger Gestures  b0 TAP | b1 PRESS_AND_HOLD | b2 SWIPE_X- | b3 SWIPE_X+
                                 b4 SWIPE_Y+ | b5 SWIPE_Y-
0x06B8  Multi Finger Gestures   b0 2_FINGER_TAP | b1 SCROLL | b2 ZOOM
0x06CF  Reserved (1 B)
```

## Appendix B — Gesture parameter registers (hardware reference only — Rev 3: engine disabled at init, never read)

| Address | Parameter | Units |
|---|---|---|
| 0x06B9–0x06BA | Tap time | ms |
| 0x06BB–0x06BC | Tap distance | counts |
| 0x06BD–0x06BE | Hold time | ms |
| 0x06BF–0x06C0 | Swipe initial time | ms |
| 0x06C1–0x06C2 | Swipe initial distance | counts |
| 0x06C3–0x06C4 | Swipe consecutive time | ms |
| 0x06C5–0x06C6 | Swipe consecutive distance | counts |
| 0x06C7 | Swipe angle | 64·tan(degrees) |
| 0x06C8–0x06C9 | Scroll initial distance | counts |
| 0x06CA | Scroll angle | 64·tan(degrees) |
| 0x06CB–0x06CC | Zoom initial distance | counts |
| 0x06CD–0x06CE | Zoom consecutive distance | counts |

## Appendix C — Sources and verification log

- **Datasheet:** IQS5xx-B000, Rev 2.1 (Sep 2019), 76 pp. Sections used: §4 (sensing modes), §5.2–5.9 (finger data, tracking, palm, too-many-fingers, resolution, filters), §6.1–6.7 (gestures), §7.1–7.11 (startup, bootloader, ALP, reset/WDT handshake, suspend, SW_IN, product number, unique ID), §8.1–8.10 (I²C protocol, memory map, bit definitions), §10.2.5–10.2.9 (current, I/O pins, NRST, I²C electrical). Memory-map rows verified by text extraction cross-checked against rendered page images (pp. 31, 32, 35); gesture-parameter rows (p. 36) from clean text extraction.
- **ZMK tree:** `app/src/pointing/{input_listener.c, input_split.c, Kconfig}`, `app/src/{hid.c, usb_hid.c, hog.c, endpoints.c}` (feature-report precedent), `app/include/zmk/hid.h`, `app/include/drivers/input_processor.h`, `app/include/zmk/split/transport/types.h`, `app/dts/bindings/zmk,input-split.yaml`, `zephyr/include/zephyr/input/input.h`, `zephyr/include/zephyr/dt-bindings/input/input-event-codes.h`, `zephyr/drivers/input/input_pinnacle.c`, `zephyr/dts/bindings/vendor-prefixes.txt`, `docs/docs/intro.mdx` (PTP 🚧), `docs/docs/hardware-integration/pointing.mdx`, `docs/docs/config/pointing.md`.
- **Config repo:** `boards/shields/swept/*`, `config/{west.yml, swept*.conf, *.keymap}`, `build.yaml`, `scripts/win/{build.ps1, build.sh}`, `README.md`.
- **Module datasheet:** ProxSense Standard Trackpad Module, v1.06 (Aug 2025), 12 pp — TPS43 (43×40 mm, IQS572, 2048×1792) / TPS65 (65×49 mm, IQS550, 3072×2048, ~100 Hz typical, LP2 160 ms); 5-finger XY, 400 kHz I²C, overlay/stack-up, finger sizes, ordering. azoteq.com/images/stories/pdf/proxsense_i2c_trackpad_datasheet.pdf.
- **AZD067** "IQS5xx Trackpad Communication Interface" Rev 0.01 (Nov 2012) — **legacy** A000-generation protocol (8-bit address-commands 0x00–0x24; per-finger ID+X+Y+TouchStrength). NOT a register-map source (superseded by B000). Consulted for: master-side practices (communication-window/RDY semantics, on-chip I²C timeout + master-watchdog recommendation, NRST held until master setup, 4.7 kΩ pull-ups), the init identity-check pattern (product + project + version), the unexpected-reset re-setup pattern, and the GUI "Export H File" settings workflow (§3.3).
- **Community PoC / prior art (verified 2026-12-30):** PeronGH/BLE-PTP-PoC — ESP32-S3 BLE HOGP with a standard PTP descriptor; Windows 11 inbox recognition confirmed (pairs, reads feature reports, sets Input Mode = 3, cursor moves; no host driver); descriptor is a byte-for-byte imbushuo `WellspringT2.h` translation; 256-byte certification blob truncated to 20 bytes by the default ATT MTU — Windows still accepted it. badjeff/zmk-hid-ptp + latincompass/zmk-hid-ptp — ZMK secondary-USB-HID-instance PTP modules (MT_SLOT+ABS_X/Y/Z → 5-contact PTP; host-ready keepalive; `mt-slot-offset`). Linux mainline `drivers/input/touchscreen/iqs5xx.c` + `azoteq,iqs5xx.yaml` (IQS550/572/525, five contacts; consulted 2026-12-31 for hot-path semantics: all-slot iteration with strength≠0 presence test, SHOW_RESET before decode, End-Comm single byte to 0xEEEE, ~250 ms ATI wait — driver plan §3.2/§6.4–§6.6).
- **Deliberately not consulted:** any implementation files of `zmk-driver-azoteq-iqs5xx` (blank-slate requirement). The Linux mainline iqs5xx driver was consulted 2026-12-31 (review 3) for hot-path semantics only — presence test, reset ordering, End-Comm encoding, ATI wait (§3.2/§6.4–§6.6); its register semantics remain an M1 cross-check item.