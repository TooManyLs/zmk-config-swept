# ZMK PTP Gap Plan — Consuming Multitouch Data

**Status:** proposal — Rev 4 (design review 3 folded 2026-12-31; OS-native Windows PTP only, owner decision 2026-12-30)
**Date:** 2026-12-31 (Rev 3: 2026-12-30)
**Companion to:** `docs/iqs5xx-ptp-driver-plan.md` (the driver plan; referenced below as *driver plan*)
**Trees:** ZMK @ `D:\code\zmk` (Zephyr `v4.1.0+zmk-fixes`) · config repo @ `D:\code\keyboard\zmk-config-swept`

---

## 0. Design review outcome: absolute data is the PTP core

Review question: *"Shouldn't PTP just use absolute data from the touchpad?"* — **Yes.** Revised architecture, finalized by owner decision 2026-12-30 (**Rev 3**): single product path — **OS-native Windows Precision Touchpad only**.

- **The driver's contract is absolute per-finger data:** finger count (0x0011), per-finger absolute X/Y, touch strength, touch area (0x0016–0x0038, 7-byte stride). No delta computation, no cursor synthesis, no gesture synthesis anywhere in firmware.
- **The chip's gesture engine is disabled at init** (0x06B7/0x06B8 ← 0; gesture events 0x000D/0x000E never read; parameters 0x06B9–0x06CE untouched) — no fallback to chip gestures.
- **Windows is the gesture engine and UX surface:** firmware forwards raw contacts through a PTP HID collection; Windows shows the device under **Settings → Bluetooth & devices → Touchpad** and performs all gesture recognition (tap-to-click, two-finger scroll, pinch, multi-finger swipes) itself, user-configurable in Windows settings.
- **Options considered and rejected (decision record — §6):** A chip engine (opaque, GUI-coupled, not the PTP contract), B driver recognizer (reimplements in firmware what Windows does better and users can tune in Settings), C ZMK gesture processor (needs a core API change, still reimplements host features). D host OS = the product.

The gap this document plans is everything between *"driver emits standardized multitouch frames"* and *"Windows shows a touchpad"* — plus the driver-side emission spec that makes those frames correct.

**Industry validation (2026-12-30):** the placement above was checked against Microsoft's Windows Precision Touchpad documentation, the Linux multi-touch protocol documentation, libinput's documentation, and a real-world PTP-over-I2C firmware project: PTP devices report raw absolute contacts and gesture recognition (including tap-to-click) happens in the OS/consumer layer — libinput even converts touchpad absolute data to relative pointer motion consumer-side. The direction is industry standard, not a local invention (§2.1; sources in Appendix C).

---

## 1. Gap inventory (verified against source)

| # | Gap | Evidence |
|---|---|---|
| G1 | **Listener drops all ABS events.** `handle_abs_code` is an empty stub; dispatch reaches it but does nothing. | `app/src/pointing/input_listener.c:123-124` (stub), `:294-296` (dispatch) |
| G2 | **Multitouch event codes missing.** Zephyr defines only `INPUT_ABS_MT_SLOT` (0x2f). No `MT_POSITION_X/Y`, `MT_TRACKING_ID`, `MT_TOUCH_MAJOR`, `MT_PRESSURE`, `MT_TOOL_TYPE`, no `MT_TOOL_FINGER`, no `EV_SYN` codes. | `zephyr/include/zephyr/dt-bindings/input/input-event-codes.h:25-31` (EV codes incl. `INPUT_EV_VENDOR_START 0xf0`/`STOP 0xff`), `:241` (only MT code). Linux values verified — Appendix A |
| G3 | **No MT→mouse conversion exists anywhere.** Nothing computes cursor deltas from contacts, nothing recognizes gestures from raw contact data, nothing tracks contact state per frame. The only other ABS consumer in the tree is the matrix-input feature, which consumes `INPUT_ABS_X/Y` + `BTN_TOUCH` for a different purpose and LOG_WRNs unknown codes. | `app/src/physical_layouts.c:217-259` (`MATRIX_INPUT_SUPPORT`) |
| G4 | **Processor API cannot inject synthesized events onto the source device.** Callback receives the processor's own `dev`, the event, `param1/2`, and a state with only `input_device_index` + `remainder`. Processors can mutate events in place (transform/scaler) or trigger side channels (behaviors processor invokes behavior bindings), but a gesture processor cannot emit "tap → BTN_LEFT press+release" as events on the device the listener watches. Upstream itself flags the API as unfinished. | `app/include/drivers/input_processor.h:19-24` (entry), `:38-47` (state + TODO comment), `input_processor_behaviors.c:32-65` (side-channel precedent) |
| G5 | **Split disconnect cleanup covers KEY events only.** `zmk_input_split_peripheral_disconnected(reg)` releases tracked `BTN_*` keys but nothing resets consumer-side multitouch contact state → stale "finger down" contacts after a peripheral reconnect. | `app/src/pointing/input_split.c:72-101`; call site `app/src/split/bluetooth/central.c:121-128` (`release_peripheral_input_subs`) |
| G6 | **No host-facing touch HID.** Report IDs in use: keyboard/LEDs 0x01, consumer 0x02, mouse 0x03 (5 buttons + int16 dx/dy/wheel/hwheel). No digitizer/MT collection in the USB descriptor or BLE report map. | `app/include/zmk/hid.h:75-78`, `:108/:166/:192` |
| G7 | **Docs cover only relative pointing devices.** | `docs/docs/hardware-integration/pointing.mdx`, `docs/docs/config/pointing.md` |

What is *not* a gap (verified):

- **Split transport** carries any `(type u8, code u16, value i32, sync)` triplet unchanged — MT events need no protocol work. `app/include/zmk/split/transport/types.h` (packed `input_event`), `input_split.c:128-137`.
- **Phandle chain** works as long as the driver reports on its own DT device object (driver plan §5.1). `input_split.c:139`, `input_listener.c:404-405`.
- **Processor chain runs for every event type, including ABS, before dispatch** — so existing transform/scaler processors can already target MT codes once G2 lands (both have a `type` property, default `INPUT_EV_REL`). `input_listener.c:274-300` → `filter_with_input_config:212-242`; `input_processor_transform.c:83`, `input_processor_scaler.c:68`. Caveat: remainder tracking only binds for REL X/Y/WHEEL/HWHEEL codes (`input_listener.c:177-192`), so a remainder-tracking scaler gets no remainder on MT codes.
- **Split/HID endpoint machinery** is device-agnostic: the sink reuses the accumulate → sync → report → reset shape (`input_listener.c:302-336` shows it) but not the listener itself — one callback per input device, and the listener's mouse semantics are unused (§5).

---

## 2. Target architecture (absolute-data-first, single path)

```
IQS5xx chip (right half)
  │  RDY window → burst read 0x000F..0x0038 (gesture regs 0x000D/0x000E excluded — engine disabled at init)
  ▼
iqs5xx driver                                    [driver plan §6 + this doc §4]
  │  parse fingers → protocol-B ABS_MT frames (raw absolute contacts = the whole contract)
  │  single output path: no REL/BTN, no gesture side-channel, no chip-gesture fallback
  ▼
zmk,input-split (peripheral) → BLE split link → zmk,input-split (central)   [unchanged]
  │  disconnect: synthetic MT release injection → all-tip-up report (§7.2, G2)
  ▼
PTP sink (zmk,input-ptp — replaces tps43_listener on the dongle)            [this doc §5 — G1 fix]
  │  frame assembly: slots, tracking IDs, tip-up dwell, scan-time stamp
  ▼
Windows Precision Touchpad HID collection (PTP + Configuration TLCs — §8.2) [this doc §8 — G4]
  │  Windows: Settings → Touchpad; all gesture recognition happens host-side (§6)
```

One emission path (owner decision 2026-12-30): the driver emits **only** protocol-B `ABS_MT_*` frames; the old `mouse`/`mt`/`hybrid` mode matrix is retired — there is no cursor to drive, no clicks to synthesize, and no stock-ZMK compatibility requirement. Windows is the gesture engine and the UX surface.

### 2.1 Industry validation (researched 2026-12-30)

The architecture above was checked against how established PTP stacks actually process touchpad absolute data: Microsoft's Windows Precision Touchpad component guidelines (collection structure, sample descriptors, HCK requirements), the Linux kernel multi-touch protocol documentation, libinput's gesture/absolute-axis documentation, a real-world PTP-over-I2C firmware project (ESP32 + Elan/Goodix controllers), and Zephyr's only in-tree multitouch driver. Full source list: Appendix C. Headline: **the Rev 2 direction — raw absolute contacts as the device contract, gestures in the consumer layer — is exactly how the industry does it**, with several refinements folded back into §4–§8.

**Finding 1 — PTP devices report raw contacts; gestures are recognized downstream.** The Windows PTP collection (Digitizers page 0x0D, usage 0x05 "Touch Pad") input report carries per-contact Contact ID, X, Y, Tip Switch, Confidence, Width/Height, Pressure, Rotation plus report-level Contact Count/Scan Time/Buttons — and HCK states that unique contact identification is "essential for consistent and reliable gesture recognition", i.e. Windows performs tap/scroll/zoom recognition from contact data. Devices never emit gesture events in PTP mode. libinput does the same on Linux: it computes gesture state itself (pinch is delivered as "the delta x/y coordinates of that center, the relative angle of the fingers compared to the previous event, and the absolute scale compared to the initial finger position") and converts touchpad absolute data to pointer motion: "Touchpads are technically absolute devices but libinput converts the axis values to directional motion and posts events as relative events. Touchpads do not count as absolute devices in libinput." → validates §2's single-path architecture and §6's consumer-side gesture placement — and per the owner decision, the OS-native option is the *only* option built. (The ESP32 project's firmware ships dual `MOUSE_MODE`/`PTP_MODE` with controller-level activate switching — real hardware offers that dual-mode shape; we build only the PTP side.)

**Finding 2 — emission format = Linux Type B, change-only.** Type B separates contact packets with `ABS_MT_SLOT`, ends a transfer with a single sync, tracks contacts by `ABS_MT_TRACKING_ID` (≥ 0 opens, −1 destroys and frees the slot), and "only changes are propagated — the full state of each initiated contact has to reside in the receiving end." The documented minimal frames match §4.3's structure; §4.3 is updated to change-only emission (SLOT on switch, TRACKING_ID on start/release, axes on change) with an optional full-state re-emit knob for the wireless link. Kernel slot rules also bind: minimum slot value 0; advertise only as many slots as the hardware can report (IQS5xx → 5); a slot whose identity changed must be invalidated via its tracking ID (§5.2's implicit replace already does this).

