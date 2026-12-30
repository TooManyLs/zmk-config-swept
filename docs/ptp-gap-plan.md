# ZMK PTP Gap Plan — Consuming Multitouch Data

**Status:** proposal — Rev 3 (OS-native Windows PTP only; owner decision 2026-12-30)
**Date:** 2026-12-30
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

Linux protocol B frames contacts with `SYN_MT_REPORT` between contacts and `SYN_REPORT` at frame end. Zephyr has no `EV_SYN` — each `struct input_event` carries a `sync` bool, and the ZMK listener flushes on `sync == true` (`input_listener.c:302`). Mapping rule for drivers and consumers:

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

Change-only propagation follows the Linux MT docs: "only changes are propagated — the full state of each initiated contact has to reside in the receiving end" — the sink's slot table (§5.1) is that receiving end. Because the split link is wireless and the consumer stateful, an optional `reemit-full-state` DT property (default off = standard change-only) re-emits all axes of all active contacts every frame: idempotent, self-healing under lost notifications, ~2× frame cost.

### 4.4 Idle suppression and deadband

The sink serializes one PTP report on **every** sync it receives (§5.3), and split transport forwards every event. Therefore:

- **No frame, no sync when nothing is happening.** Zero active contacts and no change since the last frame → emit nothing (driver plan rule R1 extension; the gesture-side-channel clause is retired — single ABS_MT path). With contacts active, frames continue at the configured report period even when positions don't change: HCK requires stationary contacts to keep being reported (§4.4 caveat below); the deadband filters axis *updates*, never the frame cadence while contacts are down.
- `movement-deadband` DT property (chip counts, default 0 = emit every change): filters ±1-count jitter from stationary fingers; the chip's own stationary threshold (0x0672) and Idle-Touch mode do most of this work already.
- Sink-side belt-and-braces (optional): drop zero-contact syncs so a stray sync cannot emit an empty report. Driver idle suppression keeps empty syncs from existing in normal operation; verify no endpoint keep-alive assumption depends on per-sync cadence before enabling (DT/Kconfig opt-in).
- **Scope caveat (host-facing):** the frame-cadence rule above exists precisely for the Windows-facing stream: HCK requires stationary contacts to keep being reported with stationary coordinates (minimum report rates 125 Hz single-contact / 100 Hz multi-contact) — the serializer (§8.1) must not drop or coalesce them. Deadband/suppression tuning is an internal-link (split) concern only.

### 4.5 Status-flag policies

- **PALM_DETECT:** emit one full release frame (all contacts −1, sync), then suppress frames until palm clears; on clear, contacts reopen fresh. Never leave the consumer holding a phantom contact. This is the right layer for palm handling: HCK puts spurious-contact filtering on the controller ("shall ensure that these are never reported to the host") — IQS hardware palm detection does exactly that, and the release frame keeps phantoms from leaking downstream.
- **TOO_MANY_FINGERS:** adopt the Windows PTP policy verbatim — the device "shall report an up for all contacts and buttons, and cease all reporting until all contacts have been removed": emit the full release frame, suppress until the contact count is back within the reportable range, then start fresh (chip clears XY data anyway — driver plan R9; LOG_WRN throttled). Host-side rule to respect: a frame with more contacts than the advertised maximum makes the host discard the entire frame — never exceed the configured max (IQS5xx reports up to 5; Windows PTP requires ≥3 concurrent contacts and ≤5; kernel rule: advertise only as many slots as the hardware can report).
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
MT_SLOT(v):        current_slot = clamp(v, 0, MAX_CONTACTS-1)
MT_TRACKING_ID(v):
    if v != -1:
        c = &contacts[current_slot]
        if c.active && c.id != id_of(v): close_contact(c)   // implicit replace (defensive)
        if !c.active: open_contact(c, v)                    // x/y init on first POSITION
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

The sink (or the HID layer beside it) services the mandatory feature reports (§8.2): device capabilities (0x07: [Max Contacts 5, Button Type 0 = clickpad]), certification status (0x08: MS default 256-byte blob verbatim), Input Mode (0x04: default and active = 3; a mode-0 request → accept-and-stay-PTP per §8.2 — G4a hard acceptance, §9.3), Selective Reporting / "Function Switch" (0x06: surface on; button switch irrelevant — no buttons). USB: HID class setup requests; BLE: per-report HIDS_REPORT characteristic instances in `hog.c` with Report Reference descriptors — plumbing exists in-tree (§8.2); property parity vs the proven stack is source-verified; G4a = device confirmation.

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

