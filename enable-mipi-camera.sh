#!/usr/bin/env bash
#
# enable-mipi-camera.sh - enable the Intel MIPI camera on Ubuntu 26.04
#
# Prints a system report (BIOS, kernel, sensor, missing drivers), then
# installs the required packages following
# https://wiki.ubuntu.com/Lenovo ("The Intel MIPI Camera on 26.04").
#
# Output markers:
#   ✅ requirement satisfied / step succeeded
#   ❌ requirement missed / step failed
#
# Every system change asks for confirmation unless --yes is given.
#
set -euo pipefail

readonly WIKI_URL='https://wiki.ubuntu.com/Lenovo'
readonly OEM_KEYRING='/usr/share/keyrings/ubuntu-oem-keyring.gpg'
readonly OEM_SOURCE='/etc/apt/sources.list.d/lenovo-oem.sources'
readonly OEM_SOURCE_CONTENT='Types: deb
URIs: http://lenovo.archive.canonical.com
Suites: resolute
Components: sutton
Signed-By: /usr/share/keyrings/ubuntu-oem-keyring.gpg'
# Sensor ACPI IDs accepted by the kernel's ipu-bridge
# (drivers/media/pci/intel/ipu-bridge.c), as reported in
# "Found supported sensor OVTI08F4:00".
readonly SUPPORTED_SENSOR_IDS=(
    INT33F0 INT346D INT3474 INT3479 INT347A INT347E INT3537 INTC10C5
    OVTI01A0 OVTI01AS OVTI02C1 OVTI02E1 OVTI05C1 OVTI08A1 OVTI08F4
    OVTI13B1 OVTIDB10 OVTI2680 OVTI8856 SONY471A TBE20A0 XMCC0003
)
# Sensor driver names (https://github.com/intel/ipu6-drivers and in-tree).
readonly SUPPORTED_SENSORS=(hm11b1 ov01a1s ov01a10 ov02c10 ov02e10 ov2740 hm2170 hm2172 hi556 imx471)
# Module packages set via Recommends by oem-sutton-*-meta (fallback list).
readonly HWE_MODULES=(
    linux-modules-ipu6-generic-hwe-26.04
    linux-modules-ipu7-generic-hwe-26.04
    linux-modules-vision-generic-hwe-26.04
    linux-modules-usbio-generic-hwe-26.04
    linux-modules-v4l2loopback-generic-hwe-26.04
)
# Out-of-tree DKMS drivers that must not be used with the distro modules.
readonly CONFLICTING_DKMS=(intel-usbio-dkms intel-ipu6-dkms intel-ipu7-dkms)

YES=false
DRY_RUN=false
IPU_KIND=''
RELEASE_INFO=''
IPU_LINE=''
TPM_STATUS=''
TPM_OK=true

usage() {
    cat <<EOF
Usage: sudo $0 [--yes] [--dry-run]

Enable the Intel MIPI camera on Ubuntu 26.04 (resolute) by installing the
OEM camera packages described at ${WIKI_URL}

Output markers: ✅ satisfied, ❌ missed, 📋 system information.

Options:
  --yes       Do not ask for confirmation before system changes.
  --dry-run   Print the report and planned actions; change nothing.
  --help      Show this help.
EOF
}

die() {
    printf '❌ Error: %s\n' "$*" >&2
    exit 1
}

info() {
    printf '%s\n' "$*"
}

ok() {
    printf '✅ %s\n' "$*"
}

bad() {
    printf '❌ %s\n' "$*"
}

summary() {
    printf '📋 %s\n' "$*"
}

