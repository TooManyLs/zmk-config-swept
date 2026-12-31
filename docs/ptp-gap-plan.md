# Swept Windows Precision Touchpad | ZMK integration and acceptance

**Revision 5 · Integration and acceptance plan**

**31 December 2026 · Stage E local build verification passed.** The operator accepted the TPS43 close-contact behavior with split factor 8 and waived the remaining tracking retest. TPS65 hardware testing is deferred until the module arrives. The BLE packet layout in §§5 and 7 is the original proposal. The tested v2 build carries two contacts per notification. See the [TPS43 bench verdict](stage-d-verdict.md).

Read this together with [the IQS5xx driver plan](iqs5xx-ptp-driver-plan.md). The design targets a TPS43 or TPS65 on the right half, a second keyboard half, and one XIAO BLE central. Both USB and Bluetooth host paths remain deliverables. USB is the first diagnostic path. Both use BLE between the right half and dongle. Windows provides gesture recognition. Preserve keyboard, consumer, indicators, existing mouse functions and endpoint switching. No pad-generated mouse events, host driver, firmware gestures or changes inside the excluded modules.

**Original baseline** — The starting code had no PTP path. Its controller settings alone did not open a large enough split ATT session. Sensor defaults, mounted geometry, radio performance, native Windows recognition, hybrid Bluetooth frames and palm behavior all required testing on this hardware.

## 1. Build order and stop conditions

| Stage | Implement | Evidence required to advance |
|---|---|---|
| A · Baseline | Snapshot the three revisions, build environment, generated files, HID maps, RAM/flash and keyboard performance. Preserve rollback images. | Repeatable clean build for each original matrix row or a clearly documented pre-existing blocker. |
| B · Independent prototypes | B1 sensor log and fake-bus tests per driver plan. B2 synthetic frame source **inside the dongle** using the actual USB interface, then the actual BLE map alongside existing reports. | B1 identity, timing and all five slot traces. B2 parsed maps, feature transactions, Windows contact traces for 1–5 including lifts, per transport. Isolate failures before debugging the full chain. |
| C · Split link | Replay synthetic snapshots from right to dongle with both halves connected. Instrument gaps, disconnects, queueing and latency. | Negotiated MTU, complete payload captures, loss recovery and simultaneous keyboard test. Can proceed independently of B1 hardware. |
| D · Integration | Connect the real driver and test separately for TPS43 and TPS65. Rehearse all state transitions and host switching. | Matrix in §8 for each claimed module and host path. |
| E · Reproducibility | Disable the synthetic source in production. Resolve the development manifest in a separate workspace and save a frozen manifest. | Clean build logs, artifact hashes, measurements, limitations and recovery procedure. |

Implement software, fixtures and clean builds even when a physical target is missing. Mark unrun hardware cells **UNTESTED**. If BLE recognition fails, retain the USB result and report BLE as blocked. Do not silently downgrade to a mouse, disable existing collections or advertise a successful complete integration. Keep unqualified changes behind build options.

### Baseline observed locally

| Component | Evidence and consequence |
|---|---|
| Config | `D:\code\keyboard\zmk-config-swept` at `4aa6bba6daab5d5be86f6443b6a205e88f7c1a93`. `config/west.yml` tracks upstream ZMK main. `scripts/win/build.ps1` finds the local ZMK tree and sibling module folders by project name. It does not check out manifest revisions. |
| ZMK | `D:\code\zmk` at `603bc3c75759ae59ead26d7e772f91157833a2e8`. `app/west.yml` imports Zephyr `v4.1.0+zmk-fixes`. Local Zephyr HEAD `10ba6d0cb38bc3d258775d27982f707599320085`. Record the resolved SHAs again before building. |
| Existing dongle build | Under `app/build/swept_dongle_dongle_screen_xiao_ble__zmk/zephyr`, the two `zmk_hid_report_desc` symbols in `zmk.elf` each contain 218 identical bytes. Keyboard, LEDs, consumer, mouse and smooth scrolling are present. `.config` shows one USB HID interface, MPS 16, polling 1 ms, USB boot off, USB logging off. |
| Existing radio build | Both right and dongle have L2CAP TX MTU 65, ACL RX size 69 and TX size 27. Dongle has GATT client on, automatic MTU update off. Central position queue depth is 5. Right uses the threaded input queue of 16. These are existing build artifacts. Check fresh outputs for drift. |