**Finding 3 — contact-ID lifecycle matches the allocator.** Windows: the ID "must remain constant while the contact is detected and reported", unique among concurrent contacts, "reused once the previously associated contact is no longer detected"; no expected numeric range. Linux: unique over the contact's life, computed from raw data via bipartite matching (mtdev) when hardware doesn't provide it — a driver-side allocator is legitimate. §4.2's monotonic counter + reuse-after-release conforms.

**Finding 4 — field semantics refine the mapping.** Kernel docs define `ABS_MT_PRESSURE` as arbitrary units, usable for "any device with a spatial signal intensity distribution" — IQS touch strength is exactly that: PRESSURE ← strength, default on. `ABS_MT_TOUCH_MAJOR` is a *length* in surface units (max = sensor diagonal) — IQS's 1-byte area is a node count, not a length; `sqrt(area)` approximates a diameter in node units: optional, default off (§4.1 updated). The rectangular-contact recipe (TOUCH_MAJOR := max(X,Y), MINOR := min(X,Y), ORIENTATION := bool(X>Y)) does not apply — IQS provides no per-axis contact extent; Windows PTP's optional Width/Height fields simply stay unpopulated (§8.1).

**Finding 5 — HCK gates reshape two policies.** (a) "If a contact is stationary it shall be reported with stationary coordinates" plus minimum report rates of 125 Hz (single contact) / 100 Hz (multiple contacts) → §4.4 idle suppression is internal-link-only; the host-facing serializer must keep reporting stationary contacts (§8.1). (b) Too many contacts: the device "shall report an up for all contacts and buttons, and cease all reporting until all contacts have been removed" → §4.5 adopts this verbatim. Palm/spurious filtering is explicitly the controller's responsibility ("shall ensure that these are never reported to the host") — IQS hardware palm detection is the right layer, and our release-frame policy keeps phantoms from leaking downstream. Sensor-geometry gates (contacts within 2 mm of the pad edge, 0.5/1.5 mm linearity, ≥300 DPI logical resolution, 0,0 = top-left corner) are hardware/descriptor concerns (§8.1).