# aligned "Label: value" line for the system information block;
# '\n' (literal or real) inside the value starts a new line, with
# continuation lines aligned under the first value. A '\n' at the end
# of the label puts the value on its own full-width line(s).
kv() {
    local label=${1//\\n/$'\n'} value=${2//\\n/$'\n'} line first=true
    if [[ $label == *$'\n'* ]]; then
        printf '%s:\n' "${label%$'\n'}"
        while IFS= read -r line; do
            printf '%s\n' "$line"
        done <<<"$value"
        return 0
    fi
    while IFS= read -r line; do
        if $first; then
            printf '%-28s %s\n' "$label:" "$line"
            first=false
        else
            printf '%-28s %s\n' '' "$line"
        fi
    done <<<"$value"
}

warn() {
    printf '❌ Warning: %s\n' "$*" >&2
}

# ask <question> -> success on yes (always yes with --yes)
ask() {
    local reply
    if $YES; then
        printf '%s [y/N] y (--yes)\n' "$1"
        return 0
    fi
    read -r -p "$1 [y/N] " reply
    [[ $reply == [yY] || $reply == [yY][eE][sS] ]]
}

pkg_installed() {
    local status
    status=$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) || return 1
    [[ $status == installed ]]
}

installed_matching() {
    # print installed package names matching a dpkg glob
    dpkg-query -W -f='${Package} ${db:Status-Status}\n' "$1" 2>/dev/null |
        awk '$2 == "installed" {print $1}' || true
}

module_available() {
    modinfo -k "$(uname -r)" -n "$1" >/dev/null 2>&1
}

module_loaded() {
    grep -q "^$1 " /proc/modules 2>/dev/null
}

apt_available() {
    apt-cache show "$1" >/dev/null 2>&1
}

# map a sensor ACPI ID (or driver name) to its marketing name
sensor_model() {
    case ${1%%:*} in
    INT33F0) echo MT9M114 ;;
    INT346D) echo S5K3J1 ;;
    INT3474) echo OV2740 ;;
    INT3479) echo OV5670 ;;
    INT347A) echo OV8865 ;;
    INT347E) echo OV7251 ;;
    INT3537) echo HI556 ;;
    INTC10C5) echo LT6911UXE ;;
    OVTI01A0) echo OV01A10 ;;
    OVTI01AS) echo OV01A1S ;;
    OVTI02C1) echo OV02C10 ;;
    OVTI02E1) echo OV02E10 ;;
    OVTI05C1) echo OV05C10 ;;
    OVTI08A1) echo OV08A10 ;;
    OVTI08F4) echo OV08x40 ;;
    OVTI13B1 | OVTIDB10) echo OV13B10 ;;
    OVTI2680) echo OV2680 ;;
    OVTI8856) echo OV8856 ;;
    SONY471A | TBE20A0) echo IMX471 ;;
    XMCC0003) echo T4KA3 ;;
    *) echo "${1%%:*}" ;;
    esac
}

# is the sensor name (ACPI ID like OVTI08F4:00, or driver name) supported?
sensor_supported() {
    local base=${1%%:*} up low
    up=${base^^}
    low=${base,,}
    case " ${SUPPORTED_SENSOR_IDS[*]} " in
    *" $up "*) return 0 ;;
    esac
    case " ${SUPPORTED_SENSORS[*]} " in
    *" $low "*) return 0 ;;
    esac
    return 1
}

for arg in "$@"; do
    case $arg in
        --yes) YES=true ;;
        --dry-run) DRY_RUN=true ;;
        --help | -h)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "Unknown option: $arg"
            ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    if $DRY_RUN; then
        summary "Running unprivileged (dry run): dmesg and LUKS checks may be incomplete."
    else
        die "Run this script with sudo: sudo $0"
    fi
fi


# ---------------------------------------------------------------------------
# Step 1: sanity checks (Ubuntu release, IPU hardware, TPM FDE).
# ---------------------------------------------------------------------------

check_release() {
    [[ -r /etc/os-release ]] || die "Cannot identify the Ubuntu release."
    # shellcheck source=/dev/null
    . /etc/os-release
    [[ ${ID:-} == ubuntu && ${VERSION_CODENAME:-} == resolute ]] ||
        die "This installer is tested on Ubuntu 26.04 (resolute)."
    RELEASE_INFO="Ubuntu ${VERSION_ID} (${VERSION_CODENAME})"
}