### 7.1 Bandwidth

Per-event forwarding over BLE (verified: transport struct fits any triplet). Worst case 5 contacts × ~6 events + releases ≈ 33 events/frame; typical 2-contact frame ≈ 13–15 events ≈ 130–240 B with framing. At the HCK-target report periods (0x057A "Report rate active" is in **ms**: ≤ 8 ms = 125 Hz single-contact, ≤ 10 ms = 100 Hz multi) that is ≈ 1.6–4 kB/s payload worst case — comparable to key-scan bursts the split link already carries, but **must be measured** at M5 including typing-latency impact. Mitigations in order: frame deadband (§4.4) → drop optional fields (PRESSURE) → raise report-rate period (0x057A) → BLE connection-interval/latency tuning → batched-frame transport event (new transport type; invasive, last resort).

### 7.2 Disconnect: synthetic MT release injection (work item G2)

Call site verified: `release_peripheral_input_subs()` (`central.c:121-128`) → `zmk_input_split_peripheral_disconnected(reg)` (`input_split.c:72-101`), which releases tracked KEY events only. Extend the disconnect path: after key releases, for the matching proxy device inject a release frame:

```
for slot in 0..MAX_CONTACTS-1:
    input_report(proxy.dev, INPUT_EV_ABS, INPUT_ABS_MT_SLOT, slot, false, K_NO_WAIT)
    input_report(proxy.dev, INPUT_EV_ABS, INPUT_ABS_MT_TRACKING_ID, -1, false, K_NO_WAIT)
input_report(proxy.dev, INPUT_EV_ABS, INPUT_ABS_MT_SLOT, 0, true, K_NO_WAIT)   // sync carrier
```

The sink's state machine closes every contact and serializes the all-tip-up dwell report (§5.3/§8.1) — Windows sees a clean gesture end, no stuck contacts. Blind injection across all slots avoids needing sink state in the split layer; a stray injection into an unconfigured device is dropped harmlessly. Reconnect semantics: the driver re-inits fresh (allocator monotonic within boot, new IDs); the sink starts from an empty table — no warp, no stale contacts.

### 7.3 Peripheral-side processors

`zmk,input-split` supports `input-processors` on the peripheral (runs before transport, `input_split.c:119-127`) — axis transforms could run peripherally to save link bytes. Not needed (orientation is chip-side — driver plan §5.3/§6.8; the sink applies no transforms); noted for bandwidth tuning later.

---

## 8. Host-facing PTP HID collection (core path — structure grounded; recognition investigation G4a)

Current ZMK state (verified): report IDs keyboard/LEDs `0x01`, consumer `0x02`, mouse `0x03` (`hid.h:75-78`); USB descriptor assembled in `app/src/hid.c`; BLE HID via ZMK's split/USB endpoint stack.

**Verified structure (Microsoft Windows Precision Touchpad component guidelines + community implementation, accessed 2026-12-30):**