## 2. Changes by repository

### Sensor module and config

1. Create the standalone module described in [the driver plan](iqs5xx-ptp-driver-plan.md) as a sibling for local builds. Implement ZMK changes in a branch based on the recorded ZMK revision. Put the bridge and split service in ZMK, the sensor API in the module, and the mounted profiles in the config repo. Use one shared header under `boards/shields/swept/` for the two profile definitions and selection. Generate DT properties for the right source and central sink from it. Profile 1 is the initial TPS43 trial. Build a matched pair from the second profile for TPS65.
2. In one integration changeset, replace the previous sensor project reference in `config/west.yml`, remove the old enable from `config/swept.conf` and use the new DT-gated default. Only one binding for `azoteq,iqs5xx` may participate. Leave both excluded module directories untouched. Preserve the existing screen project and shield as opaque build dependencies.
3. Remove the pad's `tps43_split` and `tps43_listener` definitions from `swept_common.dtsi`, their overrides in **all** of `swept.dtsi`, `swept_left.overlay`, `swept_right.overlay` and `swept_dongle.overlay`, and the unused wrapper if empty. Keep left I²C disabled. Replace only the pad properties on right as described in the driver plan. Keep existing transforms, keymap, `CONFIG_ZMK_POINTING` and smooth scrolling.
4. Add a right-only `zmk,ptp-source` node with `device = <&tps43>` and profile data. Add a dongle-only `zmk,input-ptp` node with matching profile data. The central has no phandle to a peripheral device or input proxy. Supply both bindings under `app/dts/bindings`. Require one source and one sink in their respective builds. Left and both reset builds instantiate neither.
5. Under `app/src/pointing`, add Kconfig and CMake gates for source, sink, USB PTP, BLE PTP and a mutually exclusive synthetic source. Use `DT_HAS_ZMK_PTP_SOURCE_ENABLED` with `ZMK_SPLIT_BLE && !ZMK_SPLIT_ROLE_CENTRAL` and the driver, and `DT_HAS_ZMK_INPUT_PTP_ENABLED` with `ZMK_SPLIT_BLE && ZMK_SPLIT_ROLE_CENTRAL`. The current shield's legacy BLE role symbol selects this central role. Keep `ZMK_POINTING` on because it gates the whole subdirectory. Gate endpoint code separately by USB/BLE availability. Compile common codec code on both roles. Avoid a dependency on `CONFIG_ZMK_INPUT_SPLIT` and a hard dependency on the sensor module for ordinary ZMK builds. Verify source registration after sensor init, including when a link subscribes first. Provide explicit error returns for missing devices, registration failures and a full mailbox.
6. Before CI, pin the actual reachable patched ZMK and new driver commits, retaining the ZMK manifest import. Use a recorded frozen manifest to reproduce the transitive revisions. Check the reusable workflow reference in `.github/workflows/build.yml` separately. Local builds from a modified checkout cannot prove CI reproducibility. Do not invent remotes or commit IDs. Publication, erasing bonds and flashing require the owner's deployment workflow.

### Single data path

```text
IQS worker -> frame callback -> right snapshot queue -> encrypted split notification
    -> central snapshot queue -> lifecycle and report builder -> selected USB or BLE endpoint
```

No hot-path `input_report()`, generic split triplets, listener, weak send hook or synthetic per-slot disconnect events. The optional local diagnostic stream ends on the right. Use explicit APIs with typed data and one owner for each state machine. A Bluetooth callback only validates/copies bounded input and signals work. Never wait for I²C, USB, notifications or queue space inside it.

## 3. Split transport contract

### Discovery and link setup

Extend `app/include/zmk/split/bluetooth/uuid.h` and `app/src/split/bluetooth/{service.c,central.c}`. The reviewed split UUID suffixes end at 6. Reserve `ZMK_BT_SPLIT_UUID(0x00000007)` for a right-only encrypted notify value with encrypted CCC and `...08` for an encrypted write-with-response command. Check for collisions on rebase. Use explicit attribute references or UUID lookup. Preserve existing hard-coded indices for position and sensor reports.

