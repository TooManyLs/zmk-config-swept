# IQS5xx-B000 on Swept | Sensor and right-half driver

**Revision 5 · Implementation specification · Hardware validation pending**

Read [the integration plan](ptp-gap-plan.md) first for build order, the shared interface and the definition of done. This file owns sensor acquisition, identity, configuration, contact lifetimes and recovery. Both files replace the previous revisions in full.

The target is native Windows Precision Touchpad input. A TPS43 or TPS65 on the right half supplies absolute contacts to the dongle over the keyboard's BLE split link. The dongle handles USB HID and Bluetooth HID to Windows. Windows interprets taps and gestures. Keep firmware mouse emulation, chip gestures, sensor firmware programming, keyboard behavior and display changes outside this driver.

**First milestone** — capture a cold boot, one down, a stationary hold, a lift and a two-finger sparse-slot sequence on each available module. Until those traces exist, offsets and state transitions can be unit tested but the hardware is unverified. Keep the existing working firmware available for rollback.

## 1. Board and firmware contract

Use the supplied Azoteq IQS550/572/525-B000 datasheet, Rev 2.1, September 2019, printed page numbers. Local reference on the review machine is `D:\Dloads\iqs5xx-b000_trackpad_datasheet.pdf`. The [standard module datasheet](https://www.azoteq.com/images/stories/pdf/proxsense_i2c_trackpad_datasheet.pdf) gives module geometry, IC and FPC pinout in tables 1.1, 2.1 and 3.1. The IC's maximum matrix resolution can differ from module settings.

| Target | Expected product, decimal | Nominal X × Y | Nominal footprint | IC typical single touch, all channels |
|---|---|---|---|---|
| TPS43 | IQS572, 58 | 2048 × 1792 | 43 × 40 mm | 135 Hz |
| TPS65 | IQS550, 40 | 3072 × 2048 | 65 × 49 mm | 100 Hz |

IQS525 (52) shares the B000 register layout. Include it in decoder and identity fixtures. It has no Swept geometry profile here. Do not silently use either TPS profile for it. Typical rates are from the IC table on p. 1. None is a guaranteed throughput with five fingers or two radio hops.

- The right shield uses `nice_nano//zmk`, `pro_micro_i2c`, 400 kHz, 7-bit address `0x74`, RDY on Pro Micro 1 (high, pull-down) and NRST on 0 (active low). Verify module revision, connector orientation, common ground, supply, pull-ups and rise time at the board. The standard six-pin FPC order is RDY, NRST, GND, VDDHI, SCL, SDA. Check the actual board routing before swapping modules.
- The existing right build's `zephyr.dts` selects `nordic,nrf-twi` for `i2c0`. Its `.config` enables `CONFIG_I2C_NRFX_TWI` with a 500 ms transfer timeout. Inspect fresh outputs again. In `zephyr/drivers/i2c/i2c_nrfx_twi.c` several faults, including NACK and timeout, reach callers as `-EIO`. Test clock stretch, repeated START and bus recovery on this controller. A work timer cannot preempt a synchronous bus call.
- Bare parts can contain only the bootloader (p. 7). The board needs a **programmed, tuned trackpad application**. Project 15 identifies generic B000. The supplied sheet covers version 2 (§§1, 7.8–7.10). A different project can be custom. Record the raw identity and stop that profile pending matching documentation. Avoid speculative writes, bootloader operations and changes to the nonvolatile image.

### Shared geometry

Use a single versioned board profile selected at build time on both right and dongle. Include product, allowed application versions, expected resolution register pair, orientation bits, inclusive output X/Y maxima, mounted usable width/height in tenths of a millimetre, contact capacity 5 and a one-byte profile ID. Reserve 1 for the initial TPS43 trial and 2 for TPS65. Allocate a new ID when axis semantics or geometry changes. Test that independently generated right and dongle constants match in CI. Reject an unknown or mismatched profile on the dongle.

Treat nominal dimensions as initial estimates. For each mounting, read `0x066E/70`, exercise all four corners and trace full-edge sweeps. Verify which range follows each axis after switching, the usable active area, and whether the endpoint is the configured resolution or one less. A missing edge sample alone cannot prove an off-by-one rule. Compare with module tuning data. Check for increasing X to the right, increasing Y down, and top-left origin. Set flip/switch bits on the chip once. Avoid a second transform at the dongle. The existing `switch-xy` is the TPS43 starting point. Do not infer the mounted dimensions from it alone. A changed HID geometry requires a matching dongle build and host rediscovery.

## 2. Deliverables and ownership

Build a standalone Zephyr module `zmk-driver-iqs5xx-ptp` with `zephyr/module.yml`, CMake and Kconfig entry points, `dts/bindings/input/azoteq,iqs5xx.yaml` including `i2c-device.yaml`, a public frame API, isolated bus/decoder/state code, fixtures, tests and a sample overlay. Declare `dts_root`, export the include path, and gate source inclusion by `CONFIG_INPUT_IQS5XX` defaulting on only with `DT_HAS_AZOTEQ_IQS5XX_ENABLED` and I²C/GPIO available. Use `DT_DRV_COMPAT azoteq_iqs5xx`, one static instance per enabled node, a post-kernel init priority after the bus and GPIO, and a preemptible dedicated worker. Keep the Zephyr module independent of ZMK symbols.

- Provide `iqs5xx_get_info(dev, out)`, `iqs5xx_set_frame_callback(dev, fn, user)`, `iqs5xx_request_snapshot(dev)` and serialized suspend/resume. Define registration lifetime and unregistration synchronization. A registered callback receives one immutable, complete frame and the originating device. Its pointer expires on return. A request schedules a **new acquisition** and returns immediately. Queue requests while starting, and report a fault if unavailable. Expose ready/fault separately from device registration.
- Each normal frame contains capture time in 100 µs ticks, a 5-bit occupancy mask, confidence mask, previous-cycle ms and five indexed records with nonzero 16-bit lifetime tag, X, Y, raw strength and area. Inactive records are zero. Carry explicit states for confirmed clear, blocked and fault as defined in the integration plan. The right ZMK adapter copies the snapshot into a bounded mailbox without blocking. It owns transport sequencing, session tokens and serialization. Sensor work and local diagnostics must proceed without an attached central.
- Optional local Zephyr Type B diagnostics remain useful. Keep them disabled in production, after snapshot publication, with no route to `zmk,input-split`. If enabled, use the driver's DT device, `INPUT_EV_ABS`, slot `0x2F`, position `0x35/36`, tracking `0x39`, optional strength `0x3A`. Guard any missing codes locally. Select each slot explicitly, emit a positive ID on start, full axes on each live slot and tracking `-1` on lift. Only the last event has sync. Check each return, count losses and reset diagnostic state after a partial frame. Area is a channel count, unsuitable as a contact length. No Zephyr fork or input listener is needed for the native path.

### Right overlay after migration

```dts
&pro_micro_i2c {
    status = "okay";
    clock-frequency = <400000>;
    tps43: iqs5xx@74 {
        compatible = "azoteq,iqs5xx";
        status = "okay";
        reg = <0x74>;
        reset-gpios = <&pro_micro 0 GPIO_ACTIVE_LOW>;
        rdy-gpios = <&pro_micro 1 (GPIO_ACTIVE_HIGH | GPIO_PULL_DOWN)>;
        switch-xy;
        xy-dynamic-bottom-beta = <25>;
        stationary-threshold = <5>;
        max-multitouches = <5>;
    };
};
```

Keep the existing label as a source reference for either profile. Generate orientation and shared constants from the profile in the final overlays. Require RDY and reset on Swept. The optional tuning values shown preserve the existing configuration intent. Start the first diagnostic capture by reading defaults before applying them. Remove the old gesture properties, including `press-and-hold-time`. The [integration plan](ptp-gap-plan.md) lists the coordinated config changes.

## 3. Communication and startup

### Bus invariants (§§7.3–7.5, 8.1–8.8)

1. Serialize every access, including PM, in one worker. ISR records a monotonic timestamp and signals work. No I²C, sleeps, logging or transport calls in the ISR. Use a pending flag plus an edge generation or semaphore so a concurrent edge is observed. Capture the earliest unserviced edge for that window.
2. Use `i2c_write_read_dt` with a two-byte big-endian register pointer, repeated START, then the read. A write is one contiguous register-high, register-low, data buffer. Decode multibyte fields with explicit big-endian helpers. Confirm on silicon. Handle a communication **session** containing one or several transfers. A STOP alone leaves the session open. After the last transfer send `EE EE 00` and STOP once, including after setup and suspend commands. Do not end a session inside a read-modify-write or before clearing suspend.
3. Use a single cleanup path. On a partial failure in a known B000 window attempt one bounded close if communication is possible. If identity is unknown, the bus is inaccessible or the close fails, invalidate the sample and rely on timeout/reset recovery. Avoid an unconditional write after an unacknowledged probe. Record primary and close errors independently. Never publish normal data from an incomplete transaction.
4. Read `0x058A` (ms) and measure edge-to-close against this window budget. Keep logs and downstream calls outside the window. Split optional diagnostics over additional complete windows if needed. If a window expires, discard the partial sample and restart a coherent transaction. Do not assume the transfer timeout equals the device window timeout.
5. RDY low permits forced communication with clock stretching. Low-power addressing can NACK. Wait at least **150 µs after STOP** before one retry of the initial access. Count a second error as failure. Never blindly replay a partially applied control sequence. Use bounded recovery for ambiguous `-EIO`.
6. Allow RDY to fall after close. The [Linux reference](https://github.com/torvalds/linux/blob/master/drivers/input/touchscreen/iqs5xx.c) waits 50–100 µs. Recheck level and pending edges after enabling interrupts and after close. A persistent high without evidence of a new window gets a bounded retry and fault path. Prevent duplicate processing of the same high level or an IRQ generated by a forced read.

### Initialization sequence

1. Initialize locks, callbacks, invalid contact state, generation counters and timers before enabling IRQ delivery. Hold NRST asserted logically for 10 ms as a conservative starting value, then release it. Check the actual waveform (§10.2.8). Wait for RDY or probe with backoff. Use a 1 s starting deadline including retries and account for the bus driver's actual blocking time. Keep a missing pad from blocking keyboard startup.
2. Read seven bytes from `0x0000`. Decode BE16 product, BE16 project, major, minor and bootloader status. For example TPS43 generic v2 begins `00 3A 00 0F 02`. Require the expected product, project 15 and the supported major (initially 2). Record minor and export version and qualify variants explicitly. A shifted ID, all-zero/all-ones data, bootloader-only or unknown application cannot enable touch. Status `A5` or `EE` describes bootloader availability. It does not identify a working application.
3. Read status, config, period, timeout, XY and export settings. Record the original values and the optional 12-byte UID at `0xF000` in private bench logs only. Reject unexpected manual control. Verify that dimensions are plausible and compatible with the selected profile before allowing output.
4. For a known device acknowledge SHOW_RESET with the command byte `80` at `0x0431`. Apply the table below. Set SETUP_COMPLETE last if initially clear, then close. If already auto-started, leave that bit set. Do not reissue command bits read back from a control register. Budget approximately 250 ms quiet after starting ATI as a Linux-derived starting point. This is separate from the boot probe deadline. Do not sleep with an open session.
5. In a new session verify SHOW_RESET cleared, setup completed, all owned fields read back correctly and trackpad ATI succeeded. Recheck identity after any unexpected reset. A failed readback or persistent ATI error prevents live output. Attach/enable RDY, sample the line, and request a fresh acquisition even when already high or quiet. Start blocked until a valid all-clear scan. Repeat this verification after recovery.

### Register ownership (Table 8.1, pp. 31–36 and §§8.10.3–8.10.21)

| Address | Policy |
|---|---|
| `0431`, `0432` | Control commands only. ACK_RESET is bit 7 of the first byte. SUSPEND is bit 0 of the second. Keep unrelated commands zero. |
| `057A`, `057C` | BE16 active and idle-touch **periods** in ms. Only change with explicit `report-rate-active-ms` and `report-rate-idle-touch-ms` overrides, 1–65535. Preserve `057E..058A` including idle/LP periods, mode timeouts and bus timeout. |
| `058E` | Require automatic mode (b7 clear), set b6, clear switch event b4, preserve WDT, re-ATI and other unrelated defaults. |
| `058F` | Swept owns event selection. Use `05` for idle (TP_EVENT and EVENT_MODE) and `04` for continuous acquisition while tracking or waiting for clear. Other event sources, including gestures, off. Verify transitions experimentally. |
| `0637`, `0672` | Optional byte overrides for `xy-dynamic-bottom-beta` and `stationary-threshold`. Preserve filter enables and other settings. |
| `0669` | Set bits 2/1/0 from the profile's `switch-xy`, `flip-y`, `flip-x` booleans. Absent means clear on Swept. Preserve other bits including PALM_REJECT b3 unless explicitly overridden. |
| `066A` | `max-multitouches`, 1–5 for generic decoder, require 5 for these profiles. Read back before reporting five. |
| `066C..066D` | Record palm threshold and timeout (32 ms units). Keep defaults. If needed, qualify a separate profile with explicit `palm-reject-enable` integer 0/1, threshold and timeout bytes. Check that the enabled setting actually distinguishes palms. |
| `066E..0671`, `0677..0678` | Read BE16 X and Y resolution, and export version. Leave sensor mapping and resolution untouched. |
| `06B7..06B8` | Disable defined gesture enables (clear masks `3F` and `07`, preserve reserved bits). Leave parameters untouched. |

Use Zephyr binding types `int`, `boolean` and `phandle-array` as appropriate. Reject out-of-range values before narrowing and distinguish missing from explicit zero. Omitted optional numeric values preserve tuning. Use readback tests for both states of every supported bit. Do not expose unimplemented knobs.

## 4. Acquire one coherent sample

Use **one 45-byte random read at 0x000C through 0x0038 inclusive**. This includes the previous cycle duration, absent from the older 42-byte burst. Ignore the two gesture bytes and relative data. Approximate wire occupancy at 400 kHz is (4 + 45 + 4) × 9 / 400000 = 1.19 ms including close, before controller overhead, stretching or mode writes. Measure actual service time.

| Buffer offset | Register | Meaning |
|---|---|---|
| 0 | 000C | Previous cycle ms. Diagnostic only |
| 1–2 | 000D–000E | Ignore |
| 3 | 000F | b7 SHOW_RESET, b6/5 ALP re-ATI/error, b4/3 trackpad re-ATI/error, b2..0 mode |
| 4 | 0010 | b3 RR_MISSED, b2 TOO_MANY_FINGERS, b1 PALM_DETECT, b0 TP_MOVEMENT |
| 5 | 0011 | Finger count |
| 6–9 | 0012–0015 | Ignore |
| 10 + 7i | 0016 + 7i | X BE16, Y BE16, strength BE16, area u8, for i = 0..4 |

A single producer assigns capture timestamps from a 64-bit monotonic clock converted to 100 µs, carried modulo 2³². Prefer acquisition RDY time, falling back to successful read completion for forced reads without a usable edge. Track the source of each timestamp in diagnostics. Enforce monotonic order within a run. Rebase after idle. Use the actual gap between acquisitions for HID Scan Time. A poll firing, a queued work item and a BLE delivery are all poor proxies for a new scan.

### Scheduler

Use separate states STARTING, IDLE, TRACKING, WAIT_CLEAR, RECOVER and SUSPENDED. Keep one timer owner, one I²C owner, and one acquisition in flight. These timing values are trial defaults and need traces on each pad.

- During bring-up prove continuous RDY first. For normal idle select `058F=05`, stop periodic reads and wait for an edge or explicit resync. TP_EVENT fires on position or finger changes (§8.8.1). Stationary fingers and a clearing palm latch can be silent.
- On the first live or suppressed sample, request `058F=04` **before closing that window**. Continue on every fresh RDY while tracking or blocked, including unchanged positions. Inspect the buffer and determine the mode change before close, then commit state and publish only after successful close. Return to `05` in the confirmed-clear session, publish that transition once and recheck the line. Never turn a suppressed frame into clear.
- After entering continuous mode, verify one window per cycle including Idle-Touch (§5.6). If runtime switching misbehaves, keep continuous mode for diagnostics. Qualify an alternative using `05` plus serialized forced reads while active/blocked, measured against the chip cycle. Do not poll from a second worker or resend cached coordinates to increase the apparent rate.
- Start a missing-window watchdog during tracking and WAIT_CLEAR. Initial threshold is twice the longest measured active/idle-touch interval plus 5 ms. On expiry attempt a forced read and log missed IRQs. Repeated absent edges with good bus reads indicate an RDY fault. Recover or explicitly flag degraded operation. An unplugged RDY at idle cannot be detected from silence alone. Test first-touch wake after long idle. A periodic health probe would have a measurable idle cost.
- Select the shortest **achievable** periods after measuring `000C`, RDY intervals, b3 of `0010`, bus time and current under load. A smaller period requests a faster rate. If the idle-touch period violates the integration timeout, tune it or revise the measured timeout before acceptance. Never increase scan numbers by duplicating data.

### Decoder and lifetime rules

Apply these checks in order. Never index records from an untrusted finger count.

1. Short read, failed close or invalid session → fault policy below. SHOW_RESET wins over every contact bit. Invalidate previous lifetimes, signal fault and repeat initialization. A trackpad ATI error blocks data. A trackpad re-ATI event interrupts continuity and requires a fresh clear. Record ALP errors separately and retest wake. RR_MISSED alone is diagnostic.
2. On PALM_DETECT, TOO_MANY_FINGERS or impossible count, discard XY, end all active lifetimes and publish BLOCKED once. These flags can suppress or clear XY (§§5.3, 5.5). Maintain WAIT_CLEAR until **both flags clear, count is zero and all strengths are zero in one valid sample**. Lifting only some fingers cannot restart the stream. If chip data remain inconsistent, enter recovery.
3. Examine all five slots, including holes. Use nonzero BE16 strength as the presence test, matching the Linux driver. Ignore inactive coordinates, even if stale or `FFFF`. Reject active `FFFF`, out-of-profile coordinates, and a count differing from popcount. Zero X or Y is valid. Log raw traces to verify strength semantics on each module. Fail closed on inconsistency.
4. A valid zero is CLEAR. In WAIT_CLEAR, ignore nonempty scans, including those after reconnect where the host requires physical lift. On a resync request always answer with the new state even if unchanged. During normal idle suppress redundant clears.
5. For each present slot retain its tag if continuously active. On every absent-to-present edge increment that slot's unsigned 16-bit counter, skipping zero. Never reset a tag on movement. A slot absent in this scan loses its tag immediately. Preserve counter history across sensor recovery. A link session change isolates MCU restarts. Two contacts replacing each other between scans in the same slot may be indistinguishable. Test rapid reuse and never infer identity from nearest XY.
6. Send a LIVE snapshot on every valid active scan. Confidence is per slot. A provisional profile may mark ordinary surviving contacts confident, with explicit qualification required against large contacts. An enabled hardware palm block destroys XY, so the best available response then is release and wait. Area counts channels and strength depends on tuning (§5.2). Neither measures contact width in mm. Document this limitation and test unintended taps. Do not claim Windows palm compliance from constant confidence.

### Error, power and recovery

A malformed frame, unrecoverable bus transaction or failed mode write breaks continuity. Signal FAULT once through the independent control path, invalidate active lifetimes and pending work, and enter RECOVER. Back off 100 ms initially, then up to 2 s between failed probes. Rate-limit logs and reset attempts. Allow keyboard work to continue. Only re-enter normal tracking after a successful probe, config verification and confirmed clear. The central's independent deadline must expire contacts even if the driver is stuck in a bus call. Investigate resets using supply, timing, ATI and WDT evidence. The internal watchdog is approximately 500 ms (§7.5). Leave it enabled as configured. Idle is not evidence that the host must feed it.

For explicit suspend, quiesce acquisition, invalidate pending work, send the terminal fault/stop state, mask IRQs and complete a session writing `0432=01`. On resume, force an access with the wake retry rule, write `0432=00` **within the successful waking session** and close it. The chip auto-reseeds (§7.3). Verify configuration, rearm and require fresh clear. After rail loss run cold initialization. Existing Swept disables ZMK sleep. Do not assume bus access from a suspended PM context or enable system sleep as part of this migration.

## 5. Required tests

Start with fake bus/time and deterministic decoder tests. The following fixture uses offsets into a zero-filled 45-byte array. Insert bytes in hexadecimal. Normal transitions start from a confirmed CLEAR.

| Input | Expected |
|---|---|
| `b[5]=1`, `b[38:45]=01 23 02 34 00 80 03` | Only slot 4 active, X=291, Y=564, strength=128, area=3, mask=16 |
| Add `b[10:17]=00 00 00 00 01 00 02`, count 2 | Valid origin and high-byte-only strength. Slot 4 retains its tag |
| Zero slot 0 strength, count 1, leave stale XY, then re-add | Only slot 0 lifts and gets a new tag on re-entry |
| `b[3]=80`, `b[4]=06` with active bytes | Reset wins. No XY or false clear |
| `b[4]=04` or `02`, then four valid contacts then zero | One BLOCKED, silence for four, CLEAR on valid zero, next down has a fresh tag |
| `b[4]=08` only with valid live data | Live data and a rate-miss metric |
| 44 bytes, count mismatch, active `FFFF`, failed close, stuck RDY, bus timeout | No corrupt output, bounded worker recovery and central release |
| Wake NACK then ACK, reset mid-setup, disabled SETUP_COMPLETE | Verify exact bus transcript, spacing, cleanup count and config replay |

Capture logic-analyzer traces for init, active, stationary, clear, forced wake, long idle and reset. Run the above cases on recorded data as well as fixtures. Include 10 minutes of motion and typing, a 10 s hold through timestamp wrap, contact at boot, five-to-overflow and repeated resets. Record active and idle current, IRQ misses, clock stretch, errors, cycle distribution by contact count and worker stack high-water. A bench log without right-half data cannot validate sensor behavior. Pass traces and measured constants to the [end-to-end matrix](ptp-gap-plan.md#8-acceptance-and-handoff).
