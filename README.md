# ubuntu-mipi-camera-setup

Enable the Intel MIPI camera on Ubuntu certified platforms with one script.

## Usage

```bash
sudo ./enable-mipi-camera.sh            # interactive
sudo ./enable-mipi-camera.sh --yes      # no confirmation prompts
./enable-mipi-camera.sh --dry-run       # report only (needs sudo for dmesg/lspci)
```

Tested on Ubuntu 26.04 (`resolute`).

## Output markers

- `✅` requirement satisfied / step succeeded
- `❌` requirement missed / step failed
- `📋` system summary information

The report ends with an `=== Requirements summary ===` block so you can see
at a glance which requirements are satisfied and which are missed.

## What the script does

The script must run with `sudo`; every system-changing step asks for
confirmation (skipped with `--yes`).

1. **Sanity checks** — Ubuntu 26.04, a MIPI camera PCI device
   (`Multimedia controller [0480]` in `sudo lspci -nn`), and TPM FDE
   detection.
2. **System report** (read-only) —
   - BIOS version and date (`/sys/class/dmi/id`)
   - Secure Boot state (EFI `SecureBoot` variable, `mokutil` fallback)
   - kernel version from `dmesg` (`Linux version ...`)
   - MIPI sensor type, from `/sys/bus/i2c/devices/*/name` and
     `/sys/class/video4linux/*/name`
   - missing kernel modules, IPU firmware, and packages
   - conflicting DKMS packages
3. **DKMS cleanup** — removes `intel-usbio-dkms`, `intel-ipu6-dkms`,
   `intel-ipu7-dkms` if installed (they conflict with the distro modules).
4. **Install**, following [wiki.ubuntu.com/Lenovo](https://wiki.ubuntu.com/Lenovo)
   ("The Intel MIPI Camera on 26.04"):
   - `sudo apt install ubuntu-oem-keyring`
   - write the temporary `/etc/apt/sources.list.d/lenovo-oem.sources`
     pointing at `http://lenovo.archive.canonical.com` (suite `resolute`,
     component `sutton`)
   - `sudo apt update`
   - `sudo ubuntu-drivers list | grep -E 'libcamhal|oem-sutton'`
     (the three DKMS packages are never selected)
   - install the selected `oem-sutton-*-meta` and `libcamhal-*` packages;
     the meta's `Recommends` pulls
     `linux-modules-{ipu6,ipu7,vision,usbio,v4l2loopback}-generic-hwe-26.04`
   - when no `oem-sutton-*-meta` is offered, install those
     `linux-modules-*-hwe-26.04` packages explicitly together with
     `libcamhal-ipu75xa`
   - remove the temporary `lenovo-oem.sources` once the meta package has
     installed its own `oem-sutton-*.sources` (otherwise apt reports the
     archive twice)
5. **After-report** and reboot hint.

## Supported sensors

Detected from sysfs and checked against the drivers from
[intel/ipu6-drivers](https://github.com/intel/ipu6-drivers):

`hm11b1`, `ov01a1s`, `ov01a10`, `ov02c10`, `ov02e10`, `ov2740`, `hm2170`,
`hm2172`, `hi556`, plus `imx471`.

## Notes

- **TPM FDE is not supported** with the Intel MIPI camera
  ([LP: 2175824](https://bugs.launchpad.net/canonical-kernel-snaps/+bug/2175824)).
  The script detects TPM-backed full disk encryption and stops before
  changing anything.
- Reboot after installation to load the new modules.
- If the camera fails with `Requesting signed firmware ...` after a kernel

## Known issues

 - sony IMX471 sensor https://github.com/intel/ipu7-camera-hal/pull/107/
  update, the IPU driver may have been pulled into the initramfs without its
  firmware. Rebuild it with `sudo update-initramfs -k $(uname -r) -u`.
