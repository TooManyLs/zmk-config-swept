# Swept keyboard configuration

## Experimental touchpad branch

The right-half firmware uses the [IQS5xx-B000 module](https://github.com/TooManyLs/zmk-driver-iqs5xx-ptp). The initial milestone acquires absolute contacts on the right half. The split transport and Windows PTP endpoint are pending, so these images are for sensor testing.

On Windows, keep `zmk-driver-iqs5xx-ptp` beside this repo under `D:\code\keyboard`. Keep the ZMK checkout with its Python environment under `D:\code\zmk`. Run the existing builder from this repository's root.

```powershell
.\scripts\win\build.ps1
```

The builder scans the project names in `config/west.yml` to find local modules and uses the checked-out ZMK source. It puts the default TPS43 builds in `build_artifacts`. A separate west workspace or GitHub Actions needs the experimental driver branch on the remote.

For a right-half bench build, add the `zmk-usb-logging` snippet and `-DCONFIG_INPUT_IQS5XX_LOG_FRAMES=y` to the west build. For TPS65 also pass `-DDTS_EXTRA_CPPFLAGS=-DSWEPT_PTP_PROFILE=2` after the west command's `--` separator. Use the resulting USB serial log to verify app identity, configured resolution, contact transitions and stationary samples.

See the [integration plan](docs/ptp-gap-plan.md) and [sensor plan](docs/iqs5xx-ptp-driver-plan.md).
