# Stage C verdict — split PTP transport

Bench date: 2026-12-31. Images: right half synthetic replay
(`swept_right_synth`, UF2 396800 B) + dongle USB probe
(`dongle-ptp-usb-probe.uf2`, UF2 1439744 B). Evidence: COM5 PuTTY
capture, t=0:00–0:37.

## Result: PASS

| Check | Evidence |
|---|---|
| Session establishment | discovery → `MTU 65` → `subscribed` → `session active token 810630212 profile 1 surface 1024x1024` |
| Complete payload delivery | `rx 1021` frames in ~31 s with `badlen 0 decerr 0 staletok 0 gaps 0 errs 0`; seq continuous across ~10 synthetic cycles |
| Rate consistency | ~204 frames per 5 s tick ≈ active phase (ramp+hold) at the 100 Hz source period; ~2 s silences are the generator idle phase |
| Freshness deadline | per-frame `stale gap ~2017 ms` on idle resume; 5 s timer `silent …ms` when a tick lands mid-idle; clean resume, no resync |
| Frame state machine | `CLEAR→LIVE(active 1)→BLOCKED→CLEAR` cycles tracked exactly |
| Simultaneous keyboard | keyboard worked fine during the capture |

Anomaly (resolved, not serious): transient pairing loop against
`9C:C7:D3:5F:72:57` (err 9, unspecified) on a different connection for
~1 s after boot; never repeated. The PTP connection stayed encrypted and
flowing throughout.

## Acceptance (plan §8, Stage C row)

- Negotiated MTU: PASS (65)
- Complete payload captures: PASS (zero gaps, zero decode/token/length errors)
- Loss recovery: counters in place (`gaps`, `staletok`); no loss occurred at
  bench range — exercise optional
- Simultaneous keyboard test: PASS

## Deferred to Stage D

- USB output of decoded frames (Windows cursor/tap from real touch)
- Driver-bridge image bench run (real sensor frames instead of synth)
- Source-side mailbox counters via COM8 (optional corroboration)

## Code

- zmk `exp/ptp-touchpad`: `9e247da3` source bridge, `ed3f8cb5` central
  bridge (plus codec/packing/probe commits below them)
- config `exp/ptp-touchpad`: `6f6b6e4` source node, `9315834` sink node