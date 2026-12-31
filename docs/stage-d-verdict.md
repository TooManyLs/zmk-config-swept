# Stage D bench verdict — TPS43 integration

**31 December 2026 · Stage D remains open.** The real TPS43 works over USB
and, after an initial period of lag, over BLE alone. Keep **v2** as the
working dongle image. Stage E starts after the remaining
[acceptance tests in §8](ptp-gap-plan.md#8-acceptance-and-handoff) pass for
the claimed hardware and transports.

## Today's results

| Check | Verdict | Evidence |
|---|---|---|
| Right half → dongle | **PASS** for real touch | The [Stage C replay](stage-c-verdict.md) established the split path. The real sensor captures below show matching contact transitions and MTU 65. |
| TPS43 native USB | **PASS** for normal use | Windows recognized the touchpad. The operator confirmed movement, taps and gestures, then reported improved behavior after the USB fixes. USB continued to work on v2. |
| TPS43 native BLE v2 | **PASS** for recognition and steady use | With the dongle on a power bank and USB data disconnected, Windows 11 26H2 build 26300.10253 reported a single active five-contact touchpad. Its device path identified Swept BLE. The operator confirmed smooth operation after startup. |
| BLE v2 startup | **Open issue** | The operator observed lag for roughly the first minute. The initial impression that touch stopped permanently was corrected after longer use. Duration and cause remain unmeasured. |
| BLE v3 | **FAIL** | The operator reported it did not work. Reverted the latency and completion changes. The rebuilt combined UF2 matches v2 byte for byte. No single v3 change has been isolated as the cause. |
| TPS65 | **UNTESTED** | Deferred. All hardware results here apply to TPS43 only. |

Windows read capability `0x05`, all 256 certification bytes, mode `3` and
switches `0x03` over BLE. These were manual reads. The Windows touch report
counter saw no reports during its sampling window. Registration and operator
feedback establish functionality, but host traces of individual contact IDs,
lifts, timing and gesture behavior are still missing.

## Implementation and verification

- ZMK `5e5d1b4a` corrected USB contact lifetimes and split recovery. The
  freshness deadline now applies to live contacts. ZMK `6c013bd4` records
  the BLE v2 source used for the verified combined image.
- The original three-contact BLE experiment exposed HID collections but did
  not establish native operation. Its PuTTY log showed 316 additional local
  notification completions. That capture predates v2 and cannot measure v2
  startup or prove Windows receipt.
- **Deviation from the §5 and §7 proposal.** v2 keeps the USB clickpad
  fields and fits two six-byte contacts in a 16-byte notification. Windows
  sees 17 bytes including report ID 5. Three or four records require two
  notifications, five require three. Continuations share scan time and
  carry count zero. The compiled BLE map is 484 bytes including the
  unchanged 218-byte keyboard, consumer and mouse prefix.
- The rollback build passed for the combined dongle, BLE touch only, USB
  touch only and right half. Checks covered the compiled descriptors, GATT
  references, certification payload, UF2 contents, 1,024 contact-mask pairs
  and simulated host changes, suspend, timeout and reconnect. The USB-only
  and right-half binaries also match their saved images.

## What remains before Stage E

| Stage D evidence still needed | Next bench check |
|---|---|
| BLE startup and reconnect | Capture v2 from cold start through at least two minutes of movement, then repeat after reconnect. Compare the first minute with steady use. Correlate sensor and split counters, host completions and Windows receipt before changing timing. |
| Sensor corners and contact tracking | **UNTESTED** at full density. Trace one to five contacts on both transports, including corners, mixed lifts, rapid slot reuse, final releases and the third BLE packet. Verify tap settings, scroll, pinch and configured swipes. |
| Split and typing under load | **UNTESTED** against §8 limits. Run ten minutes per transport with five fingers moving and at least 1,000 key transitions per half. Compare loss and p95/p99 latency with a keyboard-only baseline. Measure moving and stationary report rates for one, two and five fingers. |
| Recovery and power | **UNTESTED** as a full hardware suite. Exercise held contacts, large contacts, overflow, output and profile switching, disconnect, brownout, restart, USB suspend and BLE reconnect. Measure cancellation timing, idle current and time to first report. |

**Stage E remains pending.** Pin the accepted revisions in the manifest
and reproduce the full five-row build matrix from a separate
clean west workspace. The current manifest still points to ZMK
`603bc3c7`. The local four-target rebuild does not establish reproducibility.

## Working images and rollback

Local workspace paths are relative to the ZMK keyboard project folder.
Keep the left half and split bonds unchanged. Use the combined v2 image on
the XIAO BLE dongle. The USB-only dongle image is the fallback.

| Image | Bytes | SHA-256 |
|---|---:|---|
| `stage-d-ble-v2/swept-dongle-ptp-usb-ble-v2.uf2` | 1,454,080 | `74afe7751e106239c5a022e963be6cc1aab418fe7486fd3e4e44968bf7c662e6` |
| `stage-d-usb/swept-right-tps43-nice-nano.uf2` | 476,672 | `4401ce3812231938e50af49902a5199caabdd5187b9e5a6efc7704317dcbe3e5` |
| `stage-d-usb/swept-dongle-ptp-usb-xiao-ble.uf2` | 1,443,840 | `b301185c931c59af722c2d88f41f3c700e27b4ef50ea66f2db2c6ccf700ad777` |

The local build used `& .\review\build.ps1 -Targets ble,bleonly,dongle,right`.
The v2 source snapshot is `review/ble-v2-src.zip`. Config `23c754e`, driver
`51eb3b2`, Zephyr `10ba6d0cb` and screen module `783dd88` were present at
verification. The screen module also had a local `brightness.c` edit.
The combined build used 726,832 bytes flash and 246,808 bytes RAM.

## Earlier USB bench evidence

The original USB trial used ZMK `a55c608b` and config `bcf258c`. Its
`build_artifacts/swept_right_nice_nano__zmk.uf2` and
`build_artifacts/dongle-ptp-usb-probe.uf2` predate the images above.

- The right-half capture (09:00–09:22 uptime) showed one, two and three fingers, persistent tags,
  active scans at 13 ms and idle scans at 50 ms. The two PuTTY windows
  aligned with about 29.76 seconds of uptime difference. All 23 touch
  starts and final releases matched. The logs did not cover every
  intermediate mask change or nine continuous minutes.
- The dongle capture (09:20–09:57 uptime, session 775031415) showed MTU 65, zero sequence gaps and zero decode errors
  in the window. Split RX and USB completions each advanced by 637.
  USB reports went from 12,533 to 13,170 with zero send errors. The host requested 257 bytes for each capability and certification read and wrote mode and switches twice each.
- Offline replay of 77 snapshots through the updated USB planner covered
  14 partial lifts and 23 final releases. The final mask was zero.