find_ipu() {
    # Any PCI "Multimedia controller [0480]" is the MIPI camera (Intel IPU).
    local line
    if command -v lspci >/dev/null 2>&1; then
        while IFS= read -r line; do
            IPU_LINE=$line
            case $line in
            *[Pp]anther* | *IPU7* | *ipu7*) IPU_KIND=ipu7 ;;
            *) IPU_KIND=ipu6 ;;
            esac
            return 0
        done < <(lspci -nn | grep -F 'Multimedia controller [0480]' || true)
        bad "MIPI camera: no 'Multimedia controller [0480]' device in 'sudo lspci -nn'"
        die "No MIPI camera (PCI class 0480) found."
    fi
    warn "lspci not found; falling back to /sys/bus/pci."
    local device_dir
    for device_dir in /sys/bus/pci/devices/*; do
        [[ -r $device_dir/class ]] || continue
        if [[ $(<"$device_dir/class") == 0x048000 ]]; then
            IPU_LINE="${device_dir##*/} (Multimedia controller [0480])"
            IPU_KIND=ipu6
            if [[ -r $device_dir/device ]]; then
                case $(<"$device_dir/device") in
                0xb05d | 0x645d) IPU_KIND=ipu7 ;;
                esac
            fi
            return 0
        fi
    done
    bad "MIPI camera: no PCI class 0480 device found"
    die "No MIPI camera (PCI class 0480) found."
}

check_tpm_fde() {
    # TPM-backed FDE does not support the Intel MIPI camera:
    # https://bugs.launchpad.net/canonical-kernel-snaps/+bug/2175824
    local root_src cryptdev types
    if ! compgen -G '/sys/class/tpm/tpm*' >/dev/null; then
        TPM_STATUS='not enabled (no TPM present)'
        return 0
    fi

    root_src=$(findmnt -no SOURCE /)
    types=$(lsblk -s -no TYPE "$root_src" 2>/dev/null | sort -u || true)
    if ! grep -qx crypt <<<"$types"; then
        TPM_STATUS='not enabled (TPM present, root not encrypted)'
        return 0
    fi

    cryptdev=$(lsblk -s -p -no NAME,TYPE "$root_src" 2>/dev/null |
        awk '$2 == "crypt" {print $1; exit}')
    if [[ -n $cryptdev && $EUID -ne 0 ]]; then
        TPM_STATUS="not verified (root on $cryptdev; run with sudo to verify)"
        TPM_OK=false
        return 0
    fi
    if [[ -n $cryptdev ]] &&
        cryptsetup luksDump "$cryptdev" 2>/dev/null | grep -q 'systemd-tpm2'; then
        bad "TPM FDE: enabled (root on $cryptdev)"
        die "TPM-backed full disk encryption is enabled.
The Intel MIPI camera is NOT supported with TPM FDE, see
https://bugs.launchpad.net/canonical-kernel-snaps/+bug/2175824
Reinstall without TPM FDE (or with passphrase-only encryption) to use the camera."
    fi
    if [[ -n $cryptdev ]] &&
        command -v systemd-cryptenroll >/dev/null 2>&1 &&
        systemd-cryptenroll "$cryptdev" 2>/dev/null | grep -q tpm2; then
        bad "TPM FDE: enabled ($cryptdev has a TPM2 enrollment)"
        die "TPM-backed full disk encryption is enabled.
The Intel MIPI camera is NOT supported with TPM FDE, see
https://bugs.launchpad.net/canonical-kernel-snaps/+bug/2175824"
    fi
    if [[ -e /var/lib/systemd/tpm2-srk-public-key.tpm2_public ||
        -e /var/lib/systemd/tpm2-srk-public-key.blob ]]; then
        bad "TPM FDE: enabled (systemd TPM2 SRK key present)"
        die "A systemd TPM2 FDE setup was detected.
The Intel MIPI camera is NOT supported with TPM FDE, see
https://bugs.launchpad.net/canonical-kernel-snaps/+bug/2175824"
    fi
    TPM_STATUS='not enabled (encrypted root without TPM enrollment; passphrase LUKS)'
}

# ---------------------------------------------------------------------------
# Step 2: read-only system report.
# ---------------------------------------------------------------------------

