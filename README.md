# Swept keyboard configuration

## Experimental touchpad branch

The right-half firmware uses the [IQS5xx-B000 module](https://github.com/TooManyLs/zmk-driver-iqs5xx-ptp). The initial milestone acquires absolute contacts on the right half. The standard right-half image is for sensor bring-up. The USB probe below tests Windows separately from the pad and BLE split transport.

On Windows, keep `zmk-driver-iqs5xx-ptp` beside this repo under `D:\code\keyboard`. Keep the ZMK checkout with its Python environment under `D:\code\zmk`. Run the existing builder from this repository's root.

```bash
./scripts/win/build.sh
```

The builder scans the project names in `config/west.yml` to find local modules and uses the checked-out ZMK source. It puts the default TPS43 builds in `build_artifacts`. A separate west workspace or GitHub Actions needs the experimental driver branch on the remote.

The right-half bench image exposes USB serial logging. The TPS43 profile uses the installed pad's 1024 × 1024 resolution register readback. The serial log records the application identity, configured resolution, contact transitions and stationary samples.

### USB probe on Windows

Run this from the Swept config repo in Git Bash with both repositories on `exp/ptp-touchpad`.

```bash
SWEPT_PTP_USB_PROBE=1 ./scripts/win/build.sh
```

This builds only the dongle probe and saves `build_artifacts/dongle-ptp-usb-probe.uf2`. Flash that file to the dongle and select USB as the keyboard output. When Windows reads touchpad capabilities, the probe attempts one sequence of one through five synthetic contacts about two seconds later. The first two groups move and the later groups hold. Reconnect USB to repeat.

For the synthetic size experiment, use `SWEPT_PTP_USB_PROBE=wide ./scripts/win/build.sh`.
This writes `dongle-ptp-usb-probe-wide.uf2` and changes the virtual surface width to 70 mm. It leaves the TPS43 profile untouched.

Check Settings → Bluetooth & devices → Touchpad with the dongle plugged in. On a PC with a built-in touchpad, compare the devices in Device Manager before and after plugging in. To verify all five contacts, capture the second HID interface and check input ID 5, counts one through five, and final tip-up records. Also check that normal keyboard input reaches Windows.

The probe uses a separate HID interface and emits synthetic USB contacts only. Restore `dongle-screen.uf2` for normal use. Physical touch forwarding and the BLE HID path are future milestones.

See the [integration plan](docs/ptp-gap-plan.md) and [sensor plan](docs/iqs5xx-ptp-driver-plan.md).
