# Swept keyboard configuration

The right half sends up to five absolute contacts from the TPS43 to the
dongle over the BLE split link. The dongle exposes a Windows Precision
Touchpad over USB and Bluetooth. Windows handles taps and gestures.

## Windows build

Use the branches in [config/west.yml](config/west.yml). Keep
`zmk-config-swept`, `zmk-driver-iqs5xx-ptp` and `zmk-dongle-screen` together
under `D:\code\keyboard`, with ZMK and its Python environment in
`D:\code\zmk`. The builder uses the local checkouts. Run from this
repository in Git Bash.

```bash
./scripts/win/build.sh
```

[build.yaml](build.yaml) produces five images in `build_artifacts`.
Use `dongle-screen.uf2` for the XIAO BLE and
`swept_right_nice_nano__zmk.uf2` and `swept_left_nice_nano__zmk.uf2`
for the nice!nano halves. The two `settings_reset` images erase stored
settings and are unnecessary for normal updates.

## Touchpad profiles

The right half and dongle must use the same [profile](boards/shields/swept/swept_common.dtsi).
TPS43 defaults to 1024 × 1024 with a finger split factor of 8.
TPS65 (profile 2) has build coverage only.

See the [TPS43 bench results](docs/stage-d-verdict.md) for hardware
checks and limitations. The [integration plan](docs/ptp-gap-plan.md)
and [sensor plan](docs/iqs5xx-ptp-driver-plan.md) document the original design.