- **Required top-level collections:** the Windows Precision Touchpad collection — Digitizers usage page **0x0D, usage 0x05 (Touch Pad)**, logical collection Finger (0x22) — plus a **Configuration collection** (0x0D/0x0E; §8.2). Optional: a basic mouse-mode collection (we ship none — Input Mode stays 3 = PTP, §8.2) and a firmware-update collection.
- **Per-contact fields (proven descriptor layout — §8.1):** Contact Identifier (usage 0x51 — width is descriptor-defined: 2 bits in the MS sample, **32 bits in the proven PoC descriptor**; copy the proven layout), Tip Switch (1 bit, 0x42), Confidence (0x47, optional), X/Y (16 bits, Generic Desktop 0x30/0x31); Width/Height/Pressure/Rotation omitted (the proven set omits them too); report level: Scan Time (0x56), Contact Count (0x54, 8 bits), Button 1 (1 bit + padding — present in the proven descriptor, held at 0 for buttonless pads). Proven payload = **49 bytes + 1 report-ID byte** (§8.1).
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
- **Confidence:** forward all contacts the chip reports with confidence = 1 (the chip's palm/too-many-fingers filtering is the spurious-contact layer — HCK puts that on the controller; filtered contacts never reach the stream). Deriving confidence from touch strength is an option, not a requirement.
- **Coordinate items:** logical min/max from IQS Resolution registers (0x066E/0x0670) ensuring ≥300 DPI across the full range on both axes; physical min/max from sensor active area; unit items copied from the proven descriptor (Unit Exponent −2 / cm — "himetric" in the MS docs applies only to registry offset values, not to report axes); **0,0 = top left — datasheet-confirmed**: §8.10.6 defines value[0][0] = first Tx + first Rx ("thus top left"), last Tx/Rx = bottom right, and 16-bit values are high-byte-first (FLIP_X/FLIP_Y/switch-xy handle user orientation on top). Per-module figures (Module datasheet v1.06, Aug 2025): TPS43 = 43×40 mm pad / 2048×1792 counts → ~1210×1138 DPI; TPS65 = 65×49 mm / 3072×2048 → ~1200×1062 DPI — both far above the 300 DPI gate; logical range = native counts, physical range = pad mm; HID descriptors are static per build → per-board constants. The MS sensor-size guidance (Device Integration page: minimum 32×64 mm, recommended ~65×105 mm) is a certification-class module-design figure; neither TPS module fully meets it — recognition is descriptor-driven, not size-gated (community precedent, §2.1).

### 8.2 Collections and feature reports (mandatory)

- **Configuration collection** (Digitizers 0x0D/0x0E — no input reports, two feature reports):
  - **Input Mode** (feature ID 0x04, usage 0x52): 0 = mouse collection, 3 = PTP collection. Not persisted across power cycles or host-initiated resets (USB reset, HID I²C/SPI HIR); may persist across device-initiated resets. Unknown values → treat as 0. Our device has **no mouse collection**: default and only active mode = 3. **Mode-0 response (defined default, G4a hard acceptance — §9.3):** the device accepts the Set_Report at transport level but stays in PTP mode (register clamps to 3; no stall during enumeration); NAK is the fallback if testing shows Windows requires explicit rejection — either way the device never leaves mode 3 and Windows must keep treating it as a PTP touchpad. Proven-descriptor quirk (copy verbatim): the feature sits inside a Finger logical collection with logical max 5.
  - **Selective Reporting** — shipped in the proven descriptor as the **"Function Switch" feature report, ID 0x06** (Surface Switch 0x57 + Button Switch 0x58, 1 bit each + 6 bits padding, Physical collection): default both on at cold boot; we report surface contacts only (no integrated buttons). Selective reporting governs which inputs may generate RDY/interrupts — matches the driver's TP_EVENT-only event mode.
- **PTP collection feature reports:** device capabilities — **ID 0x07: [Maximum Contacts (0x55), Touchpad Button Type (0x59)], 2 × 8 bits; the proven set ships [5, 0] (0 = clickpad)**; **certification status (ID 0x08, vendor page 0xFF, usage 0xC5, 256 bytes) — mandatory; ship the MS default blob verbatim.** MS collection page (verified 2026-12-30): a device that does not communicate a signed PTPHQA blob "must still report (any) 256-bytes" (the default sample blob is published there, starts 0xfc 0x28 0xfe 0x84 …); without a valid blob a device "will not function on Windows 8.1", and "Windows will not interact with devices that use the HID Touchpad usage but do not expose a certification status". Uncertified is a property of the blob's contents, not a reason to omit the report. **Blob source verified byte-level (2026-12-30):** the PoC's `PTPHQA_BLOB` matches the MS default sample **256/256 bytes** (local copy: scratch `poc_feature_reports.rs`; upstream attributes it to imbushuo `Hid.h`, which is the MS sample) — the serializer must not alter it. **ATT MTU strategy (chosen default):** serve the full 256-byte value; reads truncated by the negotiated ATT MTU are tolerated — MTU negotiation is host-driven (Windows chose 23 → 20-byte payload in the PoC, and Win11 accepted it), so "request ≥256 on connect" is not a device-side lever. G4a checks: (i) Zephyr's GATT-server behavior when reading a 256-byte characteristic at small MTU (truncate vs error — ESP-IDF truncated; ZMK's stack must truncate the same way or negotiate up); (ii) if a target Windows build rejects truncated reads, implement the MS segmented certification-report variant (sample-descriptor page) as fallback.
- **Wire level:** USB descriptor + BLE report map paths in ZMK core (G4). **Feature-report plumbing exists in-tree** (resolved 2026-12-30): `usb_hid.c` services FEATURE-type (0x300) GET/SET; `hog.c` exposes per-report HIDS_REPORT (0x2A4D) characteristics with read/write handlers (HIDS_FEATURE 0x03 = report-type tag in the Report Reference descriptor); the smooth-scrolling Resolution Multiplier is a working precedent on both transports — PTP feature reports extend that pattern (`hid.h` `HID_FEATURE()` macro + report-body structs), no stack research needed. **Report-ID scheme:** prefer the proven PoC descriptor's scheme (byte-for-byte imbushuo `WellspringT2.h` translation: 0x05 touchpad input; 0x04 input-mode, 0x06 function-switch, 0x07 device-caps, 0x08 PTPHQA features) over a single invented 0x04 — the PoC is what Windows has actually answered. **Prior art (verified 2026-12-30):** `badjeff/zmk-hid-ptp` and `latincompass/zmk-hid-ptp` add a Windows PTP Digitizer collection to ZMK as a secondary USB HID instance (`CONFIG_USB_HID_DEVICE_COUNT=2`, HID_1), converting MT_SLOT+ABS_X/Y/Z slot reports into 5-contact PTP reports with host-ready keepalive and `mt-slot-offset` multi-pad support. Different shape from our central BLE sink (USB-only, peripheral-side; their event vocabulary is the Zephyr MT_SLOT+ABS_X/Y/Z convention vs our Linux-ABS_MT choice — driver plan risk 12) — borrow the tested descriptor layout, feature-report handling and Windows-specific behaviors, not the integration shape. Review both before G4. **Report-ID space:** ZMK claims only 0x01–0x03 today (keyboard/LEDs, consumer, mouse — `hid.h`, verified in-tree), so 0x04–0x08 are free for the PTP collection. **GATT-property conformance (source-decoded 2026-12-30 — parity holds; device test remains):** proven stack decoded from ESP-IDF `components/esp_hid/src/ble_hidd.c` attribute records: **one characteristic per report** (each with a Report Reference descriptor, 0x2908, carrying the report ID); properties = input **READ|NOTIFY** (+CCCD), output **READ|WRITE|WRITE_NR**, **feature READ|WRITE** (no WNR, no NOTIFY); protocol-mode READ|WRITE_NR, control point WRITE_NR, report map/info READ. ZMK `hog.c` verified: identical per-report structure; input characteristics READ|NOTIFY + CCC (identical); the existing feature precedent (mouse smooth-scrolling) declares READ|WRITE|WRITE_WITHOUT_RESP — a conforming **superset** of the proven feature set; LED output READ|WRITE|WNR (identical to the proven output). ⇒ the PTP collection needs **no property changes**: input 0x05 copies the existing input pattern; features 0x04/0x06/0x07/0x08 copy the existing feature pattern (WNR is benign). The work is new characteristic instances + report-ref structs + read/write handlers + Kconfig gating. G4a device test (one reflash + pairing): Windows reads/writes all four feature reports and receives input notifications on the new characteristics; escalation only if rejected (e.g., drop WNR to match the proven set exactly — cheap to try).