report() {
    local name token line path
    local -a found_sensors=() sensor_bases=() missing_modules=() missing_pkgs=()
    local -a modules=(ipu-bridge "intel-$IPU_KIND" "intel-$IPU_KIND-isys" "intel-$IPU_KIND-psys")
    local sensor_ok=false modules_ok=true pkgs_ok=true fw_ok=true dkms_ok=true
    local camhal meta

    local vendor product bios_date bios ec kernel_line
    # shellcheck disable=SC2034  # bios_date kept for the commented kv below
    vendor=unknown product=unknown bios=unknown bios_date=unknown ec=unknown
    [[ -r /sys/class/dmi/id/sys_vendor ]] &&
        vendor=$(</sys/class/dmi/id/sys_vendor)
    [[ -r /sys/class/dmi/id/product_name ]] &&
        product=$(</sys/class/dmi/id/product_name)
    [[ -r /sys/class/dmi/id/bios_version ]] &&
        bios=$(</sys/class/dmi/id/bios_version)
    # shellcheck disable=SC2034  # bios_date kept for the commented kv below
    [[ -r /sys/class/dmi/id/bios_date ]] &&
        bios_date=$(</sys/class/dmi/id/bios_date)
    local ec_id='' ec_rel=''
    if line=$(dmesg 2>/dev/null | grep -m1 'thinkpad_acpi: ThinkPad BIOS' |
        grep -oE 'EC [A-Z0-9]+' || true) && [[ -n $line ]]; then
        ec_id=${line#EC }
    fi
    [[ -r /sys/class/dmi/id/ec_firmware_release ]] &&
        ec_rel=$(</sys/class/dmi/id/ec_firmware_release)
    if [[ -n $ec_id && -n $ec_rel ]]; then
        ec="$ec_id ($ec_rel)"
    elif [[ -n $ec_id ]]; then
        ec=$ec_id
    elif [[ -n $ec_rel ]]; then
        ec=$ec_rel
    fi
    kernel_line=$(uname -r)

    local sb='unknown' sbfile sbval
    if [[ ! -d /sys/firmware/efi ]]; then
        sb='disabled (not an EFI system)'
    else
        sbfile=$(compgen -G '/sys/firmware/efi/efivars/SecureBoot-*' | head -n1 || true)
        if [[ -n $sbfile && -r $sbfile ]]; then
            sbval=$(od -An -j4 -N1 -tu1 "$sbfile" 2>/dev/null | tr -d ' ')
            case $sbval in
            0) sb='Disabled' ;;
            1) sb='Enabled' ;;
            esac
        fi
        if [[ $sb == unknown ]] && command -v mokutil >/dev/null 2>&1; then
            line=$(mokutil --sb-state 2>/dev/null | head -n1 || true)
            [[ -n $line ]] && sb=$line
        fi
    fi

    summary "System Info:"
    kv 'Vendor' "$vendor"
    kv 'Product Name' "$product"
    kv 'BIOS Version' "$bios"
    #kv 'BIOS Date' "$bios_date"
    kv 'EC' "$ec"
    kv 'Secure Boot' "$sb"
    kv 'TPM FDE' "$TPM_STATUS"
    kv 'Release' "$RELEASE_INFO"
    kv 'Kernel' "$kernel_line"
    kv 'IPU device\n' "$IPU_LINE"

    local base
    # kernel's own verdict:
    # "intel-ipu6 0000:00:05.0: Found supported sensor OVTI08F4:00"
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        token=${line##* }
        base=${token,,}
        base=${base%%:*}
        if [[ " ${sensor_bases[*]} " != *" $base "* ]]; then
            sensor_bases+=("$base")
            found_sensors+=("Sensor: $token ($(sensor_model "$token"), from dmesg)")
        fi
    done < <(dmesg 2>/dev/null | grep -oE 'Found supported sensor [A-Za-z0-9]+:[0-9]+' || true)

    # sysfs: i2c device names carry the ACPI ID ("OVTI08F4:00");
    # v4l subdev names look like "<driver> <bus>-<addr>"
    for path in /sys/bus/i2c/devices/*/name /sys/class/video4linux/*/name; do
        [[ -e $path ]] || continue
        IFS= read -r name <"$path" || continue
        token=${name%% *}
        base=${token,,}
        base=${base%%:*}
        [[ -n $base ]] || continue
        if [[ " ${sensor_bases[*]} " == *" $base "* ]]; then
            continue
        fi
        if sensor_supported "$token"; then
            sensor_bases+=("$base")
            found_sensors+=("✅ Sensor: $name ($(sensor_model "$token"), $path)")
        elif [[ $name =~ ^(.+)[[:space:]]+[0-9]+-[[:xdigit:]]{4}$ ]]; then
            # v4l camera subdev with an unknown sensor: report it
            sensor_bases+=("$base")
            found_sensors+=("❌ UNSUPPORTED sensor: $name ($path)")
        fi
    done
    if ((${#found_sensors[@]} == 0)); then
        bad "Sensor: no MIPI sensor visible in sysfs yet (expected before drivers are installed)"
    else
        printf '%s\n' "${found_sensors[@]}"
    fi
    # requirement: at least one supported sensor
    for line in "${found_sensors[@]}"; do
        [[ $line == '✅'* ]] && sensor_ok=true
    done

    for name in "${modules[@]}"; do
        if module_available "$name"; then
            line="present"
            module_loaded "$name" && line="present, loaded"
            ok "module $name: $line"
        else
            bad "module $name: MISSING"
            missing_modules+=("$name")
            modules_ok=false
        fi
    done

    local fw
    fw=$(compgen -G '/lib/firmware/intel/ipu/ipu*_fw.bin*' || true)
    if [[ -n $fw ]]; then
        while IFS= read -r line; do ok "firmware: $line"; done <<<"$fw"
    else
        bad "firmware: MISSING /lib/firmware/intel/ipu/ipu*_fw.bin(.zst)"
        fw_ok=false
    fi

    local pkg
    for pkg in "${HWE_MODULES[@]}"; do
        if pkg_installed "$pkg"; then
            ok "package $pkg: installed"
        else
            bad "package $pkg: MISSING"
            missing_pkgs+=("$pkg")
            pkgs_ok=false
        fi
    done

    for pkg in "${CONFLICTING_DKMS[@]}"; do
        if pkg_installed "$pkg"; then
            bad "package $pkg: installed (should be removed)"
            dkms_ok=false
        fi
    done
    camhal=$(installed_matching 'libcamhal-*')
    meta=$(installed_matching 'oem-sutton-*')
    if [[ -n $camhal ]]; then
        ok "libcamhal packages installed: $camhal"
    else
        bad "libcamhal packages: none installed"
    fi
    if [[ -n $meta ]]; then
        ok "oem-sutton meta packages installed: $meta"
    else
        bad "oem-sutton meta packages: none installed"
    fi
}

# ---------------------------------------------------------------------------
# Step 3: remove conflicting DKMS packages.
# ---------------------------------------------------------------------------

purge_dkms() {
    local pkg
    local -a present=()
    for pkg in "${CONFLICTING_DKMS[@]}"; do
        pkg_installed "$pkg" && present+=("$pkg")
    done
    ((${#present[@]} > 0)) || return 0

    info ""
    info "=== Step 3: remove conflicting DKMS packages ==="
    info "These out-of-tree DKMS drivers conflict with the distro modules:"
    printf '  %s\n' "${present[@]}"
    ask "Remove ${present[*]}?" || {
        bad "DKMS cleanup: kept ${present[*]}; module conflicts may persist."
        return 0
    }
    apt-get purge -y "${present[@]}"
    ok "DKMS cleanup: removed ${present[*]}"
}

# ---------------------------------------------------------------------------
# Step 4: install packages, following the wiki.
# ---------------------------------------------------------------------------

install_packages() {
    local pkg
    local -a selection=() meta=() camhal=() install_list=() fallback=()

    info "Following ${WIKI_URL}"

    ask "Add the temporary OEM apt source ($OEM_SOURCE) and run 'apt update'?" || {
        bad "Install: aborted before any change."
        exit 0
    }

    apt-get update
    apt-get install -y ubuntu-oem-keyring ubuntu-drivers-common
    [[ -f $OEM_KEYRING ]] ||
        die "The OEM keyring was installed but $OEM_KEYRING is missing."
    ok "OEM keyring installed ($OEM_KEYRING)"

    if [[ -e $OEM_SOURCE && $(<"$OEM_SOURCE") != "$OEM_SOURCE_CONTENT" ]]; then
        die "$OEM_SOURCE already exists with different contents; not replacing it."
    fi
    printf '%s\n' "$OEM_SOURCE_CONTENT" >"$OEM_SOURCE"
    ok "Temporary OEM source written ($OEM_SOURCE)"
    summary "The meta package provides its own .sources file; the temporary one is removed below."

    apt-get update

    mapfile -t selection < <(
        ubuntu-drivers list 2>/dev/null |
            grep -E 'libcamhal|oem-sutton' |
            grep -Ev 'intel-(usbio|ipu6|ipu7)-dkms' || true
    )
    ((${#selection[@]} > 0)) ||
        die "ubuntu-drivers offered no libcamhal/oem-sutton packages for this system."

    info "ubuntu-drivers selected:"
    printf '  %s\n' "${selection[@]}"
    for pkg in "${selection[@]}"; do
        if [[ $pkg == oem-sutton-* ]]; then
            meta+=("$pkg")
        else
            camhal+=("$pkg")
        fi
    done

    if ((${#meta[@]} > 0)); then
        # The meta package pulls the HWE module packages via Recommends.
        install_list=("${meta[@]}" "${camhal[@]}")
        info "oem-sutton meta package found; its Recommends provide: ${HWE_MODULES[*]}"
    else
        bad "No oem-sutton-*-meta offered; using the fallback module list."
        for pkg in "${HWE_MODULES[@]}"; do
            if apt_available "$pkg"; then
                fallback+=("$pkg")
            else
                bad "$pkg is not available in the configured archives."
            fi
        done
        ((${#camhal[@]} > 0)) || camhal=(libcamhal-ipu75xa)
        install_list=("${fallback[@]}" "${camhal[@]}")
    fi

    ask "Install these packages?" || {
        bad "Install: aborted; $OEM_SOURCE left in place for a later retry."
        exit 0
    }
    # No --no-install-recommends: the meta depends on that to pull the modules.
    apt-get install -y "${install_list[@]}"
    ok "Installed: ${install_list[*]}"

    # The meta package ships its own .sources file; drop the manual one so
    # apt does not see the archive twice (wiki: "Remove the duplicated
    # source.list which is provided by oem-sutton-xxx-meta").
    if ((${#meta[@]} > 0)); then
        if compgen -G '/etc/apt/sources.list.d/oem-sutton-*.sources' >/dev/null; then
            rm -f "$OEM_SOURCE"
            ok "Removed $OEM_SOURCE (the meta package provides its own sources)"
        else
            bad "No oem-sutton-*.sources found; keeping $OEM_SOURCE for now."
        fi
    else
        summary "Keeping $OEM_SOURCE: no meta package provides a replacement."
    fi
}

# ---------------------------------------------------------------------------
# Step 5: after-report and reboot hint.
# ---------------------------------------------------------------------------

after_report() {
    local pkg
    for pkg in "${HWE_MODULES[@]}"; do
        if pkg_installed "$pkg"; then
            ok "package $pkg: installed"
        else
            bad "package $pkg: still missing"
        fi
    done
    local fw
    fw=$(compgen -G '/lib/firmware/intel/ipu/ipu*_fw.bin*' || true)
    if [[ -n $fw ]]; then
        while IFS= read -r pkg; do ok "firmware: $pkg"; done <<<"$fw"
    else
        bad "firmware: still missing"
    fi
    for pkg in "${CONFLICTING_DKMS[@]}"; do
        pkg_installed "$pkg" && bad "$pkg is still installed"
    done

    info ""
    summary "All steps completed. Reboot to load the new modules:"
    info "  sudo reboot"
    info ""
    summary "Note: if the camera still fails with 'Requesting signed firmware ...'"
    info "after a kernel update, the driver may have been pulled into the"
    info "initramfs without its firmware; rebuild it with:"
    info "  sudo update-initramfs -k \$(uname -r) -u"
}

# ---------------------------------------------------------------------------

if $DRY_RUN; then
    info "NOTED: DRY-RUN MODE: no changes will be made)"
    check_release
    find_ipu
    check_tpm_fde
    report
    info ""
    exit 0
fi

check_release
find_ipu
check_tpm_fde
report
purge_dkms
install_packages
after_report