**Finding 6 — Zephyr's in-tree precedent exists but deviates; don't copy it.** `input_gt911.c` (Goodix — Zephyr's only in-tree MT-capable input driver) emits `INPUT_ABS_MT_SLOT` with hardware point IDs but then `INPUT_ABS_X/Y` (not `MT_POSITION_X/Y`), `BTN_TOUCH` per contact, and `sync=true` on *every* event — a Type A/B hybrid the ZMK listener would misread (BTN_TOUCH → left button per contact; every event treated as a frame end). It does corroborate two things we rely on: previous-points tracking for release detection (same shape as our frame state machine) and 16-bit coordinate assembly as `high << 8 | low` (the same convention assumed for IQS5xx — still verify empirically, driver plan §4.1/risk 1). Our spec follows Linux Type B for interoperability and future upstreamability.

---

## 3. Event vocabulary

### 3.1 Codes to add (Linux-verified values, Appendix A)

Needed set: `INPUT_ABS_MT_TOUCH_MAJOR 0x30`, `INPUT_ABS_MT_POSITION_X 0x35`, `INPUT_ABS_MT_POSITION_Y 0x36`, `INPUT_ABS_MT_TOOL_TYPE 0x37`, `INPUT_ABS_MT_TRACKING_ID 0x39`, `INPUT_ABS_MT_PRESSURE 0x3a` (`INPUT_ABS_MT_SLOT 0x2f` already exists). Optional: `MT_TOUCH_MINOR`, `MT_WIDTH_*`, `MT_ORIENTATION`, `MT_TOOL_X/Y`, `MT_DISTANCE` (hover, future ALP work).

Placement: add to `zephyr/include/zephyr/dt-bindings/input/input-event-codes.h` in the ZMK Zephyr fork (upstreamable, mirrors Linux uapi); the driver module additionally uses `#ifndef`-guarded local defines so it compiles against an unpatched tree. `MT_TOOL_FINGER` was **not** found in current Linux `input-event-codes.h` (grep verified) — if `MT_TOOL_TYPE` is used, confirm the value location at implementation; the field is optional anyway.

### 3.2 Sync model mapping (Linux ↔ Zephyr)

Linux **Type A** separates contacts with `SYN_MT_REPORT` (0x02) and ends with `SYN_REPORT`; **Type B** (ours) selects contacts with `ABS_MT_SLOT` and needs no per-contact sync marker (kernel MT protocol docs — review 3 correction; the mapping rule below already reflects Type B). Zephyr has no `EV_SYN` — each `struct input_event` carries a `sync` bool, and the ZMK listener flushes on `sync == true` (`input_listener.c:302`). Mapping rule for drivers and consumers:

- All events of one frame: `sync = false`.
- The **last event of the frame**: `sync = true`.
- Contact grouping inside a frame is implied by the `MT_SLOT` sequence (no per-contact SYN_MT_REPORT equivalent).

### 3.3 Vendor range considered and rejected

`INPUT_EV_VENDOR_START 0xf0`/`STOP 0xff` exist (`input-event-codes.h:30-31`) and a compact vendor "MT frame" event would fit in one transport payload — rejected: non-standard, needs custom parsing on every consumer, blocks reuse of the existing transform/scaler processors and any future upstream MT work. Standard `ABS_MT_*` keeps the stream interoperable.

---

## 4. Driver emission spec (protocol-B style, IQS5xx)

### 4.1 Frame parsing and field mapping

Per RDY frame the driver parses (driver plan §4.1/§6.5): finger count (0x0011) and up to 5 seven-byte blocks from 0x0016. Mapping to MT fields:

| IQS5xx field | MT field | Notes |
|---|---|---|
| slot index (memory-map position, stable per datasheet §5.2.6) | `MT_SLOT` | slot = chip-internal contact position |
| allocated contact ID (§4.2) | `MT_TRACKING_ID` | driver-side allocator; −1 on release |
| absolute X / Y (chip units) | `MT_POSITION_X` / `MT_POSITION_Y` | raw chip units, no driver scaling (consumer scales) |
| Touch strength (2 B) | `MT_PRESSURE` | kernel docs: pressure = arbitrary units for "spatial signal intensity distribution" — direct semantic match; default on |
| Touch area (1 B) | `MT_TOUCH_MAJOR` | TOUCH_MAJOR is a length in surface units; the area byte is not — approximate as `sqrt(area)` (sensor-node units); optional, default off (§2.1 finding 4) |
| — | `MT_TOOL_TYPE = finger` | optional; value location per §3.1 caveat |

### 4.2 Tracking-ID allocator

Chip slots are positions, not unique contacts: a lifting finger's slot can be reused by a new finger. Protocol-B consumers expect a contact-lifetime-unique ID. Driver maintains `slot → current_id` with a monotonic 32-bit counter (wrap is benign):

- Contact start on free slot: `id = ++counter`; store.
- Contact end (slot empty next frame): emit release with that `id`, free slot.
- Reconnect/peripheral reboot: counter restarts — consumers must treat IDs as opaque (the sink passes them through into the proven descriptor's 32-bit Contact Identifier field — §8.1; monotonicity within a boot is enough — Windows only requires constancy during the contact's lifetime and uniqueness among concurrent contacts).

### 4.3 Per-frame event sequence

```
for each active contact c (slot order):
    MT_SLOT(c.slot)                      sync=false   (only when the slot switched — Linux Type B: slot separates contact packets)
    MT_TRACKING_ID(c.id)                 sync=false   (only on contact start — Linux propagates changes only; release emits -1 below)
    MT_POSITION_X(c.x)                   sync=false   (only when changed ≥ deadband, §4.4)
    MT_POSITION_Y(c.y)                   sync=false   (only when changed ≥ deadband, §4.4)
    [MT_PRESSURE(c.strength)]            sync=false   (default field; on change)
    [MT_TOUCH_MAJOR(sqrt(c.area))]       sync=false   (optional, default off)
for each contact released this frame:
    MT_SLOT(s) + MT_TRACKING_ID(-1)      sync=false   (Linux: -1 destroys the contact and frees the slot for reuse)
last event of frame                      sync=true
```

Change-only propagation follows the Linux MT docs: "only changes are propagated — the full state of each initiated contact has to reside in the receiving end" — the sink's slot table (§5.1) is that receiving end. Because the split link is wireless and the consumer stateful, an optional `reemit-full-state` DT property (default off = standard change-only) re-emits all axes of all active contacts every frame: idempotent, self-healing under lost notifications, ~2× frame cost. **Rev 4:** this knob addressed per-event loss on the local Type B stream; the host-facing path no longer depends on it — the snapshot transport (gap plan §7.1 / G2b) makes each frame atomic over the split link.

### 4.4 Idle suppression and deadband

The sink serializes one PTP report on **every** sync it receives (§5.3), and split transport forwards every event. Therefore:

- **No frame, no sync when nothing is happening.** Zero active contacts and no change since the last frame → emit nothing (driver plan rule R1 extension; the gesture-side-channel clause is retired — single ABS_MT path). With contacts active, frames continue at the configured report period even when positions don't change: HCK requires stationary contacts to keep being reported (§4.4 caveat below); the deadband filters axis *updates*, never the frame cadence while contacts are down.
- `movement-deadband` DT property (chip counts, default 0 = emit every change): filters ±1-count jitter from stationary fingers; the chip's stationary threshold (0x0672, the §5.6 movement boundary) assists. **Correction (review 3):** Idle-Touch mode does *not* maintain the report cadence — §5.6 says a stationary touch makes the device *descend* to Idle-Touch with a lower duty cycle (separate period 0x057C–0x057D, timeout 0x0585), and `TP_EVENT` fires only on coordinate change or finger add/remove (§8.8.1), so a stationary finger can produce no RDY at all. The driver's active-contact polling schedule (driver plan §6.5) supplies the cadence; the stationary report rate on the wire = max(polling schedule, chip's current-mode period) — measure both at M4/G5 and raise the Idle-touch period via the DT override (`report-rate-idle-touch-ms`) if HCK stationary cadence requires it.
- Sink-side belt-and-braces (optional): drop zero-contact syncs so a stray sync cannot emit an empty report. Driver idle suppression keeps empty syncs from existing in normal operation; verify no endpoint keep-alive assumption depends on per-sync cadence before enabling (DT/Kconfig opt-in).
- **Scope caveat (host-facing):** the frame-cadence rule above exists precisely for the Windows-facing stream: HCK requires stationary contacts to keep being reported with stationary coordinates (minimum report rates 125 Hz single-contact / 100 Hz multi-contact) — the serializer (§8.1) must not drop or coalesce them. Deadband/suppression tuning is an internal-link (split) concern only. **Review 3 addition:** "keep reporting" means fresh frames with repeated coordinates on the polling schedule — not RDY-edge-dependent emission (a stationary finger raises no events); a contact that stops arriving must expire via the freshness deadline (§7.1), and the dongle must never replay stale frames indefinitely.

### 4.5 Status-flag policies

- **PALM_DETECT:** emit one full release frame (all contacts −1, sync), then suppress frames until palm clears; on clear, contacts reopen fresh. Never leave the consumer holding a phantom contact. This is the right layer for palm handling: HCK puts spurious-contact filtering on the controller ("shall ensure that these are never reported to the host") — IQS hardware palm detection does exactly that, and the release frame keeps phantoms from leaking downstream.
- **TOO_MANY_FINGERS:** adopt the Windows PTP policy verbatim — the device "shall report an up for all contacts and buttons, and cease all reporting until all contacts have been removed": emit the full release frame, then **latch** — resume only on a **valid zero-contact scan with the overflow flag clear** (`finger_count == 0 && !TOO_MANY_FINGERS`), not merely "count fits again" (review 3): §5.3 clears XY data during overflow, so a re-fit count with fingers still on the pad cannot prove release, and resuming there would reopen contacts that never lifted. The MS collection-page guidance to suppress excess newcomers while keeping existing contacts trackable is **not feasible on this chip** (existing contacts lose their XY during overflow — §5.3) — document the deviation; the HCK all-up-and-cease policy is the one IQS5xx can honor. LOG_WRN throttled. Host-side rule to respect: a frame with more contacts than the advertised maximum makes the host discard the entire frame — never exceed the configured max (IQS5xx reports up to 5; Windows PTP requires ≥3 concurrent contacts and ≤5; kernel rule: advertise only as many slots as the hardware can report).
- **I²C read failure:** driver plan R14 fail-safe release applies to the MT stream as a release frame after N consecutive failures.

### 4.6 No KEY events at all (Rev 3)

The driver emits **no** `BTN_*`/REL events — not `BTN_TOUCH` (which a listener would map to left button and the matrix-input feature to a key press, `physical_layouts.c:244-246`), not gesture-derived buttons. Clicks are Windows' job, derived from contacts (tap-to-click). The sink ignores any stray KEY events on the device (there are none).

### 4.7 Test pattern

Kconfig `INPUT_IQS5XX_TEST_PATTERN`: replace the I²C read with scripted synthetic frames (single-finger spiral, two-finger pinch, tap bursts, palm + too-many-fingers injections). Exercises the whole emission path — allocator, deadband, release frames, status policies — without hardware or fingers, and gives the sink-side work a deterministic source over the real split link.

---

## 5. Central PTP sink (ZMK change — G1)

The listener is **not** the consumer for this device. A new small consumer — `zmk,input-ptp` (DT: `compatible = "zmk,input-ptp"; device = <&tps43_split>;`) — registers an input callback on the split proxy device (same phandle contract as the listener, driver plan §5.1), assembles protocol-B frames, and serializes Windows PTP reports (§8.1). The listener stays untouched: its mouse semantics (REL accumulation, BTN→button-0 mapping, flush guard) are unused by an absolute-only pad, and leaving it alone keeps the REL-device path regression-free.

### 5.1 Per-instance state (static, ~120–160 B)

```c
struct ptp_sink_contact {
    bool active;
    bool tip_up_dwell;        // released last frame → one dwell report (§8.1)
    uint32_t tracking_id;     // passthrough — driver's 32-bit ID; proven descriptor's field width (§8.1)
    int16_t x, y;             // current position (chip units → logical at serialize)
    int16_t dwell_x, dwell_y; // last tip-set position, repeated in the dwell report
    uint8_t confidence;
};
struct ptp_sink_state {
    uint8_t current_slot;
    uint8_t active_count;
    struct ptp_sink_contact contacts[CONFIG_ZMK_INPUT_PTP_MAX_CONTACTS]; // default 5
    uint16_t scan_time_base;  // scan-time epoch handling (§8.1)
};
```

Static storage in the sink node's data — no input-thread stack impact (the central's default stack is tighter than the peripheral's 1024 B).

### 5.2 Event handling

```
MT_SLOT(v):        if v out of range 0..MAX_CONTACTS-1: drop + LOG_WRN — reject, never
                   clamp onto another finger's contact (review 3)
MT_TRACKING_ID(v):
    if v != -1:
        c = &contacts[current_slot]
        if c.active && c.id != id_of(v):
            // slot recycled onto a live contact — replacement rules (review 3):
            // the old ID keeps its LAST reported coordinates and gets exactly one
            // tip-up (dwell) report; defer opening the new contact while the table
            // would exceed MAX_CONTACTS + pending dwell; retire the pending release
            // only after the dwell report has been handed off. Test rapid reuse +
            // backpressure (§9.5).
            mark_dwell(c)
        if !c.active && slot_dwell_reported: open_contact(c, v)  // x/y init on first POSITION
        c.tip_up_dwell = false
    else:
        c = &contacts[current_slot]
        if c.active: mark_dwell(c)      // released: keep in table for one dwell report
MT_POSITION_X/Y(v): store into current contact (chip units)
MT_PRESSURE(v):     store (forwarded or dropped per §8.1 report shape)
other ABS codes: ignore
INPUT_EV_KEY/REL:   ignore (driver emits none — §4.6)
```

### 5.3 Frame sync handling

On `sync=true`, the sink serializes exactly one PTP report (§8.1):

1. **Report shape:** all contacts still active (tip=1, current positions) + contacts in tip-up dwell from the previous frame (tip=0, `dwell_x/dwell_y` = last tip-set position — MS release semantics, §8.1), Contact Count = active + dwell, Scan Time stamped from the sink-side 100 µs counter (§8.1).
2. **Dwell lifecycle:** a contact marked dwell is included in exactly this one report and dropped afterward (absent from the next) — matching the MS example table (§8.1).
3. **Coordinate mapping:** chip units → PTP logical range (linear scale from Resolution registers + pad dimensions, §8.1); origin/orientation per the 0,0 = top-left convention (chip FLIP/XY-switch already handled driver-side).
4. **State-only changes still report:** a sync with no axis deltas but an active contact still serializes (HCK stationary-contact rule, §4.4) — the report repeats current positions.
5. **Zero-contact sync with no dwell:** serialize an empty report (Contact Count 0) or drop it — implementation choice at G4; empty reports are legal and harmless to Windows.

### 5.4 Feature reports (Configuration collection + capabilities)

The sink (or the HID layer beside it) services the mandatory feature reports (§8.2): device capabilities (0x07: [Max Contacts 5, Button Type 0 = clickpad] shipped; **Button Type 2 = non-clickable also tested** per review 3 — a tap-only surface with Windows tap-to-click enabled *and* disabled), certification status (0x08: MS default 256-byte blob verbatim), Input Mode (0x04: default and active = 3). **Mode-0 policy (Rev 4, per the MS Configuration Collection — review 3):** the spec says a mode switch means "report all contacts and buttons as up, cease reporting via the current collection, and resume via the newly specified collection only after all contacts are physically up" — so on mode 0 (or any unknown value): emit the all-up frame, **silence the pad** (no PTP reports), and re-arm on mode 3 after physical lift; document Windows' behavior without claiming full mouse-mode support. The Rev 3 accept-and-stay-PTP default becomes a **tested alternative** (G4a). Note: the Swept shield enables `ZMK_POINTING` for all roles, so ZMK's independent mouse collection (0x03) *does* exist in shipped builds — either gate it off for the PTP-only product (decision point, §8.2) or treat mode 0 as a legitimate request; both paths get an acceptance test (§9.3/§9.5). **Selective Reporting / "Function Switch" (0x06):** Surface Switch is a real **per-host output gate** (ZMK profile index — the dongle serves multiple hosts): surface-off must suppress touch reports while keyboard/mouse input stays functional; test all four switch combinations, readback, mid-gesture changes, and reset defaults (review 3). **Observability:** every feature write is logged (value + profile) — mode/surface bugs must be visible in dongle logs. USB: HID class setup requests; BLE: per-report HIDS_REPORT characteristic instances in `hog.c` with Report Reference descriptors — plumbing exists in-tree (§8.2); property parity vs the proven stack is source-verified; G4a = device confirmation.

### 5.5 What stays out of the sink

Gesture recognition — Windows does it (§6 decision record). Axis transforms/scaling — chip-side (driver plan §5.3/§6.8). The sink is mechanism: frame assembly + serialization + endpoint send. This keeps the ZMK change minimal, additive (a new consumer node; no listener or processor-API changes), and upstreamable.

---

## 6. Gesture layer — decision record (owner, 2026-12-30)

**Decision: OS-native only.** Windows performs all gesture recognition from the raw contact stream. No gesture code exists anywhere in firmware or ZMK for this device.

Options considered:

| Option | Where gestures are computed | Verdict |
|---|---|---|
| A | IQS5xx chip gesture engine (0x06B7/0x06B8 enables, 0x06B9–0x06CE params, 0x000D/0x000E events) | **Rejected** — opaque semantics, GUI-coupled parameters, not the PTP contract; engine disabled at init (driver plan R15). Kept only as hardware reference (driver plan Appendix B). |
| B | Driver-side recognizer over the absolute stream | **Rejected** — reimplements in firmware what Windows does better and users can tune in Settings; adds peripheral CPU + DT surface + a second behavior source to debug. |
| C | ZMK gesture processor on the central (needs a `source_dev` processor-API extension) | **Rejected** — still reimplements host features, requires a core API change, and the sink design needs no processor injection at all. |
| D | Host OS over raw PTP digitizer reports | **Chosen — the product.** Windows shows Settings → Touchpad; tap-to-click, scroll, pinch, swipes are OS features (HCK: unique contact identification is "essential for consistent and reliable gesture recognition"; libinput does the same consumer-side on Linux). |

Consequences recorded elsewhere: §2 single-path architecture; §4.6 no KEY events; §5 sink is mechanism-only (frame assembly + serialization); §8 HID collection is core-path work; driver plan §6.7 (no gesture mapping), §7 (three stages), and the overlay migration keeps hardware + orientation properties only.

---

## 7. Split transport and disconnect hygiene

### 7.1 Split transport: snapshot frames as one delivery unit (Rev 4 rewrite — review 3 P0)

**Why per-event forwarding fails (all source-verified 2026-12-31).** The packed event value is 8 bytes (`{reg u8, sync u8, type u8, code u16, value i32}` — `service.h`) and the sender notifies **once per event** (`service.c` `send_input_event_callback` loop). A frame crosses three lossy queues before the sink:

| Stage | Depth | Overflow behavior |
|---|---|---|
| Zephyr input queue (`INPUT_QUEUE_MAX_MSGS`) | 16 | syswq context forces `K_NO_WAIT`; full queue → **silent drop** ("Event dropped, queue full" — `input.c`) |
| Split peripheral input queue (`ZMK_INPUT_SPLIT_MSG_QUEUE_SIZE`) | 32 | oldest event evicted to make room (`service.c` "Queue full - dropping one and retry") |
| Central event queue (`ZMK_SPLIT_BLE_CENTRAL_POSITION_QUEUE_SIZE`) | **5** | touch **and key events share it**; `k_msgq_put(..., K_NO_WAIT)` return unchecked (`central.c`) |

A missed key release on that shared queue-5 is a keyboard regression; losing a SLOT redirects coordinates, losing a TRACKING_ID orphans a contact, losing the final release leaves a finger down forever — and re-emitting axes of active contacts cannot repair a missing start or an empty final frame. Bandwidth arithmetic (corrected — the Rev 3 "1.6–4 kB/s" figure was ~8× too low): 13–24 B per event × 13–33 events/frame × 100–125 fps ≈ **13–30 kB/s** and 1.3–4 k notifications/s; a five-finger start with pressure is a 25-event burst. These are arithmetic scenarios, not measurements.

**Design (review 3 recommendation, adopted):** keep Type B `ABS_MT_*` for local consumers (debug, processors). Take a **complete snapshot before the first lossy queue** and transfer it as one unit:

```
touch-frame snapshot (new split characteristic, peripheral → central, notify):
  u16 seq          monotonic frame sequence (wrap-safe; gap = loss)
  u16 capture_ms   acquisition timestamp near the sensor read (wraps ~65 s)
  u8  active_mask  bit i = slot i has a live contact
  u8  status       SHOW_RESET / TOO_MANY_FINGERS / PALM_DETECT / RR_MISSED ...
  5 × { u32 tracking_id, u16 x, u16 y }   driver's 32-bit IDs pass through (§8.1)
  = 46-byte payload → split ATT MTU ≥ 49 (both ends are Zephyr — configurable;
    verify Zephyr's MTU-exchange behavior; fallback = bounded reassembly with
    sequence + completeness checks). Compact alternative: 1-byte generation per
    record instead of the 32-bit ID (31-byte payload, MTU ≥ 34) — the sink then
    remaps generation → wire ID; only needed if the MTU cannot be raised.
```

The sync flag costs no extra event (the frame *is* the sync unit); pressure stays local (the PTP report omits it — §8.1).

**Reliability rules:** a separate queue for touch frames (never shares the key-event queue); preserve contact transitions; coalesce only redundant movement; track the last state actually delivered to the host. A sequence gap triggers reconciliation (resync request over the existing central→peripheral channel → the peripheral sends a fresh snapshot). A lost final release expires via a **bounded freshness deadline** (frame age > deadline → the sink expires all contacts) even when no further frame arrives — no indefinite replay from the dongle. On split disconnect: invalidate the old **epoch** and have the sink release its committed contacts **directly** — the disconnect hook must bypass the event queues (the §7.2 injection path posts through the same lossy `input_report`; eleven best-effort events through a congested queue cannot guarantee cleanup). Reconnect requests **fresh state** (the peripheral sends a snapshot immediately on link-up, empty or not) even if the peripheral never rebooted.

**Cost after the change:** ~50–55 B/frame ≈ 5–7 kB/s and ~125 notifications/s at HCK rates — versus 13–30 kB/s + 1.3–4 k notifications/s per-event. Work item **G2b** (split service characteristic + peripheral TX hook — a weak symbol in ZMK core so the standalone driver module stays linkable — + central RX → sink callback + queue/seq/epoch logic). Prove the path (§10 sequencing) before G1 depends on it; measure at G5: queue high-water marks, sequence gaps, negotiated MTUs, host report intervals, keyboard p95/p99 latency vs a keyboard-only baseline (§9.2). Remaining mitigations if the link still strains: report-rate override (§4.2 policy) → connection-interval tuning.

### 7.2 Disconnect: synthetic MT release injection (work item G2)

Call site verified: `release_peripheral_input_subs()` (`central.c:121-128`) → `zmk_input_split_peripheral_disconnected(reg)` (`input_split.c:72-101`), which releases tracked KEY events only. Extend the disconnect path: after key releases, for the matching proxy device inject a release frame:

```
for slot in 0..MAX_CONTACTS-1:
    input_report(proxy.dev, INPUT_EV_ABS, INPUT_ABS_MT_SLOT, slot, false, K_NO_WAIT)
    input_report(proxy.dev, INPUT_EV_ABS, INPUT_ABS_MT_TRACKING_ID, -1, false, K_NO_WAIT)
input_report(proxy.dev, INPUT_EV_ABS, INPUT_ABS_MT_SLOT, 0, true, K_NO_WAIT)   // sync carrier
```

The sink's state machine closes every contact and serializes the all-tip-up dwell report (§5.3/§8.1) — Windows sees a clean gesture end, no stuck contacts. **Rev 4 (review 3):** the injection above still posts through the lossy event queues — under snapshot transport the reliable path is the sink releasing its **committed** contacts **directly** from a disconnect hook that bypasses the queues (G2b), with the old epoch invalidated; blind all-slot injection remains as the fallback for consumers without committed state. Distinguish a **split disconnect** (peripheral link lost — the sink must clean up) from a **host disconnect** (USB/BLE to Windows down — delivery to that host is impossible; clear its session state and resynchronize when the host returns). Reconnect semantics: the driver re-inits fresh (allocator monotonic within boot, new IDs); the sink starts from an empty table — and the peripheral sends a fresh snapshot on link-up even without a reboot, so neither side can hold stale contacts (§7.1).

### 7.3 Peripheral-side processors

`zmk,input-split` supports `input-processors` on the peripheral (runs before transport, `input_split.c:119-127`) — axis transforms could run peripherally to save link bytes. Not needed (orientation is chip-side — driver plan §5.3/§6.8; the sink applies no transforms); noted for bandwidth tuning later.

---

## 8. Host-facing PTP HID collection (core path — structure grounded; recognition investigation G4a)

Current ZMK state (verified): report IDs keyboard/LEDs `0x01`, consumer `0x02`, mouse `0x03` (`hid.h:75-78`); USB descriptor assembled in `app/src/hid.c`; BLE HID via ZMK's split/USB endpoint stack.

**Verified structure (Microsoft Windows Precision Touchpad component guidelines + community implementation, accessed 2026-12-30):**

- **Required top-level collections:** the Windows Precision Touchpad collection — Digitizers usage page **0x0D, usage 0x05 (Touch Pad)**, logical collection Finger (0x22) — plus a **Configuration collection** (0x0D/0x0E; §8.2). Optional: a basic mouse-mode collection and a firmware-update collection. **Rev 3 said "we ship none" — corrected (review 3):** the Swept shield enables `ZMK_POINTING` for all roles (`Kconfig.defconfig`), so ZMK's mouse collection (0x03) *is* present in shipped builds; decision point — gate it off for the PTP-only product (smaller descriptor, next bullet) or keep it and treat Input Mode 0 as legitimate (§5.4/§8.2).
- **Descriptor size budget (review 3 P0 — gating):** the PoC PTP descriptor alone is **493 bytes** (counted 2026-12-31); ZMK exposes a **single** Report Map (`hog.c` `read_hids_report_map` → `zmk_hid_report_desc`, ≈ **233 bytes** by macro expansion — keyboard + LEDs + consumer + mouse); one ATT attribute is capped at **512 bytes** (Core 61) — the composite map is ~726 B, **over the limit**, and no long-read or larger-MTU trick raises an attribute cap (the review's conservative lower bound — 493 + 32 keyboard bytes — already exceeds 512). G4a must build + parse the complete map with `sizeof(ble_report_map) <= 512` asserted, explicitly initialize HID globals at collection boundaries (ZMK's mouse collection ends with Logical Min −32768 / Max +32767 — `hid.h:211–230` — and HID globals persist across collections, so appended PTP items would inherit them and could flip field signedness), and try in order: (1) budget existing collections (disable the `ZMK_POINTING` mouse collection for the PTP-only product; keep keyboard/consumer), (2) a compact PTP descriptor (shared global items; note the MS sample and the proven PoC both use per-finger Logical collections — a flat-array rewrite deviates and needs Windows re-validation), (3) prototype a **separate second HID service** and verify Windows discovers both. The USB descriptor has no 512-byte cap — keep USB as an independent host test throughout.
- **Per-contact fields (proven descriptor layout — §8.1):** Contact Identifier (usage 0x51 — width is descriptor-defined: 2 bits in the MS sample, **32 bits in the proven PoC descriptor**; copy the proven layout), Tip Switch (1 bit, 0x42), **Confidence (0x47 — MANDATORY per the MS contact table; review 3 correction — the Rev 3 "optional" label was wrong; ship constant 1, §8.1)**, X/Y (16 bits, Generic Desktop 0x30/0x31); Width/Height/Pressure/Rotation omitted (the proven set omits them too); report level: Scan Time (0x56), Contact Count (0x54, 8 bits), Button 1 (1 bit + padding — present in the proven descriptor, held at 0 for buttonless pads). Proven payload = **49 bytes + 1 report-ID byte** (§8.1).
- **Feature reports:** device capabilities (ID 0x07: Maximum Contacts 0x55 + Button Type 0x59, 2 × 8 bits — proven set [5, 0] = clickpad), certification status (ID 0x08: vendor page 0xFF, usage 0xC5, 256 bytes), optional latency-mode hint (not in the proven set).
- **Coordinate conventions:** logical min/max must ensure ≥300 DPI input resolution across the full range on both axes; physical min/max + units from sensor geometry; **0,0 = top-left corner**. Derive the logical range from IQS Resolution registers (0x066E–0x0670) + pad dimensions; verify origin/orientation against the top-left convention (chip FLIP_X/FLIP_Y/switch-xy, 0x0669, handles mirroring driver-side).
- **Release semantics differ from protocol B:** a lifted contact is reported with **Tip Switch cleared at its last position** (not removed from the report) — the sink serializer (§5.3) must bridge our `TRACKING_ID = −1` release frames into tip-up contacts at last position, kept visible for exactly one dwell report, then absent (§8.1).
- **HCK gates to design against:** report rate ≥ **125 Hz single-contact / 100 Hz multi-contact** (verify IQS5xx minimum period at G5 — register 0x057A "Report rate active" is in **ms**; driver plan R16); stationary contacts keep reporting (§4.4 cadence rule: frames continue while contacts are down); contact ID constant for the contact lifetime (§4.2 allocator ✓); too many contacts → report up for all + cease until the surface clears (§4.5 ✓); sensor geometry: contacts within 2 mm of the pad edge, 0.5 mm linearity (1.5 mm near edges) — hardware/module checks, not firmware; depressible-button activation force 150–180 g for clickpad mechanics (Swept's pad is tap-only — Windows derives tap-to-click from contacts, so no device-side click reporting is needed).
- **Contact counts:** Windows PTP requires ≥3 concurrent / ≤5 maximum reported contacts; IQS5xx reports up to 5 ✓; the host discards an entire frame that exceeds the advertised maximum.

**Still open (G4a — gating, re-scoped 2026-12-30):** BLE PTP inbox recognition is **proven** (PeronGH PoC — §8.2, risk 1); wired USB from the nRF52840 dongle remains the fallback. What remains: ZMK HOGP conformance (GATT property parity source-decoded — holds; per-report characteristic instances + report-ref descriptors for 0x04–0x08; ATT MTU vs the 256-byte blob — §8.2), buttonless/mode-0 hard acceptance (§9.3), host matrix beyond Win11 (Win10 spot-check), macOS/Linux host behavior (plain-digitizer handling) — nice-to-have, Windows is the target. Non-certified-device behavior is settled: ship the MS default blob (§8.2).

**Core path (Rev 3):** this collection *is* the deliverable — the sink serializes into it from the first working build; there is no mouse-emulation tier for this device (ZMK's 0x03 mouse report stays for other pointing devices). Real-world precedent for dual-mode hardware: the ESP32-Precision-TouchPad firmware runs `MOUSE_MODE`/`PTP_MODE` with per-controller `activate_mouse()`/`activate_ptp()` switching — we build only the PTP side (owner decision).

### 8.1 Report serialization spec (MS guidelines + community implementation, accessed 2026-12-30)

- **Per contact — byte layout copied verbatim from the proven PoC descriptor** (`PeronGH/BLE-PTP-PoC` `src/hid_descriptor.rs`, a byte-for-byte translation of imbushuo `WellspringT2.h`/`Hid.h`; local copy scratch `poc_hid_descriptor.rs`, verified 2026-12-30): **payload = 49 bytes + 1 report-ID byte (0x05)** = 5 contacts × 9 B + Scan Time 2 B + Contact Count 1 B + Button 1 B. Per contact (9 B): Confidence (1 bit, 0x47) + Tip Switch (1 bit, 0x42) + 6 bits padding → 1 B; **Contact Identifier = 32 bits** (0x51, logical max 0xFFFFFFFF — width is descriptor-defined: the MS published sample uses 2 bits; we copy the proven field); X (16 bits, 0x30) + Y (16 bits, 0x31), Unit Exponent −2 / cm. Width/Height/Pressure/Rotation omitted — the proven descriptor omits them too (and omitting Pressure avoids the Mechanical Force obligation). Field order, bit packing, and report-ID bytes are copied verbatim; the 49-byte length is a consequence of that layout, not a specification in itself. Range values are per-module constants (coordinate-items bullet below) — the only part that differs from the proven descriptor.
- **Contact ID mapping — passthrough:** the proven field is 32 bits, so the driver's 32-bit monotonic tracking IDs pass through as-is; **no pool, no truncation** (the earlier 4-bit pool design is retired). MS semantics hold trivially: unique among concurrent contacts, constant for the contact's lifetime; reuse after dwell is permissive and monotonic IDs never collide (§4.2 allocator unchanged; §5.1 state stores uint32).
- **Report level:** Contact Count (8 bits, 0x54, logical max 127 — **includes** tip-up dwell contacts), Scan Time (16 bits, 0x56 — relative digitizer time in **100 µs units** (Unit Exponent −4 / Second in the proven descriptor), delta from the first frame after an inactivity period, 2-byte wrap, identical for all contacts in a frame; sink-side counter off `k_uptime`, chip Previous Cycle Time 0x000C as alternative source), **Button 1 (0x09/0x01, 1 bit + 7 bits padding) — present in the proven descriptor; held at 0** for the buttonless pad (Windows derives tap-to-click from contacts; the caps report declares Button Type 0 = clickpad).
- **Tip-up dwell rule (MS PTP-collection-page example table, verified):** a released contact appears in exactly one further report — Tip Switch = 0 at its last tip-set position — counted in that report's Contact Count; absent from all later reports. Example: contact 1 tip-set in reports 1–5, report 6 = tip 0 @ last position (count still 2), reports 7+ absent; contact 2 lifts at report 11 (tip 0, count 1). The sink's dwell flag (§5.1/§5.3) implements exactly this.
- **Confidence (0x47 — MANDATORY per the MS contact table; review 3 correction):** forward all contacts the chip reports with confidence = 1. The MS guidance is that devices "should not hide any contacts in firmware processing, but should forward all contacts to the host, and indicate the confidence" (the host tracks accidental contacts from the flag); Win11 24H2 additionally allows free confident/non-confident transitions, each continuous segment treated as an independent contact lifetime — constant 1 is unaffected. **IQS limitation to document:** palm/spurious contacts are suppressed in hardware (XY cleared during palm/overflow), so a constant confidence cannot demonstrate palm classification — verify the palm-enable bit (0x0669 b3) and thresholds at init readback. Deriving confidence from touch strength is an option, not a requirement.
- **Coordinate items:** logical min/max from IQS Resolution registers (0x066E/0x0670) ensuring ≥300 DPI across the full range on both axes; physical min/max from sensor active area; unit items copied from the proven descriptor (Unit Exponent −2 / cm — "himetric" in the MS docs applies only to registry offset values, not to report axes); **0,0 = top left — datasheet-confirmed**: §8.10.6 defines value[0][0] = first Tx + first Rx ("thus top left"), last Tx/Rx = bottom right, and 16-bit values are high-byte-first (FLIP_X/FLIP_Y/switch-xy handle user orientation on top). Per-module figures (Module datasheet v1.06, Aug 2025): TPS43 = 43×40 mm pad / 2048×1792 counts → ~1210×1138 DPI; TPS65 = 65×49 mm / 3072×2048 → ~1200×1062 DPI — both far above the 300 DPI gate; logical range = native counts; **physical range in descriptor units (review 3): with Unit Exponent −2 (cm), physical maxima encode as hundredths of a cm — TPS43 43×40 mm → X = 430, Y = 400; TPS65 65×49 mm → X = 650, Y = 490** (the Rev 3 "physical range = pad mm" wording was wrong — mm would encode 10× too large); define the dongle-side **post-orientation** logical maxima, physical dimensions and contact limit in shared board data (the right overlay sets `switch-xy` — the axis swap changes which resolution maps to X/Y), check against sensor readback and all four corners, and keep the caps report's Max Contacts equal to the effective sensor limit; HID descriptors are static per build → per-board constants. The MS sensor-size guidance (Device Integration page: minimum 32×64 mm, recommended ~65×105 mm) is a certification-class module-design figure; neither TPS module fully meets it — recognition is descriptor-driven, not size-gated (community precedent, §2.1).

### 8.2 Collections and feature reports (mandatory)

- **Configuration collection** (Digitizers 0x0D/0x0E — no input reports, two feature reports):
  - **Input Mode** (feature ID 0x04, usage 0x52): 0 = mouse collection, 3 = PTP collection. Not persisted across power cycles or host-initiated resets (USB reset, HID I²C/SPI HIR); may persist across device-initiated resets. Unknown values → treat as 0. **Rev 3 said "no mouse collection" — corrected (review 3):** the Swept shield enables `ZMK_POINTING` for all roles, so ZMK's independent mouse collection (0x03) *does* exist in shipped builds; decision point — gate it off for the PTP-only product (smaller descriptor, §8 size budget) or keep it and treat mode 0 as legitimate. **Mode-0 policy (Rev 4, per the MS Configuration Collection — review 3):** the spec says a mode switch means "report all contacts and buttons as up, cease reporting via the current collection, and resume via the newly specified collection only after all contacts are physically up" — so on mode 0 (or any unknown value): emit the all-up frame, **silence the pad** (no PTP reports), and re-arm on mode 3 after physical lift; document Windows' behavior without claiming full mouse-mode support. The Rev 3 accept-and-stay-PTP default becomes a **tested alternative** (G4a, §9.3): either way, no enumeration drop, no mode thrash, keyboard/mouse unaffected. Proven-descriptor quirk (copy verbatim): the feature sits inside a Finger logical collection with logical max 5.
  - **Selective Reporting** — shipped in the proven descriptor as the **"Function Switch" feature report, ID 0x06** (Surface Switch 0x57 + Button Switch 0x58, 1 bit each + 6 bits padding, Physical collection): default both on at cold boot; we report surface contacts only (no integrated buttons). Selective reporting governs which inputs may generate RDY/interrupts — matches the driver's TP_EVENT-only event mode.
- **PTP collection feature reports:** device capabilities — **ID 0x07: [Maximum Contacts (0x55), Touchpad Button Type (0x59)], 2 × 8 bits; the proven set ships [5, 0] (0 = clickpad)**; **certification status (ID 0x08, vendor page 0xFF, usage 0xC5, 256 bytes) — mandatory; ship the MS default blob verbatim.** MS collection page (verified 2026-12-30): a device that does not communicate a signed PTPHQA blob "must still report (any) 256-bytes" (the default sample blob is published there, starts 0xfc 0x28 0xfe 0x84 …); without a valid blob a device "will not function on Windows 8.1", and "Windows will not interact with devices that use the HID Touchpad usage but do not expose a certification status". Uncertified is a property of the blob's contents, not a reason to omit the report. **Blob source verified byte-level (2026-12-30):** the PoC's `PTPHQA_BLOB` matches the MS default sample **256/256 bytes** (local copy: scratch `poc_feature_reports.rs`; upstream attributes it to imbushuo `Hid.h`, which is the MS sample) — the serializer must not alter it. **ATT MTU strategy (chosen default):** serve the full 256-byte value; reads truncated by the negotiated ATT MTU are tolerated — MTU negotiation is host-driven (Windows chose 23 → 20-byte payload in the PoC, and Win11 accepted it), so "request ≥256 on connect" is not a device-side lever. G4a checks: (i) Zephyr's GATT-server behavior when reading a 256-byte characteristic at small MTU (truncate vs error — ESP-IDF truncated; ZMK's stack must truncate the same way or negotiate up); (ii) if a target Windows build rejects truncated reads, implement the MS segmented certification-report variant (sample-descriptor page) as fallback. **Transfer-size matrix (review 3 P0 — three different transfers):** (1) **BLE touch notification** — the Report Reference identifies ID 5; the 49-byte body needs **ATT MTU ≥ 52** for one complete notification (≥ 53 if the HOGP value carries the report ID — confirm the value format at G4a; ESP-IDF buffers include it). MTU 23 carries only 20 bytes. **Record the negotiated MTU on the dongle–host connection and capture the full payload** — the PoC's 20-byte truncation log is from the *read* path and does not establish the notification MTU; if Windows stays at 23 during live touch, the BLE touch path is dead at this payload size (G4a viability gate). (2) **BLE certification read** — serve all 256 bytes with offset-aware reads (`bt_gatt_attr_read` handles the offset by construction); at MTU 23 a Read Response carries up to **22 bytes**; a test client should reconstruct all 256 via Read Blob even if Windows stops early. (3) **USB touch input** — with ID 5 the transfer is **50 bytes** (ID + body): inspect the built endpoint descriptor and set a 64-byte interrupt IN endpoint for a single packet (the **Zephyr default is 16** — `HID_INTERRUPT_EP_MPS`, verified `subsys/usb/device/class/hid/Kconfig:34-36`); verify the separate 257-byte control response for ID 8 including its ID.
- **Wire level:** USB descriptor + BLE report map paths in ZMK core (G4). **Feature-report plumbing exists in-tree** (resolved 2026-12-30): `usb_hid.c` services FEATURE-type (0x300) GET/SET; `hog.c` exposes per-report HIDS_REPORT (0x2A4D) characteristics with read/write handlers (HIDS_FEATURE 0x03 = report-type tag in the Report Reference descriptor); the smooth-scrolling Resolution Multiplier is a working precedent on both transports — PTP feature reports extend that pattern (`hid.h` `HID_FEATURE()` macro + report-body structs), no stack research needed. **Report-ID scheme:** prefer the proven PoC descriptor's scheme (byte-for-byte imbushuo `WellspringT2.h` translation: 0x05 touchpad input; 0x04 input-mode, 0x06 function-switch, 0x07 device-caps, 0x08 PTPHQA features) over a single invented 0x04 — the PoC is what Windows has actually answered. **Prior art (verified 2026-12-30):** `badjeff/zmk-hid-ptp` and `latincompass/zmk-hid-ptp` add a Windows PTP Digitizer collection to ZMK as a secondary USB HID instance (`CONFIG_USB_HID_DEVICE_COUNT=2`, HID_1), converting MT_SLOT+ABS_X/Y/Z slot reports into 5-contact PTP reports with host-ready keepalive and `mt-slot-offset` multi-pad support. Different shape from our central BLE sink (USB-only, peripheral-side; their event vocabulary is the Zephyr MT_SLOT+ABS_X/Y/Z convention vs our Linux-ABS_MT choice — driver plan risk 12) — borrow the tested descriptor layout, feature-report handling and Windows-specific behaviors, not the integration shape. Review both before G4. **Report-ID space:** ZMK claims only 0x01–0x03 today (keyboard/LEDs, consumer, mouse — `hid.h`, verified in-tree), so 0x04–0x08 are free for the PTP collection. **GATT-property conformance (source-decoded 2026-12-30 — parity holds; device test remains):** proven stack decoded from ESP-IDF `components/esp_hid/src/ble_hidd.c` attribute records: **one characteristic per report** (each with a Report Reference descriptor, 0x2908, carrying the report ID); properties = input **READ|NOTIFY** (+CCCD), output **READ|WRITE|WRITE_NR**, **feature READ|WRITE** (no WNR, no NOTIFY); protocol-mode READ|WRITE_NR, control point WRITE_NR, report map/info READ. ZMK `hog.c` verified: identical per-report structure; input characteristics READ|NOTIFY + CCC (identical); the existing feature precedent (mouse smooth-scrolling) declares READ|WRITE|WRITE_WITHOUT_RESP — a conforming **superset** of the proven feature set; LED output READ|WRITE|WNR (identical to the proven output). ⇒ the PTP collection needs **no property changes**: input 0x05 copies the existing input pattern; features 0x04/0x06/0x07/0x08 copy the existing feature pattern (WNR is benign). The work is new characteristic instances + report-ref structs + read/write handlers + Kconfig gating. G4a device test (one reflash + pairing): Windows reads/writes all four feature reports and receives input notifications on the new characteristics; escalation only if rejected (e.g., drop WNR to match the proven set exactly — cheap to try).

---

## 9. Testing and verification

### 9.1 Driver-side (no hardware needed beyond a flash)

- `INPUT_IQS5XX_TEST_PATTERN` scripted frames (§4.7): allocator correctness (ID uniqueness, release pairing), deadband, palm/too-many-fingers release frames, frame-cadence rule.
- Log-based: frame dumps behind `CONFIG_INPUT_IQS5XX_LOG_FRAME_DATA`; init identity block (driver plan §9.2).

### 9.2 Sink/split-side (patched ZMK on the dongle)

- Test pattern from the peripheral → real split link → dongle logs: sink slot table tracks contacts; every sync serializes exactly one PTP report; dwell report appears once per released contact (§8.1); stationary finger → frames continue, positions repeat (§4.4).
- **Disconnect hygiene:** start a two-finger gesture, kill peripheral power → dongle injects release frame → one all-tip-up report, host shows no stuck contacts; reconnect → clean state.
- **Bandwidth/latency (review 3 metrics):** frame rate at target report period with 2 and 5 contacts **while typing on both halves**; queue high-water marks (input 16 / peripheral 32 / central 5), sequence gaps, lost transitions, negotiated split + host MTUs, host report intervals; keyboard p95/p99 latency vs a keyboard-only baseline — **agree the latency limits before the run**. Pass: no lost key transitions or stuck modifiers at five moving fingers.

### 9.3 Windows-native acceptance (Stage 3 gate)

- **Recognition (gating, G4a):** Settings → Bluetooth & devices → Touchpad shows the device (BLE first; wired USB fallback per §11 risk 1).
- **Native gestures:** tap-to-click, two-finger scroll (+ direction/speed settings), pinch zoom, three/four-finger swipes — all Windows-derived from our contact stream.
- **Contact fidelity:** IDs stable through contact lifetimes (gesture continuity); 5 concurrent contacts; frames never exceed the advertised maximum; scan time monotonic per spec.
- **Hygiene:** palm rest → no phantom contacts/gestures; too-many-fingers → clean abort (all-up + cease); stationary finger → Windows holds the contact (no drop).
- **Buttonless-PTP binding (hard acceptance, G4a):** binds with the proven buttonless layout — Button Type 0 (clickpad) in the caps report, Button 1 bit held at 0 — and Settings → Touchpad shows it; tap-to-click works, derived by Windows from contacts. **Button Type 2 (non-clickable) also tested** with the Windows tap-to-click setting both enabled and disabled (review 3). Mouse-collection presence follows the §8.2 ZMK_POINTING decision (the Rev 3 "no mouse collection" claim was wrong for shipped builds).
- **Input Mode 0 request:** Windows sends Set_Report (feature 0x04) value 0 → per the §8.2/§5.4 spec policy the device reports all-up, ceases PTP reporting, and re-arms on mode 3 after physical lift (accept-and-stay tested as the alternative); either way: no enumeration drop, no mode thrash, keyboard/mouse unaffected, and Windows' behavior is documented, not assumed (review 3).
- **Capabilities + cert acceptance:** the [5, 0] caps report is accepted and Windows does not demand a mouse collection; the 256-byte certification read succeeds or truncates per the §8.2 MTU default without breaking enumeration.

### 9.4 Regression

- REL devices (trackpoint-style) unaffected: the listener is untouched; the sink is a separate consumer on the split proxy.
- Matrix-input feature (`physical_layouts.c`) unaffected; the driver emits no KEY/ABS_X events (§4.6).
- Keyboard path (kscan, keymap, behaviors) untouched; mouse report (0x03) path untouched for other devices.
- Possible host-test harness: `app/tests/matrix-input` uses `INPUT_EV_ABS` in native_sim keymaps — a native-sim MT harness for the sink logic may be feasible (research item; on-device logging + Windows behavior are the default oracles).

### 9.5 Reproducible acceptance matrix (review 3, 2026-12-31)
| Reproducible test | Pass condition |
|---|---|
| A+B down, A lifts, B moves, C reuses A's slot | B keeps its ID; A gets exactly one tip-up; C gets a new ID |
| Two contacts, alternate X-only updates | Only the intended contact moves; no coordinate jumps |
| Hold still 10 s, then lift | Stable coordinates, valid scan-time wrap, exactly one release; repeat with RDY disconnected → bounded recovery |
| Five → overflow → four → zero → one → one all-up | One all-up, silence at four, fresh start after zero; no report ever contains six contacts |
| Drop start / middle / final frame independently | No partial state reaches Windows; a missing final release expires within the freshness deadline |
| Disconnect with queued events, reconnect with a finger held | No stale event reopens a contact; fresh snapshot follows the reconnect policy (§7.1) |
| Five moving fingers while typing on both halves | No lost key transitions or stuck modifiers; record latency distribution and sustainable contact rate |
Sequencing (review 3): **G4a and M1 run in parallel** (synthetic 1–5-contact source directly on the dongle with the complete HID map; USB and BLE checked independently; right-half logging of all five blocks, RDY, status flags, acquisition times) → **split path proven before G1 depends on it** (G2b snapshot replay while typing; §9.2 metrics; latency limits agreed before the run) → **integrate and regress**: build all five matrix entries from a clean manifest; verify Windows Settings, tap, scroll, pinch and three/four-finger gestures; fresh pairing, bonded reconnect, USB/BLE switching. A USB host connection still leaves the right-half-to-dongle BLE link in place — it isolates the host transport and does not resolve split reliability.

---

## 10. Work breakdown and milestones

| ID | Work | Size | Depends on | Acceptance |
|---|---|---|---|---|
| **G0** | MT event codes into Zephyr fork dt-bindings (+ module `#ifndef` fallback) | S | — | codes compile in driver + app; no redefinition warnings |
| **G4a** | **HOGP-conformance validation (gating, re-scoped 2026-12-30):** BLE PTP inbox recognition is **proven** by a public PoC (PeronGH/BLE-PTP-PoC: ESP32-S3 over BLE HOGP with a standard PTP descriptor — Windows 11 pairs, reads the feature reports, sets Input Mode = 3, cursor moves; no host driver). G4a is now: (a) replicate that conformance in ZMK's `hog.c` — property parity source-decoded 2026-12-30 (ZMK's per-report characteristics match/exceed the proven esp_hidd sets: input READ|NOTIFY identical; feature READ|WRITE|WNR ⊇ proven READ|WRITE — §8.2), so G4a = device confirmation: new characteristic instances + report-ref descriptors for 0x04–0x08, Windows reads/writes all feature reports + input notifications; ATT MTU vs the 256-byte certification blob (PoC: truncated to 20 bytes, still accepted; §8.2 chosen default: truncate-tolerant, segmented variant as fallback); (b) **hard acceptance** (§9.3 tests): buttonless PTP binds cleanly with the proven layout (Button Type 0 clickpad, Button 1 bit held at 0; mouse-collection presence per the §8.2 ZMK_POINTING decision), and the Input Mode 0 response is validated (spec-policy mode-0 handling or the tested accept-and-stay alternative); (c) tip-up dwell + scan-time semantics vs the MS example; (d) host matrix beyond Win11 (Win10 spot-check; note: barryblueice's ESP32 haptics project reports degraded BLE-mode gestures in *their* implementation — full 5-contact gesture behavior under ZMK HOGP stays a validation item). The ESP32 descriptor is a byte-for-byte imbushuo `WellspringT2.h` translation — structural template. **Rev 4 additions (review 3):** (e) **descriptor size budget** — build + parse the complete map (keyboard, consumer, smooth-scrolling mouse, PTP enabled), assert `sizeof(ble_report_map) <= 512`, explicitly initialize HID globals at collection boundaries, budget existing collections before compacting the PTP descriptor (ZMK map ≈ 233 B + PoC 493 B ≈ 726 B > 512 — §8); (f) **transfer sizes** — BLE touch notification needs ATT MTU ≥ 52/53 + full-payload capture (the PoC truncation log is read-path only), offset-aware cert read + Read Blob reconstruction, USB `HID_INTERRUPT_EP_MPS` ≥ 64 (Zephyr default 16) + the 257-B control response for ID 8 (§8.2); (g) synthetic 1–5-contact source on the dongle with the complete map, USB and BLE checked independently. | spike | — | conformance delta list + descriptor-budget verdict; USB fallback decision only if ZMK HOGP cannot conform; serialization spec locked (§8.1) |
| **G3** | Driver MT emitter: contact-lifecycle state machine, ID allocator, deadband, palm/too-many policies, report-rate config, test pattern (driver plan M2 scope, Rev 3) | M | — | start immediately (no ZMK dependencies); M2 checklist on hardware |
| **G2b** | **Split touch-frame transport (review 3 P0 — §7.1):** new split characteristic + peripheral TX path (weak `zmk_split_send_touch_frame` hook in ZMK core so the standalone driver module stays linkable) + central RX → sink callback; dedicated queue (never shares the key-event queue); seq / capture-time / epoch; freshness deadline; snapshot-on-connect; disconnect hook releases committed contacts directly (bypasses the event queues); split MTU ≥ 49 (verify Zephyr negotiation; fallback = bounded reassembly with sequence + completeness checks) | L | G0 | known snapshots replayed over the real link: zero lost transitions under 5-finger + typing load; queue high-water / seq-gap / MTU / latency metrics recorded (§9.2); keyboard p95/p99 within the pre-agreed limits |
| **G1** | Central PTP sink (§5): `zmk,input-ptp` node + slot table + snapshot/frame consumption + serialization hook + endpoint path | M | G0, G4a, G2b | test-pattern frames → valid PTP reports on the wire; REL devices regression-clean |
| **G4** | HID PTP collection (§8): descriptor (report IDs per the proven PoC scheme — §8.2), report serialization per §8.1, feature reports (capabilities, input mode, selective reporting, **MS default certification blob**), GATT properties per HOGP spec, USB + BLE report maps | L | G4a, G1 | Windows parses the collection; capabilities/feature reports answer correctly |
| **G2** | Split disconnect MT release injection (§7.2) | S | G1 | disconnect mid-gesture → one all-tip-up report, clean host state; reconnect → fresh operation |
| **G5** | Rate/latency tuning: chip report period (0x057A) vs HCK 125/100 Hz — **do not blindly write a period below chip capability** (it only sets RR_MISSED); keep the GUI default or an achievable value (DT override per §4.2 policy), verify via Previous Cycle Time (0x000C) + RR_MISSED (0x0010 b3); typical per-variant rates ≈100/135/190 Hz (IQS550/572/525 — HCK is a certification target, not a recognition gate); split BLE parameters (7.5 ms connection interval ⇒ ~3.75 ms average / 7.5 ms worst-case one-hop latency budget on top of the chip period); **stationary cadence (review 3):** the stationary report rate on the wire = max(polling schedule, chip Idle-touch period 0x057C–0x057D) — measure sensor cadence and host report cadence separately; raise the Idle-touch period via the DT override if HCK stationary cadence requires it; agree latency limits before the run | S | G1+G4 | M5 acceptance: touch at full rate with no keyboard-latency regression (p95/p99 vs keyboard-only baseline within pre-agreed limits) **and** sustained 5-contact behavior; §9.5 matrix green |

Sequencing (review 3, 2026-12-31): **G4a and M1 run in parallel from day one** — G4a starts with the descriptor budget and transfer sizes (§8/§8.2) plus a synthetic 1–5-contact source directly on the dongle with the complete HID map (USB and BLE checked independently); M1 brings up the sensor on the right half (all five blocks, RDY, status flags, acquisition times logged). **The split path is proven (G2b snapshot replay while typing, §9.2 metrics) before G1 depends on it.** G0 → G2b → G1 build the internal pipeline; G4 lands the collection; G5 tunes with pre-agreed latency limits. Integration and regression (§9.5): all five matrix entries built from a clean manifest. The old G4 (processor API `source_dev` extension + gesture processor) is **retired** with Option C — the sink is a callback consumer and needs no processor injection.

---

## 11. Risks (gap-specific)

| # | Risk | Mitigation |
|---|---|---|
| 1 | ~~BLE recognition unproven~~ **Proven by public PoC** (PeronGH/BLE-PTP-PoC, verified 2026-12-30): ESP32-S3 over BLE HOGP with a standard PTP descriptor — Windows 11 pairs, reads feature reports, sets Input Mode = 3, cursor moves, **no host driver**. Residual risk narrows to ZMK-side HOGP conformance (GATT characteristic properties — **source-decoded 2026-12-30: parity holds, ZMK's sets match/exceed the proven esp_hidd** (§8.2); per-report characteristic instances + report-ref descriptors for 0x04–0x08; ATT MTU vs the 256-byte blob) plus hosts beyond Win11. | G4a = conformance delta list, not go/no-go. Wired USB from the dongle (nRF52840 USB HID — established recognition path) remains the fallback if ZMK HOGP cannot conform — still OS-native. **Note (review 3):** a USB host connection still leaves the right-half-to-dongle BLE link in place — it isolates the host transport and does not resolve split reliability (G2b covers that independently) |
| 2 | ~~Feature-report support unknown~~ **Resolved: support exists in-tree** — `usb_hid.c` FEATURE-type GET/SET + `hog.c` per-report HIDS_REPORT characteristics (smooth-scroll Resolution Multiplier = working precedent on both transports); `hid.h` `HID_FEATURE()` macro + report-body structs. **Caveat (source-resolved 2026-12-30):** ZMK's current feature characteristic declares READ\|WRITE\|WRITE_WITHOUT_RESP; the proven esp_hidd feature characteristic decodes to READ\|WRITE — ZMK's set is a conforming superset, so property parity holds (§8.2); G4a = device confirmation. | G4 = extension work: Configuration-collection + capabilities feature report IDs/bodies/descriptor items + per-report characteristic instances & report-ref descriptors (properties already conform — §8.2); no stack research needed |
| 3 | Split loss/bandwidth at HCK-target rates (per-event: 13–30 kB/s + 1.3–4 k notifications/s through three lossy queues — depths 16/32/5; a lost SLOT/ID/final-release corrupts sink state irreparably) | **Snapshot frame transport (G2b, §7.1):** one 46-B frame per sync through a dedicated queue path, seq + freshness + epoch; ~5–7 kB/s and ~125 notifications/s after the change; proven before G1; measured at G5 (§9.2 metrics) |
| 4 | Non-certified device behavior in Windows (certification-status report; Settings presentation without HLK) | G4a validation; recognition expected descriptor-driven — community precedent (ESP32 project) suggests non-certified PTP works |
| 5 | Sink state vs lost split notifications | Superseded for the host path by the snapshot transport (§7.1/G2b: atomic frames, seq-gap resync, freshness expiry, epoch + direct sink release on disconnect); `reemit-full-state` remains a local Type B knob (§4.3) |
| 6 | Tracking-ID semantics across reconnect | IDs opaque to consumers; allocator monotonic within boot; sink starts empty on reconnect; the peripheral sends a fresh snapshot on link-up even without a reboot (no stale-contact window — §7.1) |
| 7 | No existing MT/PTP test harness | test-pattern injection (§4.7) + on-device logs + Windows behavior as the oracle (§9.3); native_sim harness as research (§9.4) |
| 8 | Tip-up dwell / scan-time exact semantics | MS collection-page example table verified (§8.1); HID-analyzer validation at G4 |
| 9 | Composite BLE Report Map exceeds the 512-byte ATT attribute limit (~726 B: PoC PTP descriptor 493 B + ZMK map ≈ 233 B) | §8 budget: G4a build + parse + `sizeof ≤ 512` assert; HID globals initialized at collection boundaries (ZMK mouse collection ends with Logical Min −32768 — `hid.h:211–230`); budget collections (ZMK_POINTING gating) → compact descriptor (deviation — re-validate with Windows) → separate HID service prototype; USB unaffected (independent host test) |

(The old rows about listener-patch quality, G4 API coordination, flush-guard empty reports, and matrix cross-talk are retired with the sink-only design: the listener is untouched and no processor injection exists.)

---

## Appendix A — Verified event code values

Linux `include/uapi/linux/input-event-codes.h` (fetched 2026-12-30, torvalds/master):

```
SYN_REPORT 0x00  SYN_CONFIG 0x01  SYN_MT_REPORT 0x02  SYN_DROPPED 0x03   (EV_SYN — Zephyr has no EV_SYN; sync bool replaces it)

ABS_MT_SLOT          0x2f   (exists in Zephyr already)
ABS_MT_TOUCH_MAJOR   0x30
ABS_MT_TOUCH_MINOR   0x31
ABS_MT_WIDTH_MAJOR   0x32
ABS_MT_WIDTH_MINOR   0x33
ABS_MT_ORIENTATION   0x34
ABS_MT_POSITION_X    0x35
ABS_MT_POSITION_Y    0x36
ABS_MT_TOOL_TYPE     0x37
ABS_MT_BLOB_ID       0x38
ABS_MT_TRACKING_ID   0x39
ABS_MT_PRESSURE      0x3a
ABS_MT_DISTANCE      0x3b
ABS_MT_TOOL_X        0x3c
ABS_MT_TOOL_Y        0x3d
```

Zephyr current state (`zephyr/include/zephyr/dt-bindings/input/input-event-codes.h`): `INPUT_EV_KEY 0x01`, `INPUT_EV_REL 0x02`, `INPUT_EV_ABS 0x03`, `INPUT_EV_MSC 0x04`, `INPUT_EV_DEVICE 0xef`, `INPUT_EV_VENDOR_START 0xf0`, `INPUT_EV_VENDOR_STOP 0xff`; multitouch: only `INPUT_ABS_MT_SLOT 0x2f` (line 241).

## Appendix B — Evidence index (file:line, verified this session)

- `app/src/pointing/input_listener.c:123-124` — empty `handle_abs_code` stub; `:274-300` dispatch after processor chain; `:302-336` sync flush; `:177-192` remainder binding (REL codes only); `:404-405` `INPUT_CALLBACK_DEFINE` on `device` phandle.
- `app/src/pointing/input_split.c:20-27` proxy table (reg = split node reg); `:43-70` central forward; `:72-101` disconnect key release; `:117-139` peripheral handler + callback registration.
- `app/src/split/bluetooth/central.c:121-128` — `release_peripheral_input_subs` → disconnect hook.
- `app/include/drivers/input_processor.h:19-24, 38-47` — entry/state structs, TODO comment; no source-device handle.
- `app/src/pointing/input_processor_transform.c:40-69, 83` — in-place code/value mutation, `type` property.
- `app/src/pointing/input_processor_scaler.c:23-60, 68` — mul/div scaling with remainder, `type` property.
- `app/src/pointing/input_processor_behaviors.c:32-65` — behavior-binding side channel (precedent for processor side effects).
- `app/src/physical_layouts.c:217-259` — matrix-input ABS_X/Y + BTN_TOUCH consumer; unknown-code LOG_WRN.
- `app/include/zmk/hid.h:75-78` — report IDs 0x01/0x02/0x03; mouse report layout.
- `zephyr/include/zephyr/dt-bindings/input/input-event-codes.h:25-31, 241` — EV codes, vendor range, single MT code.
- Linux uapi header — MT/SYN values (Appendix A).
- `zephyr/drivers/input/input_gt911.c:146-193` — Zephyr's only in-tree MT-capable input driver; precedent and deviations (§2.1 finding 6).

## Appendix C — Industry references (accessed 2026-12-30)

- Microsoft, *Windows Precision Touchpad Collection* — learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-windows-precision-touchpad-collection — collections, per-contact usages, Contact ID / X-Y / Tip Switch semantics, contact-count rules, ≥300 DPI logical resolution, 0,0 = top-left, tip-up dwell example table (released contact: exactly one further report with tip 0 at last position, counted in Contact Count).
- Microsoft, *Sample Report Descriptors* — …/touchpad-sample-report-descriptors — descriptor structure: Digitizers 0x0D, Touch Pad 0x05, Finger 0x22, Tip Switch 0x42, Contact Identifier 0x51, X 0x30 / Y 0x31 (Generic Desktop), Scan Time 0x56, Contact Count 0x54, Buttons.
- Microsoft, *Required HID Top-Level Collections* — …/touchpad-required-hid-top-level-collections — PTP collection + Configuration collection mandatory; mouse-mode and firmware-update collections optional.
- Microsoft, *Module Design for Windows HCK Requirements* — …/touchpad-module-design-for-windows-hck-requirements — report rate 125 Hz single / 100 Hz multi, stationary-contact reporting, linearity 0.5/1.5 mm, 2 mm edge rule, spurious/palm filtering = controller responsibility, too-many-contacts policy, contact-ID reliability for gesture recognition.
- Linux kernel, *Multi-touch (MT) Protocol* — kernel.org/doc/Documentation/input/multi-touch-protocol.txt — Type A/B, slots, tracking IDs (−1 = removal), change-only propagation, field semantics (PRESSURE = spatial signal intensity; TOUCH_MAJOR = length in surface units), slot rules.
- libinput, *Gestures* and *Absolute axes* — wayland.freedesktop.org/libinput/doc/latest/ — consumer-side gesture computation (logical center deltas, finger angle, absolute scale); "Touchpads are technically absolute devices but libinput converts the axis values to directional motion and posts events as relative events."
- ESP32-Precision-TouchPad (community PTP-over-I2C firmware, Elan/Goodix controllers) — github.com/barryblueice/ESP32-Precision-TouchPad, `main/main/i2c/I2C_HID_Report.h` (source-verified 2026-12-30) — compact 29-byte PTP report (packed struct: fingers[5] × {1 B tip/confidence/id flags + u16 x + u16 y} + scan time + count + buttons) — a **different, more compact layout than the proven 49-byte PoC descriptor, which remains the normative template (§8.1)**; MOUSE_MODE/PTP_MODE dual-mode precedent (`activate_mouse()`/`activate_ptp()`), logical/physical descriptor population from sensor resolution; full descriptor + feature-report handling in the repo — secondary reference for G4.
- Microsoft, *Configuration Collection* — …/touchpad-configuration-collection — mandatory second collection (0x0D/0x0E): Input Mode feature report (0x52: 0 = mouse, 3 = PTP; persistence rules; unknown → 0), Selective Reporting (surface 0x57 / button 0x58, default on); no input reports.
- Microsoft, *Buttons, Report Level Usages* — …/touchpad-buttons-report-level-usages — Buttons 1–3 (0x09/0x01–0x03) **Optional**; activation-force semantics apply to clickpads with depressible buttons (tap-only surfaces omit them).
- Microsoft, *Device Integration* — …/touchpad-device-integration — sensor size minimum 32×64 mm / recommended ~65×105 mm; physical descriptor items; integrated-keyboard placement offsets.
- Zephyr in-tree: `zephyr/drivers/input/input_gt911.c` — MT reporting precedent (deviations documented, §2.1 finding 6).