- Place the new characteristics **before** the selected-physical-layout characteristic, after other fixed-index attributes. The central's `split_central_chrc_discovery_func` can stop as soon as its original required handles are found. Discover both new handles explicitly before that stop, or use a separate bounded discovery pass in the split service. Provide independent persistent discovery, CCC, subscription and command parameter storage per connection. Never make keyboard readiness depend on a pad service on the left. Restrict reception to the connected split peer exposing the pair, with the expected profile. Reject a second source.
- On the central initiate ATT exchange via `bt_gatt_exchange_mtu` once per split connection using persistent params. Serialize with discovery if necessary. Check callback status and `bt_gatt_get_mtu(conn)` even for already-exchanged results. Retry temporary resource failures with bounded work. Existing local 65/69 settings are sufficient capacity for 46 bytes **only after exchange**. Require effective MTU ≥49 on this hop (46 + 3). If undersized, keep keyboard working, count and log the cause, and refuse touch. Never truncate. Check actual PHY, data length, interval, latency and ACL fragmentation. See [Zephyr MTU update](https://docs.zephyrproject.org/latest/samples/bluetooth/mtu_update/README.html).
- Require encryption, both handles, MTU and subscription confirmation. Write a six-byte START command `[version=1, profile, token_le32]`. Allocate a new nonzero token for each start or resynchronization on a connection. Right verifies length, offset, current peer, version, profile and readiness. It cancels old queued data, installs the token, resets sequence and asks the worker for a fresh scan. Stamp callbacks with a generation so a pre-command acquisition cannot be relabeled. Stream only to the requesting subscribed connection. An ATT write response acknowledges the command, not the sample.
- On unsubscribe, loss of security or disconnect, revoke the token and invalidate queued and in-flight work **before** freeing the slot. Hook the matching connection directly in `split_central_disconnected`, independently of `release_peripheral_input_subs`. Invalidate on a NULL notification callback too. Manage connection references until callbacks finish. Do not close contacts on left-only disconnect. Test bonded CCC restoration, handle changes and both connection orders.

### Frame v1, exactly 46 bytes

Encode and decode fields explicitly, little-endian. Ban compiler bitfields, struct casts and native padding on the wire. Share one codec and golden vectors.

| Byte | Field | Contract |
|---|---|---|
| 0, 1 | version, profile | 1, then mounted profile ID |
| 2–3 | seq | u16 starting at 0, modulo 65536, assigned to each attempted transmitted snapshot after allowed motion coalescing |
| 4–7 | token | u32 echoed from START. Also bind local state to connection generation |
| 8–11 | capture | u32 right clock in 100 µs units. Meaningful for valid acquisitions |
| 12 | active | low five bits, hardware slot positions |
| 13 | state | 0 CLEAR, 1 LIVE, 2 BLOCKED, 3 FAULT |
| 14 | confidence | subset of active. One bit per intentional contact |
| 15 | previous cycle | sensor ms, diagnostic, zero when unavailable |
| 16 + 6i | slot i, i = 0..4 | lifetime tag u16, X u16, Y u16. Inactive records all zero |

Identity is (connection generation, token, slot, tag). A LIVE frame needs a nonempty mask, legal ranges and nonzero tags for active slots. Non-LIVE frames have no records or set bits. Only CLEAR proves physical lift. BLOCKED/FAULT are terminal signals, never lift evidence. Reject unknown versions, lengths, states, reserved bits and mismatched profile. Drop stale tokens without touching the new session. Compare wrapping counters with unsigned deltas and a half-range rule while active. Rebase capture after idle. Do not compare sensor and dongle uptime directly.

Golden LIVE example for profile 1, seq 0, token 1, capture 100, slot 4 with tag 1 at (291,564), previous cycle 8 ms. The acceptance test must encode and decode exactly these bytes.

```text
01 01 00 00 01 00 00 00 64 00 00 00 10 01 10 08
00 00 00 00 00 00 00 00 00 00 00 00
00 00 00 00 00 00 00 00 00 00 00 00
01 00 23 01 34 02
```

### Flow control and loss

- Start with eight full snapshots at TX and RX, dedicated workers and a separate latched urgent fault/disconnect signal. Bound in-flight radio work so touch cannot exhaust keyboard resources. Track return codes, completion, high-water marks and queue age. Keep normal stationary samples. Under pressure coalesce only adjacent unsent motion with identical active identities and confidence **before** assigning sequence. Count coalescing. Never overwrite an edge or drop a final clear silently.
- TX queue exhaustion on a transition triggers a latched FAULT, flush and quarantine pending a new START. Retry signaling if necessary. RX overflow, malformed current data or a forward seq gap triggers local cancel and restart. Duplicates/late frames cannot refresh deadlines. Require seq 0 for the first reply. Keep the pending snapshot immutable across transient send retries. If delivery becomes ambiguous, stop the stream and resynchronize. If a sequence number was never assigned to a discarded transition, the FAULT signal is essential. Retry until the central restarts the stream or the link closes.
- Start a **100 ms** independent central deadline from receipt of each accepted LIVE snapshot, including pending first-down. Use a separate timer and control signal even when the data queue is full. Start with a **30 ms** per-side queue age budget. Reject stale queued samples, detect growing lag using deltas between clocks and instrument actual end-to-end delay. These are prototype budgets. Qualify against idle-touch period, radio jitter and measured service time. A delayed packet after expiry must fail the old-token check.
- On expiry or interruption release committed contacts as in §4 and require a new confirmed CLEAR before accepting new downs. Use START to solicit a true idle scan, including after host switches. If there is no initial answer or no clear while waiting, retry requests at bounded intervals (initially 250 ms, backing off to 2 s). Keep replies observable even if blocked. Prevent idle deadlock if a final CLEAR or fault reply is lost. After successful idle synchronization there is no keepalive requirement. No indefinite replay of last positions.

## 4. Dongle lifecycle and host selection

Use one serialized sink worker. Store current physical state separately from the last fully transmitted host frame. Keep per-endpoint mode and switches, connection generation, committed contact table and one immutable in-flight batch with a proposed next table. All callbacks carry the endpoint and generation that submitted the batch. A successful enqueue or wake request does not complete delivery. Use transport completion as the best local evidence, and capture Windows input independently.

1. Gate normal output on selected endpoint, ready session, mode 3, surface enabled, a synchronized source and no pending cancellation. Continue consuming physical state when output is gated. Start each session disarmed. Request a fresh CLEAR on rearm. Neither a suppressed sample nor an empty software table proves lift.
2. On LIVE or CLEAR compare the snapshot with the committed table by full identity. In stable order, include continuing contacts at current XY and disappearing contacts with tip=0 at their **last transmitted tip=1 coordinates**, same host ID and last confidence. Add new contacts in slot order. Use a rotating pool of IDs 1–63. Exclude all IDs still committed, in flight or present as lifts. Host IDs remain stable through the final lift. Pack records densely regardless of sparse hardware slots. Contact Count includes lifts. Zero unused bytes.
3. If continuing + lifts + new would exceed five, prioritize continuing and lifting contacts. Defer excess new identities until the next fresh scan where still present. Never overwrite pending lifts. Count deferrals and short touches lost in this exceptional case. Test five old to five new. In normal contiguous operation every lift is present in exactly one logical frame. Empty CLEAR with nothing committed produces no HID input.
4. Calculate Scan Time from unsigned acquisition deltas, rebased on first contact after inactivity and reduced modulo 65536. Use the same timestamp for every packet of one logical frame. For synthetic cancellation without a new sample, add elapsed central time since the last accepted sample to its scan time, with minimum increment one tick. Track wrap during holds longer than 6.5536 s.
5. Freeze the proposed batch through all packets. Commit only after the final completion, then retire lifted IDs. Never interleave different touch frames or hosts in a hybrid batch. Retry only an unsubmitted packet on a transient resource error. On a cancel during transmission, finish the outstanding batch if still deliverable, then release the resulting committed table once. Discard unsent motion. Bound retries and completion waits (100 ms trial limit). On permanent failure, ambiguous partial delivery or a vanished endpoint invalidate the host session, record the failure, and require transport recovery plus fresh physical clear. Do not claim a release was received on a dead link.
6. On BLOCKED, FAULT, freshness expiry or right disconnect, cancel using the committed table even if the snapshot queue is full. Signal rearm only after valid clear and completed cleanup. A timed-out or disconnected source requires a new START. Host disconnect/reset discards that host's state and callbacks. No stale reports may cross generations.
7. In `app/src/endpoints.c`, capture the outgoing endpoint **before** `update_current_endpoint()` replaces `current_instance`. Address any final release explicitly to the old still-reachable peer. The endpoint-changed event fires after replacement. Never resolve a queued release using the new active profile. Keep USB reset/disconnect and BLE profile/CCC changes distinct from a split disconnect. Test `OUT_TOG` and every configured `BT_SEL` with active fingers.

## 5. Windows HID contract

Follow Microsoft's [PTP collection](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-windows-precision-touchpad-collection), [configuration collection](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-configuration-collection), [sample descriptor](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-sample-report-descriptors) and [packet reporting modes](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/selecting-packet-reporting-modes-in-multitouch-devices). The following is a project-specific encoding. It requires Windows validation.

| ID | Collection and direction | Body excluding report ID |
|---|---|---|
| 5 | Digitizers Touch Pad `0D:05`, input | N × 5-byte Finger logical records, LE16 Scan Time, u8 Contact Count |
| 7 | Touch Pad, feature GET | `25` hex. Low nibble Contact Count Maximum 5, high nibble Button Type 2 for non-clickable surface |
| 8 | Touch Pad, feature GET | 256-byte certification status, vendor page **0xFF00**, usage C5 following sample bytes `06 00 FF 09 C5` for page and usage with report ID inserted as in §7 |
| 4 | Configuration `0D:0E`, feature GET/SET | One byte, Input Mode `52` |
| 6 | Configuration, feature GET/SET | One byte, b0 Surface Switch `57`, b1 Button Switch `58`, high six bits constant zero |

Use the published [Microsoft default status data](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-windows-precision-touchpad-collection#device-certification-status-feature-report) from the device certification section. Store all 256 bytes with a length assertion and test readback, including the last byte. The prose abbreviates the page differently from the sample descriptor. Use the sample's actual 16-bit usage page. This is an unsigned development device, with no Windows 8.1 or certification claim. Omit optional latency and button inputs for this tap-only pad. Preserve the existing independent mouse report.

- A Finger logical collection `0D:22` starts with **b0 Confidence, b1 Tip, b2..7 ID** (usages `47,42,51`), then LE16 X and LE16 Y (Generic Desktop `30,31`). Use unsigned logical [0, measured max], physical [0, mounted axis length in 0.1 mm], SI linear cm unit `11` exponent −2, with at least 300 native DPI on each axis. Confirm the full range is reachable. Scan Time `56` has seconds unit `1001`, exponent −4 and maximum 65535. Contact Count `54` has maximum 5 and no unit. Initialize global state after the existing mouse descriptor and restore it between fields.
- Input Mode trial default 3 for this PTP-only source. Accept 3, interpret all other values as 0. Mode 0 stops this pad after cleanup. The pad has no relative mouse implementation. Never ignore a host mode change. Default switch byte `03`. Values 0 and 2 silence the surface, 1 and 3 allow contacts. No physical pad buttons are wired. A button-only switch change leaves surface tracking alone. For a transition disabling active reporting, serialize final cleanup under the outgoing state, then enforce silence. Reenable after physical lift. Same-value writes are idempotent.
- Keep feature state separate per USB session and BLE host connection/profile. Restore mode 3 and switches 0x03 on cold boot, USB bus reset or new host session. Do not persist to settings. Validate lengths, report type, ID, offset and writable bits. Reject writes to read-only features and malformed requests. GET must work before the host subscribes to input or the pad is touched. Serve a stable last-completed input packet or neutral zero body for input GET while inactive. Test actual Windows request lengths and any transport padding.

### USB first, parallel format

Use a second HID interface on the dongle, `CONFIG_USB_HID_DEVICE_COUNT=2`, `CONFIG_HID_INTERRUPT_EP_MPS=64`. Keep ZMK's `HID_0` report descriptor intact. Register the new PTP and Configuration collections together on `HID_1`, using the legacy Zephyr stack in this checkout. Register and initialize both deterministically before `usb_enable` (`app/src/usb_hid.c`, `app/src/usb.c`, current priorities 95 and 96). Check errors, endpoint allocation, interface routing and the **global** MPS change on both interfaces. Keep USB boot off on this target. Verify per-ID idle handling if enabled, especially the legacy stack's dense-ID assumption.

- N=5, 28-byte body, **29 bytes with ID 5**, one interrupt IN packet. Use its own transfer buffer and completion semaphore driven by `int_in_ready`. Check semaphore result, write return and byte count. Preserve buffer lifetime. On suspend, hold/cancel as appropriate and respect wake policy. `usb_wakeup_request()` success is not a report send. Handle bus reset directly even if ZMK's deferred status event coalesces changes.
- Provide interface-specific GET_REPORT/SET_REPORT (feature type `0x0300` and input GET `0x0100`) with ID in the low byte of wValue. USB report data includes the ID. Check `wIndex`, setup and data IDs and the actual lengths. Return short reads correctly. For ID 8, serve a stable 257-byte ID-prefixed value over EP0. The reviewed legacy `usb_device.c` uses the 128-byte request buffer check for OUT transfers. Test full control IN separately from interrupt MPS. Never return a pointer to a stack buffer.
- Require USB traces proving both interfaces, feature reads/writes and report handling. Use a USB analyzer or dedicated diagnostic build. USB logging is disabled in the existing dongle artifact and enabling it can change the composite layout.

### Bluetooth host path, hybrid format

Keep ZMK's existing report map for USB HID_0. In `app/include/zmk/hid.h` factor the existing map bytes into reusable definitions and append §7 **only to the HOGP map** served by `app/src/hog.c`. Preserve the original reports and existing attribute indices (the reviewed senders reference 5, 9 and 13). Add compile-time assertions on final map and report sizes. The [Bluetooth HIDS tests](https://files.bluetooth.com/wp-content/uploads/dlm_uploads/2025/02/HIDS.TS_.p7.pdf) limit the Report Map to 512 bytes. The reference uses **218 + 291 = 509** for the measured baseline. Three bytes remain. Recheck every enabled feature variant and reject an oversized build.

- N=3, **18 bytes** per GATT notification at ATT MTU 23 or larger. For 1–3 records send one. For 4–5 send exactly two. First carries total count and the first three records. Second has count 0, same Scan Time and remaining records starting at slot zero. Zero-fill padding. Max Contacts stays 5. This is Windows hybrid contact reporting, never an arbitrary byte split. At 125 five-contact frames/s this costs 250 host notifications/s. Validate the second packet with real Windows contacts and gestures. If parsing or throughput fails, isolate with USB and trace before selecting another map. Keep BLE marked unqualified.
- Per [HOGP §4.8.1](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/hogp-v1-1_1755558551/HOGP_v1.1/out/en/index-en.html), send **body only**. Add one encrypted Report characteristic `2A4D` per pair with encrypted Report Reference `2908` [ID,type]. ID 5 is type 1, READ + NOTIFY and per-peer CCC. Features are type 3, READ + WRITE with a handler enforcing read-only semantics on 7/8. Check final properties against the selected HIDS version. Use offset-aware `bt_gatt_attr_read` for the map and all feature reads. At MTU 23 a read response can carry 22 bytes. Reassemble 256 and 509 via Read Blob in a test client. A short host request never justifies truncating the stored value.
- Use `zmk_ble_profile_index(bt_conn_get_dst(conn))` with error handling. Check `bt_gatt_is_subscribed` for that peer and value, encryption, active route and control-point suspend. The existing aggregate notification flag is insufficient. Use retained connection references and `bt_gatt_notify_cb` with per-packet completion. No broadcast, hard-coded new array index, recursive drop-oldest retry or shared keyboard queue. Exercise cached and fresh discovery after changing the GATT database.

## 6. Failure cases to automate first

| Sequence | Mandatory result |
|---|---|
| A+B down, A lifts, B X-only move, C reuses A slot | Stable B ID, exactly one lifted A at last delivered XY, new C ID |
| Five → four plus one replacement | Four continuing plus old lift first, new contact next scan if present. No count above five |
| Five → overflow → four → zero → one | Release all, no reopening at four, new identity after confirmed clear |
| Hold 10 s, then lift | Continued fresh reports, correct wrap, one lift, then silence |
| Lose start, middle, final CLEAR independently | No partial frame or stuck ID. Cancel and resynchronize on gap or expiry. Record lost short contacts |
| Stale token, delayed seq, queue full, invalid masks, tag wrap, capture wrap | Old data cannot revive contacts or extend deadlines. Fault counters and bounded reset |
| Disconnect left only, then right with queued data | First leaves PTP alone, second closes committed contacts and invalidates old generation |
| Drop link or change mode between hybrid packets | No new batch on a partial old frame. Complete or invalidate the session explicitly |
| Host switch, USB reset/suspend, BLE reconnect during hold | Correct outgoing cleanup where reachable. No carryover or fresh down until confirmed lift |
| GET before touch, all switch values, modes 0/3/unknown, malformed requests | Correct lengths, per-host readback and gates. Keyboard and mouse continue |

## 7. Executable reference for descriptor and packet tests

Run the following as a standalone Python 3 script. Use these bytes for the first prototype and compare with bytes extracted from each compiled image. The nominal geometry inputs only exercise the encoder. Substitute the measured post-orientation profile in the firmware. The script checks packing and budget. A separate HID parser and Windows test are required. The USB map is 393 bytes, the BLE addition 291.

```python
from struct import pack, calcsize

def ptp_map(n, x_max, y_max, width, height):
    # width and height in tenths of a millimetre, after orientation
    assert n in (3, 5)
    assert all(0 < v < 32768 for v in (x_max, y_max, width, height))
    h = bytes.fromhex
    word = lambda v: pack("<H", v)
    start = h("05 0d 09 05 a1 01 85 05 15 00 25 01 35 00 45 00 "
              "55 00 65 00 75 01 95 02")
    finger = (h("09 22 a1 02 a4 09 47 09 42 81 02 "
                "25 3f 75 06 95 01 09 51 81 02 "
                "05 01 75 10 55 0e 65 11 26") + word(x_max)
              + h("46") + word(width) + h("09 30 81 02 26") + word(y_max)
              + h("46") + word(height) + h("09 31 81 02 b4 c0"))
    time_count = h("a4 55 0c 66 01 10 47 ff ff 00 00 27 ff ff 00 00 "
                   "75 10 95 01 09 56 81 02 b4 25 05 75 08 95 01 09 54 81 02")
    caps = h("85 07 09 55 09 59 75 04 95 02 25 0f b1 02")
    status = h("06 00 ff 85 08 09 c5 26 ff 00 75 08 96 00 01 b1 02 c0")
    config = h("05 0d 09 0e a1 01 85 04 09 22 a1 02 09 52 25 03 "
               "75 08 95 01 b1 02 c0 09 22 a1 00 85 06 09 57 09 58 "
               "75 01 95 02 25 01 b1 02 95 06 b1 03 c0 c0")
    return start + finger * n + time_count + caps + status + config

def reports(n, scan, records):
    # records already include any lifts. Entries are (id, tip, confident, x, y).
    assert n in (3, 5) and 1 <= len(records) <= 5
    assert len({r[0] for r in records}) == len(records)
    for k in range(0, len(records), n):
        body = bytearray(5*n + 3)
        for i, (cid, tip, conf, x, y) in enumerate(records[k:k+n]):
            assert 1 <= cid <= 63 and tip in (0, 1) and conf in (0, 1)
            body[5*i:5*i+5] = pack("<BHH", cid*4 + tip*2 + conf, x, y)
        body[-3:] = pack("<HB", scan & 65535, len(records) if k == 0 else 0)
        yield (b"\x05" if n == 5 else b"") + bytes(body)

assert calcsize("<BBHIIBBBB" + "HHH"*5) == 46
for geom in [(2048,1792,430,400), (3072,2048,650,490)]:
    for n in (3, 5):
        d = ptp_map(n, *geom)
        print(geom, n, len(d))
        if n == 3:
            assert 218 + len(d) <= 512
        for count in range(1, 6):
            frames = list(reports(n, 65537, [(i, i%2, 1, i, 0) for i in range(1, count+1)]))
            assert len(frames) == (count+n-1)//n
            assert all(len(p) == (29 if n == 5 else 18) for p in frames)
            assert [p[-3:] for p in frames] == [pack("<HB", 1, count)] + [bytes([1,0,0])]*(len(frames)-1)
```

Golden single down for ID 1, confidence and tip set, X=291, Y=564, scan=100. USB starts `05 07 23 01 34 02`, then 20 zero bytes and `64 00 01`. BLE starts `07 23 01 34 02`, then 10 zeros and the same tail. On lift the first record byte becomes `05`, coordinates stay fixed and the timestamp advances. For five lifts on BLE, expect counts 5 and 0, with all five previously reported IDs and tips clear.

## 8. Acceptance and handoff

### Automated evidence

- Run fake-bus, state, split codec and host tests from both plans. Parse the **compiled** USB and HOGP descriptors independently. Assert TLC/child structure, page/usage, field offsets, signedness, units, count, ranges, balanced global stack and feature sizes. Compare original USB HID_0 and BLE keyboard/consumer/mouse layouts byte-for-byte. Test report IDs 1–8 for collisions by interface/type and read back all bytes of ID 8.
- From the config repo root run `./scripts/win/build.sh` in Bash or `./scripts/win/build.ps1` in PowerShell with the local environment prepared. Archive previous artifacts before the script overwrites them. The wrapper prints individual failures without necessarily returning a failing process exit code. Check five distinct success results and newly generated `.config`, `zephyr.dts`, maps, ELF and UF2. Confirm right-only sensor, dongle-only sink, no old binding and no pad nodes in left or reset builds. Inspect warnings against baseline, flash headroom, worker stacks and RAM. Repeat from a **separate clean west workspace** using a fresh config checkout, `west init -l <fresh-config-repo>/config`, `west update` and the repo's build matrix with its config/module paths. Verify resolved SHAs independently of the wrapper's sibling scan.
- Build every row in `build.yaml` including `xiao_ble//zmk` with `swept_dongle dongle_screen`, `nice_nano//zmk` with `swept_left` and `swept_right`, and `settings_reset` for both boards. Build the matched right and dongle pair for **each** profile. Keep test-pattern selection off for releases. Reset images are compile checks only.

### Bench evidence

Begin with a keyboard-only baseline under the same radio and host conditions. Use trace points for acquisition, split TX/RX, host submission/completion and host receipt. Report distributions and actual negotiated link parameters. Use a common measurement clock or synchronized traces for cross-device latency. Initial engineering limits below are project proposals, separate from Microsoft certification criteria. Record changes and rationale before retesting.

| Test | Pass condition |
|---|---|
| Windows 11 direct USB, then BLE host with USB data disconnected | Native Settings → Bluetooth & devices → Touchpad, functional inbox driver, expected capabilities and mode, no duplicate cursor events. Record Windows build, transport and captures |
| One to five contacts, tracking at edges, mixed lifts and rapid reuse | Verified IDs, counts, scan deltas and final lifts in host traces. Test 4–5 specifically with hybrid continuation |
| Tap-to-click on/off, two-finger scroll, pinch, configured 3/4-finger swipes | Follows Windows settings. No pad click when taps disabled. Verify that gestures came from this device |
| Stationary hold, large contact, overflow, unplug, brownout, restart, bond reconnect, output toggle | No stuck contacts, accidental tap or stale re-entry. Log last valid RX → cancellation start within 100 ms plus measured scheduler jitter on missing data, and completion separately |
| Both halves typing during five-finger motion, 10 min per transport | Compare at least 1,000 key transitions per half. Zero lost/duplicated transitions or stuck modifiers. Trial p95 added latency ≤5 ms and p99 ≤10 ms vs baseline. No transition loss, unexpected cancellation, overflow or sequence gaps under nominal load |
| Low power and robustness | Record idle current and time to first report after long idle. No recurring resets, bus errors or unexplained wake storms. Repeat after USB suspend/resume and BLE reconnect |

Measure real sensor and host rates for 1, 2 and 5 contacts, moving and stationary. Report measured performance even when enumeration works. Compare with Microsoft's [single-contact guidance](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-input-resolution) and [multiple-contact test](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-report-rate---multiple-contacts). The latter depends on display refresh. A typical 100 Hz IQS550 may miss a 125 Hz goal. Evaluate [confidence reporting](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-confidence-reporting) separately, including large contacts. No HLK or certification claim follows from Windows recognition.

### Release record

For each line, report PASS, FAIL, BLOCKED or UNTESTED with artifact path and reason. A successful synthetic report is insufficient for a physical-module row.

| Module | Sensor and corners | Split and typing | USB native | BLE native | Recovery and power |
|---|---|---|---|---|---|
| TPS43 | PASS in earlier USB and BLE traces and operator factor 8 check. Full factor 8 retest waived | PASS, operator-tested | PASS for normal use | PASS for recognition and steady use on v2 | PASS, operator-tested after power loss and reboots |
| TPS65 | UNTESTED, module pending | UNTESTED | UNTESTED | UNTESTED | UNTESTED |

The [Stage D verdict](stage-d-verdict.md) records the scope of the operator
checks and the waived tracking retest. Record TPS65 hardware results when
the module arrives.

Hand off exact revisions, build commands, matched image hashes, settings/profile values, host builds, traces, metrics and open defects. Keep prior matched images and their manifest. Roll back the changed right and dongle together, restoring compatible prior firmware on the left if the split protocol changed. Document any necessary host rediscovery separately. Never silently wipe stored settings to make a reconnect test pass.
