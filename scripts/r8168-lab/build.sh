#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
out=$repo/dist/r8168-lab
fw_out=$repo/dist/r8168-firmware-file-lab
mkdir -p "$out" "$fw_out" "$work/firmware-file"
cd "$work"
download() {
    local name=$1 sha=$2 url=$3
    curl --fail --silent --show-error --location --retry 3 --max-time 180 -o "$name" "$url"
    printf '%s  %s\n' "$sha" "$name" | sha256sum -c -
}
download linux-7.3.8.tar.xz 92e118f37ec9971bb20f91144cc5907fac4af7899f60109681ce2462e0e22eec \
    https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.8.tar.xz
download published.itb 2414537af4bce4a197e463f3e2c98837526497e965d11435139e6095010cbbb9 \
    https://github.com/mizb/shield-darcy-kernel/releases/download/v7.3.8-darcy-bbrv3/darcy-kernel-7.3.8-darcy-bbrv3.itb
download bbr.patch a4890a5aff60723845472d6bbb3eca518ae87a8832cf9b6e863f457e2571a1ff \
    https://raw.githubusercontent.com/byJoey/Actions-bbr-v3/c28546df653cb247500ba38736a55aa584347d27/patches/bbrv3-linux-7.3.patch
download realtek.tar.bz2 61deb2a9cb7d6b08748ad51734b108da95d629712b64b204e2e6bd3f16d0a48f \
    https://deb.debian.org/debian/pool/non-free/r/r8168/r8168_8.055.00.orig.tar.bz2
python3 "$repo/scripts/r8168-lab/public-fit-input.py" published.itb inputs
tar -xJf linux-7.3.8.tar.xz
tar -xjf realtek.tar.bz2
tar -xjf realtek.tar.bz2 -C "$work/firmware-file"
src=$work/linux-7.3.8
obj=$work/obj
driver=$work/r8168-8.055.00/src
fw_driver=$work/firmware-file/r8168-8.055.00/src

# Linux 7.3 no longer consumes EXTRA_CFLAGS. Preserve the vendor's actual
# feature choices, including the conditional firmware mode, in both builds.
for makefile in "$driver/Makefile" "$fw_driver/Makefile"; do
    grep -E '^[[:blank:]]*EXTRA_CFLAGS[[:blank:]]*\+=' "$makefile" >/dev/null
    sed -Ei 's/^([[:blank:]]*)EXTRA_CFLAGS([[:blank:]]*\+=)/\1ccflags-y\2/' "$makefile"
done