---

## 9. Testing and verification

### 9.1 Driver-side (no hardware needed beyond a flash)

- `INPUT_IQS5XX_TEST_PATTERN` scripted frames (§4.7): allocator correctness (ID uniqueness, release pairing), deadband, palm/too-many-fingers release frames, frame-cadence rule.
- Log-based: frame dumps behind `CONFIG_INPUT_IQS5XX_LOG_FRAME_DATA`; init identity block (driver plan §9.2).

### 9.2 Sink/split-side (patched ZMK on the dongle)

- Test pattern from the peripheral → real split link → dongle logs: sink slot table tracks contacts; every sync serializes exactly one PTP report; dwell report appears once per released contact (§8.1); stationary finger → frames continue, positions repeat (§4.4).
- **Disconnect hygiene:** start a two-finger gesture, kill peripheral power → dongle injects release frame → one all-tip-up report, host shows no stuck contacts; reconnect → clean state.
- **Bandwidth/latency:** frame rate at target report period with 2 and 5 contacts; typing-latency regression while touching (BLE connection-interval impact).

### 9.3 Windows-native acceptance (Stage 3 gate)

- **Recognition (gating, G4a):** Settings → Bluetooth & devices → Touchpad shows the device (BLE first; wired USB fallback per §11 risk 1).
- **Native gestures:** tap-to-click, two-finger scroll (+ direction/speed settings), pinch zoom, three/four-finger swipes — all Windows-derived from our contact stream.
- **Contact fidelity:** IDs stable through contact lifetimes (gesture continuity); 5 concurrent contacts; frames never exceed the advertised maximum; scan time monotonic per spec.
- **Hygiene:** palm rest → no phantom contacts/gestures; too-many-fingers → clean abort (all-up + cease); stationary finger → Windows holds the contact (no drop).
- **Buttonless-PTP binding (hard acceptance, G4a):** binds with the proven buttonless layout — Button Type 0 (clickpad) in the caps report, Button 1 bit held at 0, **no mouse collection** — and Settings → Touchpad shows it; tap-to-click works, derived by Windows from contacts.
- **Input Mode 0 request:** Windows sends Set_Report (feature 0x04) value 0 while no mouse collection exists → device responds per the §8.2 default (stays PTP, no stall) and Windows continues to treat it as a PTP touchpad (no enumeration drop, no mode thrash).
- **Capabilities + cert acceptance:** the [5, 0] caps report is accepted and Windows does not demand a mouse collection; the 256-byte certification read succeeds or truncates per the §8.2 MTU default without breaking enumeration.

