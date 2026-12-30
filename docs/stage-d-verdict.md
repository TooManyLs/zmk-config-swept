# Stage D bench verdict — integration (real driver, USB host path)

Date: 2026-12-31. Result: **PASS** for the TPS43 / USB-native cells; remaining
cells listed at the end.

## Images

| Half | Artifact | Size | Revision |
|---|---|---|---|
| Right (nice_nano) | `build_artifacts/swept_right_nice_nano__zmk.uf2` | 474 112 B | zmk `a55c608b`, config `bcf258c`, driver bridge + USB logging |
| Dongle (xiao_ble) | `build_artifacts/dongle-ptp-usb-probe.uf2` | 1 440 768 B | zmk `a55c608b`, central bridge + split forwarding |
| Left | unchanged | — | no PTP role |

## Evidence

Two synchronized PuTTY captures (dongle COM5 + right half), same session.
The right half powered up ~30.6 s after the dongle; with that offset every
sensor mask event on the right matches the dongle's `active` value.

Capture 1 — right half (driver side), uptime 09:00–09:22:

- Real TPS43 contacts: `Slot K tag T XY x,y strength S area A`, tags persist
  across scans (single finger 418→440, second 261→274, third 46→50) — contact
  identity tracking intact.
- Masks 0x01 (1 finger), 0x03 (2), 0x07 (3); lifts `state 0 mask 0x00`.
- Active scan cycle 13 ms, idle 50 ms; XY values within 0–1023 including
  edge contacts (36, 51, 955, 997).
- No source-side errors in the window.

Capture 2 — dongle (central + USB output), uptime 09:20–09:57:

- Session `tok 775031415` stable for 9+ min: `rx 13189 badlen 0 decerr 0
  staletok 0 gaps 0 errs 0 mtu 65` — lossless delivery under real touch.
- `active` mirrors the right half's sensor masks exactly (1/3/7 with matching
  confidence bits) at four or more offset-aligned points.
- Probe output counter tracks touch bursts: `reports 12533 → 13170` during
  the activity window, `error 0`, cap/cert 257/257, mode/switch writes 2/2.
- Windows 11 recognized the device and the user confirmed: "Everything feels
  fine. All gestures work as intended." (cursor, taps, multi-finger gestures).

## Benign observations

- `stale gap` / `silent` warnings during the bench are inter-gesture idle
  pauses (finger off the pad), not transport loss — `gaps 0` proves sequence
  continuity. The 100 ms freshness deadline is calibrated for the synthetic
  100 Hz stream; on real touch it flags legitimate pauses. Candidate polish:
  only flag staleness while a contact is live.
- Boot warning "Have 4 combos!" — pre-existing, unrelated.

## Remaining Stage D cells (plan §8)

- TPS65 variant — deprioritized by owner ("not relevant in the moment").
- BLE host path (dongle as BLE touchpad with USB data disconnected).
- 4–5 contact verification (this window reached 3), edge/corner sweep,
  mixed lifts and rapid reuse at full density.
- Recovery and power suite: unplug, brownout, restart, bond reconnect,
  output toggle, USB suspend/resume.
- Host switching rehearsal; Windows build number not recorded in captures.