apply_patch() {
    local file=$1
    if patch --batch --silent -p1 --forward --dry-run < "$file"; then
        patch --batch --silent -p1 --forward < "$file"
    elif patch --batch --silent -p1 --reverse --dry-run < "$file"; then
        printf 'Already upstream: %s\n' "$(basename "$file")"
    elif patch --batch --silent -p1 --forward --fuzz=3 --dry-run < "$file"; then
        patch --batch --silent -p1 --forward --fuzz=3 < "$file"
    else
        return 1
    fi
}
pushd "$src" >/dev/null
apply_patch "$work/bbr.patch"
grep -q '^#define BBR_VERSION[[:space:]]*3' net/ipv4/tcp_bbr.c
for p in "$repo"/patches/linux/*.patch; do
    if ! apply_patch "$p"; then
        case "$(basename "$p")" in
            0002-*|0003-*|0007-*) exit 31 ;;
            *) printf 'Optional graphics patch unavailable: %s\n' "$(basename "$p")" ;;
        esac
    fi
done
popd >/dev/null

mkdir -p "$obj"
install -m 0644 inputs/release.config "$obj/.config"
kmake=(make -C "$src" "O=$obj" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- LOCALVERSION=)
"${kmake[@]}" olddefconfig
python3 - inputs/release.config "$obj/.config" <<'PY'
from pathlib import Path
import re, sys

def settings(path):
    result = {}
    for line in Path(path).read_text(encoding='ascii').splitlines():
        if m := re.fullmatch(r'(CONFIG_\w+)=(.*)', line):
            result[m[1]] = m[2]
        if m := re.fullmatch(r'# (CONFIG_\w+) is not set', line):
            result[m[1]] = 'n'
    return result

running, rebuilt = map(settings, sys.argv[1:])
metadata = {'CONFIG_CC_VERSION_TEXT', 'CONFIG_CC_VERSION_HAS_PATCH', 'CONFIG_GCC_VERSION',
            'CONFIG_AS_VERSION', 'CONFIG_LD_VERSION', 'CONFIG_TOOLS_SUPPORT_RELR'}
changes = {k: (running.get(k,'n'), rebuilt.get(k,'n')) for k in running.keys() | rebuilt.keys()
           if running.get(k,'n') != rebuilt.get(k,'n')}
assert changes.keys() <= metadata, f'Kernel ABI-affecting options differ: {changes}'
assert running['CONFIG_GCC_VERSION'][:4] == rebuilt['CONFIG_GCC_VERSION'][:4], 'Expected GCC 13.3'
PY
test "$("${kmake[@]}" -s kernelrelease)" = 7.3.8-darcy-bbrv3
"${kmake[@]}" -j "$(nproc)" modules_prepare
install -m 0644 inputs/release.symvers "$obj/Module.symvers"

package_module() {
    local ko=$1 dest=$2 expects_firmware=$3
    test "$(modinfo -F vermagic "$ko")" = '7.3.8-darcy-bbrv3 SMP preempt mod_unload aarch64'
    test "$(modinfo -F name "$ko")" = r8168
    test "$(modinfo -F license "$ko")" = GPL
    modinfo -F alias "$ko" | grep -i 'pci:v000010ECd00008168'
    aarch64-linux-gnu-readelf -h "$ko" | grep -E 'Machine:.*AArch64|Type:.*REL'
    aarch64-linux-gnu-readelf -p .modinfo "$ko" > "$work/module-metadata.txt"
    aarch64-linux-gnu-nm -u "$ko" > "$dest/imports.txt"
    python3 - inputs/release.symvers "$dest/imports.txt" "$expects_firmware" "$work/module-metadata.txt" <<'PY'
from pathlib import Path
import re, sys
exports = {line.split('\t')[1] for line in Path(sys.argv[1]).read_text().splitlines()}
imports = {words[1] for line in Path(sys.argv[2]).read_text().splitlines()
           if len(words := line.split()) == 2 and words[0] == 'U'}
assert imports and imports <= exports, f'Symbols absent from the published kernel: {sorted(imports-exports)}'
print(f'Validated {len(imports)} imports against the exact release image')
metadata = Path(sys.argv[4]).read_text(encoding='ascii')
tags = re.findall(r'^\s*\[[^\]\n]+\]\s+firmware=(\S+)\s*$', metadata, re.M)
if sys.argv[3] == 'y':
    assert 'release_firmware' in imports and any('request' in x and 'firmware' in x for x in imports), 'Firmware loader is absent'
    assert 'rtl_nic/rtl8168g-2.fw' in tags, f'Unexpected module firmware tags: {tags}'
    print('Verified the ELF .modinfo firmware tag: rtl_nic/rtl8168g-2.fw')
else:
    assert not tags, f'Embedded control unexpectedly declares firmware tags: {tags}'
PY
    install -m 0644 "$ko" "$dest/r8168.ko"
    modinfo "$ko" > "$dest/modinfo.txt"
    (cd "$dest" && sha256sum r8168.ko > SHA256SUMS.txt)
}

verify_vendor_flags() {
    local build_dir=$1 firmware_mode=$2 flag
    local build_command="$build_dir/.r8168_n.o.cmd"
    for flag in -DCONFIG_SOC_LAN -DCONFIG_R8168_NAPI -DCONFIG_R8168_VLAN -DENABLE_EEE; do
        grep -F -- "$flag" "$build_command" >/dev/null || { printf 'Missing compiler flag: %s\n' "$flag" >&2; return 1; }
    done
    if [[ "$firmware_mode" == y ]]; then
        grep -F -- '-DENABLE_USE_FIRMWARE_FILE' "$build_command" >/dev/null
    elif grep -F -- '-DENABLE_USE_FIRMWARE_FILE' "$build_command" >/dev/null; then
        printf 'The embedded build unexpectedly enabled the external firmware mode\n' >&2
        return 1
    fi
    return 0
}

"${kmake[@]}" -j "$(nproc)" "M=$driver" ENABLE_USE_FIRMWARE_FILE=n modules
verify_vendor_flags "$driver" n
package_module "$driver/r8168.ko" "$out" n

# A diagnostic control: same vendor source, using the firmware file already installed on Shield.
# This switches the vendor driver's firmware initialization path as well as its payload.
"${kmake[@]}" -j "$(nproc)" "M=$fw_driver" ENABLE_USE_FIRMWARE_FILE=y modules
verify_vendor_flags "$fw_driver" y
package_module "$fw_driver/r8168.ko" "$fw_out" y