### 9.4 Regression

- REL devices (trackpoint-style) unaffected: the listener is untouched; the sink is a separate consumer on the split proxy.
- Matrix-input feature (`physical_layouts.c`) unaffected; the driver emits no KEY/ABS_X events (§4.6).
- Keyboard path (kscan, keymap, behaviors) untouched; mouse report (0x03) path untouched for other devices.
- Possible host-test harness: `app/tests/matrix-input` uses `INPUT_EV_ABS` in native_sim keymaps — a native-sim MT harness for the sink logic may be feasible (research item; on-device logging + Windows behavior are the default oracles).

---

## 10. Work breakdown and milestones

| ID | Work | Size | Depends on | Acceptance |
|---|---|---|---|---|
| **G0** | MT event codes into Zephyr fork dt-bindings (+ module `#ifndef` fallback) | S | — | codes compile in driver + app; no redefinition warnings |
| **G4a** | **HOGP-conformance validation (gating, re-scoped 2026-12-30):** BLE PTP inbox recognition is **proven** by a public PoC (PeronGH/BLE-PTP-PoC: ESP32-S3 over BLE HOGP with a standard PTP descriptor — Windows 11 pairs, reads the feature reports, sets Input Mode = 3, cursor moves; no host driver). G4a is now: (a) replicate that conformance in ZMK's `hog.c` — property parity source-decoded 2026-12-30 (ZMK's per-report characteristics match/exceed the proven esp_hidd sets: input READ|NOTIFY identical; feature READ|WRITE|WNR ⊇ proven READ|WRITE — §8.2), so G4a = device confirmation: new characteristic instances + report-ref descriptors for 0x04–0x08, Windows reads/writes all feature reports + input notifications; ATT MTU vs the 256-byte certification blob (PoC: truncated to 20 bytes, still accepted; §8.2 chosen default: truncate-tolerant, segmented variant as fallback); (b) **hard acceptance** (§9.3 tests): buttonless PTP binds cleanly with the proven layout (Button Type 0 clickpad, Button 1 bit held at 0, no mouse collection), and the Input Mode 0 response is validated; (c) tip-up dwell + scan-time semantics vs the MS example; (d) host matrix beyond Win11 (Win10 spot-check; note: barryblueice's ESP32 haptics project reports degraded BLE-mode gestures in *their* implementation — full 5-contact gesture behavior under ZMK HOGP stays a validation item). The ESP32 descriptor is a byte-for-byte imbushuo `WellspringT2.h` translation — structural template. | spike | — | conformance delta list for ZMK HOGP; USB fallback decision only if ZMK HOGP cannot conform; serialization spec locked (§8.1) |
| **G3** | Driver MT emitter: contact-lifecycle state machine, ID allocator, deadband, palm/too-many policies, report-rate config, test pattern (driver plan M2 scope, Rev 3) | M | — | start immediately (no ZMK dependencies); M2 checklist on hardware |
| **G1** | Central PTP sink (§5): `zmk,input-ptp` node + slot table + serialization hook + endpoint path | M | G0, G4a | test-pattern frames → valid PTP reports on the wire; REL devices regression-clean |
| **G4** | HID PTP collection (§8): descriptor (report IDs per the proven PoC scheme — §8.2), report serialization per §8.1, feature reports (capabilities, input mode, selective reporting, **MS default certification blob**), GATT properties per HOGP spec, USB + BLE report maps | L | G4a, G1 | Windows parses the collection; capabilities/feature reports answer correctly |
| **G2** | Split disconnect MT release injection (§7.2) | S | G1 | disconnect mid-gesture → one all-tip-up report, clean host state; reconnect → fresh operation |
| **G5** | Rate/latency tuning: chip report period (0x057A) vs HCK 125/100 Hz — **do not blindly write a period below chip capability** (it only sets RR_MISSED); keep the GUI default or an achievable value, verify via Previous Cycle Time (0x000C) + RR_MISSED (0x0010 b3); typical per-variant rates ≈100/135/190 Hz (IQS550/572/525 — HCK is a certification target, not a recognition gate); split BLE parameters (7.5 ms connection interval ⇒ ~3.75 ms average / 7.5 ms worst-case one-hop latency budget on top of the chip period) | S | G1+G4 | M5 acceptance: touch at full rate with no keyboard-latency regression **and** sustained 5-contact behavior (no degradation beyond the §7.1 ladder) |

Sequencing: **G3 and G4a start immediately** (the driver has no ZMK dependencies; the investigation gates everything host-facing). G0 → G1 → G2 build the internal pipeline; G4 lands the collection; G5 tunes. The old G4 (processor API `source_dev` extension + gesture processor) is **retired** with Option C — the sink is a callback consumer and needs no processor injection.

---

## 11. Risks (gap-specific)

| # | Risk | Mitigation |
|---|---|---|
| 1 | ~~BLE recognition unproven~~ **Proven by public PoC** (PeronGH/BLE-PTP-PoC, verified 2026-12-30): ESP32-S3 over BLE HOGP with a standard PTP descriptor — Windows 11 pairs, reads feature reports, sets Input Mode = 3, cursor moves, **no host driver**. Residual risk narrows to ZMK-side HOGP conformance (GATT characteristic properties — **source-decoded 2026-12-30: parity holds, ZMK's sets match/exceed the proven esp_hidd** (§8.2); per-report characteristic instances + report-ref descriptors for 0x04–0x08; ATT MTU vs the 256-byte blob) plus hosts beyond Win11. | G4a = conformance delta list, not go/no-go. Wired USB from the dongle (nRF52840 USB HID — established recognition path) remains the fallback if ZMK HOGP cannot conform — still OS-native |
| 2 | ~~Feature-report support unknown~~ **Resolved: support exists in-tree** — `usb_hid.c` FEATURE-type GET/SET + `hog.c` per-report HIDS_REPORT characteristics (smooth-scroll Resolution Multiplier = working precedent on both transports); `hid.h` `HID_FEATURE()` macro + report-body structs. **Caveat (source-resolved 2026-12-30):** ZMK's current feature characteristic declares READ\|WRITE\|WRITE_WITHOUT_RESP; the proven esp_hidd feature characteristic decodes to READ\|WRITE — ZMK's set is a conforming superset, so property parity holds (§8.2); G4a = device confirmation. | G4 = extension work: Configuration-collection + capabilities feature report IDs/bodies/descriptor items + per-report characteristic instances & report-ref descriptors (properties already conform — §8.2); no stack research needed |
| 3 | Split bandwidth at HCK-target rates (~26–33 events/frame worst case; 125/100 Hz) | §7.1 ladder: deadband → field trimming → report-rate override → connection-interval tuning → batching (last resort); measure at M5 |
| 4 | Non-certified device behavior in Windows (certification-status report; Settings presentation without HLK) | G4a validation; recognition expected descriptor-driven — community precedent (ESP32 project) suggests non-certified PTP works |
| 5 | Sink state vs lost split notifications | `reemit-full-state` knob (§4.3); disconnect injection (§7.2); IDs opaque |
| 6 | Tracking-ID semantics across reconnect | IDs opaque to consumers; allocator monotonic within boot; sink starts empty on reconnect |
| 7 | No existing MT/PTP test harness | test-pattern injection (§4.7) + on-device logs + Windows behavior as the oracle (§9.3); native_sim harness as research (§9.4) |
| 8 | Tip-up dwell / scan-time exact semantics | MS collection-page example table verified (§8.1); HID-analyzer validation at G4 |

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