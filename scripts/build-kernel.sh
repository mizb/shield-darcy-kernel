#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KERNEL_VER="${1:-}"
if [[ ! "$KERNEL_VER" =~ ^[0-9]{1,4}\.[0-9]{1,4}(\.[0-9]{1,4})?$ ]]; then
  echo "Usage: $0 <kernel_version> (e.g. 7.3.8)" >&2
  exit 1
fi

# A rebuilt kernel must never re-use another image's /lib/modules directory.
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  BUILD_ID="gha${GITHUB_RUN_ID:?missing run ID}.${GITHUB_RUN_ATTEMPT:?missing run attempt}"
else
  BUILD_ID="local$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
fi
if [[ ! "$BUILD_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,27}$ ]]; then
  echo 'ERROR: invalid Darcy kernel build ID' >&2
  exit 1
fi

MAJOR="${KERNEL_VER%%.*}"
MINOR_REST="${KERNEL_VER#*.}"
MINOR="${MINOR_REST%%.*}"
SERIES="${MAJOR}.${MINOR}"

WORK="${WORK_DIR:-$ROOT/build/work}"
SRC="$WORK/linux-${KERNEL_VER}"
OUT="$WORK/linux-out"
STAGE="$WORK/stage"
DIST="${DIST_DIR:-$ROOT/dist}"

mkdir -p "$WORK" "$OUT" "$STAGE" "$DIST"

TARBALL="$WORK/linux-${KERNEL_VER}.tar.xz"
TAR_URL="https://cdn.kernel.org/pub/linux/kernel/v${MAJOR}.x/linux-${KERNEL_VER}.tar.xz"
if [[ ! -f "$TARBALL" ]]; then
  echo "[1/7] Downloading Linux ${KERNEL_VER} from kernel.org..."
  curl -fsSL -o "$TARBALL" "$TAR_URL"
fi

rm -rf "$SRC" "$OUT" "$STAGE"
mkdir -p "$OUT" "$STAGE"
echo "[2/7] Extracting Linux ${KERNEL_VER}..."
tar -xf "$TARBALL" -C "$WORK"

echo "[3/7] Fetching & applying BBRv3 patch (series ${SERIES})..."
BBR_PATCH="$WORK/bbrv3-linux-${SERIES}.patch"
BBR_URL="https://raw.githubusercontent.com/byJoey/Actions-bbr-v3/main/patches/bbrv3-linux-${SERIES}.patch"
if ! curl -fsSL -o "$BBR_PATCH" "$BBR_URL"; then
  echo "No exact BBRv3 patch for ${SERIES}; querying latest available from byJoey/Actions-bbr-v3..."
  LATEST_PATCH_URL=$(curl -fsSL https://api.github.com/repos/byJoey/Actions-bbr-v3/contents/patches \
    | python3 -c 'import sys,json,re; items=[x for x in json.load(sys.stdin) if re.match(r"bbrv3-linux-\d+\.\d+\.patch$", x["name"])]; items.sort(key=lambda x:[int(n) for n in re.findall(r"\d+", x["name"])]); print(items[-1]["download_url"])')
  curl -fsSL -o "$BBR_PATCH" "$LATEST_PATCH_URL"
fi

pushd "$SRC" >/dev/null
if patch -p1 --forward --dry-run < "$BBR_PATCH" >/dev/null 2>&1; then
  patch -p1 --forward < "$BBR_PATCH"
elif patch -p1 --forward --fuzz=3 --dry-run < "$BBR_PATCH" >/dev/null 2>&1; then
  echo "  -> BBRv3 applied cleanly with fuzz<=3"
  patch -p1 --forward --fuzz=3 < "$BBR_PATCH"
else
  echo "ERROR: BBRv3 patch does not apply cleanly to Linux ${KERNEL_VER}; refusing to publish broken build!" >&2
  exit 2
fi
grep -q '^#define BBR_VERSION[[:space:]]*3' net/ipv4/tcp_bbr.c || { echo "ERROR: BBR_VERSION 3 missing after patch!" >&2; exit 2; }
echo "  -> Verified BBR_VERSION=3 in net/ipv4/tcp_bbr.c"

echo "[4/7] Applying Shield TV (darcy) hardware patches..."
# Core hardware patches (thermal throttle, 2014.5MHz DFLL clock, Tegra210 EMC refresh)
REQUIRED_PATCHES="0002-thermal-drivers-tegra-soctherm-throttle-at-the-hot-trip.patch 0003-clk-tegra-dfll-stop-cpu-speedo-2-at-2014.5-mhz-for-the-shield-tv.patch 0007-memory-tegra210-emc-apply-the-requested-refresh-rate.patch"
for p in "$ROOT"/patches/linux/*.patch; do
  bn="$(basename "$p")"
  if patch -p1 --forward --dry-run < "$p" >/dev/null 2>&1; then
    echo "  -> applying $bn"
    patch -p1 --forward < "$p"
  elif patch -p1 --reverse --dry-run < "$p" >/dev/null 2>&1; then
    echo "  -> already merged upstream: $bn"
  elif patch -p1 --forward --fuzz=3 --dry-run < "$p" >/dev/null 2>&1; then
    echo "  -> applying $bn (fuzz<=3)"
    patch -p1 --forward --fuzz=3 < "$p"
  else
    if echo "$REQUIRED_PATCHES" | grep -qw "$bn"; then
      echo "ERROR: required darcy hardware patch failed: $bn" >&2
      exit 3
    else
      echo "  -> skipping optional headless-unused GPU patch: $bn"
    fi
  fi
done
popd >/dev/null

echo "[5/7] Configuring & compiling Tegra210 ARM64 kernel + modules (Clang ThinLTO)..."
clang --version | head -n 1
ld.lld --version | head -n 1
KMAKE=(make -C "$SRC" "O=$OUT" ARCH=arm64 LLVM=1 LLVM_IAS=1 LOCALVERSION=)

"${KMAKE[@]}" -s defconfig
{
  grep -oE '^config ARCH_[A-Z0-9_]+' "$SRC/arch/arm64/Kconfig.platforms" |
    awk '$2 != "ARCH_TEGRA" { print "# CONFIG_" $2 " is not set" }'
  cat "$ROOT/kernel/darcy.config"
  cat "$ROOT/kernel/shield-gateway.config"
} > "$OUT/darcy.fragment"

"$SRC/scripts/kconfig/merge_config.sh" -m -O "$OUT" "$OUT/.config" "$OUT/darcy.fragment" >/dev/null
"$SRC/scripts/config" --file "$OUT/.config" --set-str LOCALVERSION "-darcy-bbrv3-${BUILD_ID}" --disable LOCALVERSION_AUTO
"${KMAKE[@]}" -s olddefconfig

for req in CONFIG_ARCH_TEGRA_210_SOC CONFIG_R8169 CONFIG_TEGRA_WATCHDOG CONFIG_TCP_CONG_BBR CONFIG_DEFAULT_BBR CONFIG_NET_SCH_FQ CONFIG_VFAT_FS CONFIG_TUN CONFIG_IP_ADVANCED_ROUTER CONFIG_IKCONFIG_PROC CONFIG_DEBUG_INFO_NONE CONFIG_PREEMPT_LAZY CONFIG_LTO_CLANG_THIN CONFIG_LRU_GEN CONFIG_LRU_GEN_ENABLED CONFIG_NF_TABLES CONFIG_NF_CONNTRACK CONFIG_NFT_CT CONFIG_NFT_TPROXY CONFIG_NF_NAT CONFIG_NFT_NAT CONFIG_NFT_MASQ CONFIG_NFT_REJECT CONFIG_TRANSPARENT_HUGEPAGE_MADVISE CONFIG_ARM64_VA_BITS_48 CONFIG_ARM64_PA_BITS_48 CONFIG_BPF_JIT_ALWAYS_ON CONFIG_PCIEASPM_PERFORMANCE CONFIG_CPU_FREQ_STAT CONFIG_SCHED_AUTOGROUP CONFIG_DRM_SIMPLEDRM CONFIG_USB_HID CONFIG_USB_XHCI_TEGRA; do
  grep -qx "${req}=y" "$OUT/.config" || { echo "ERROR: ${req}=y missing in final .config!" >&2; exit 4; }
done
for kv in CONFIG_NR_CPUS=4 CONFIG_PGTABLE_LEVELS=4; do
  grep -qx "${kv}" "$OUT/.config" || { echo "ERROR: ${kv} missing in final .config!" >&2; exit 4; }
done
LEAKED=$(grep -E '^CONFIG_(AUDIT|AUDITSYSCALL|IP_NF_IPTABLES|IP6_NF_IPTABLES|SLUB_DEBUG|DEBUG_MEMORY_INIT|HIBERNATION|NFS_FS|ACPI|NUMA|ARM64_PTR_AUTH_KERNEL|ARM64_BTI_KERNEL|ARM64_ERRATUM_843419|ARM64_LPA2|UNMAP_KERNEL_AT_EL0|MITIGATE_SPECTRE_BRANCH_HISTORY|RANDOMIZE_BASE|RANDOMIZE_KSTACK_OFFSET|WQ_POWER_EFFICIENT_DEFAULT|SCHED_SMT|SCHED_CLUSTER|KALLSYMS_ALL|MEMORY_HOTPLUG|KSM)=[ym]$' "$OUT/.config" || true)
if [[ -n "$LEAKED" ]]; then
  echo "ERROR: disabled gateway-diet options leaked back into final .config:" >&2
  echo "$LEAKED" >&2
  exit 4
fi
for req_m in CONFIG_SENSORS_PWM_FAN CONFIG_SENSORS_INA3221 CONFIG_ZRAM CONFIG_TEGRA_SOCTHERM CONFIG_PWM_TEGRA CONFIG_TEGRA210_EMC CONFIG_SCSI CONFIG_BLK_DEV_SD CONFIG_USB_STORAGE CONFIG_EXFAT_FS; do
  grep -Eq "^${req_m}=[ym]$" "$OUT/.config" || { echo "ERROR: ${req_m} missing in final .config!" >&2; exit 4; }
done
echo "  -> Active CONFIG_* symbols: $(grep -c '^CONFIG_' "$OUT/.config")"

"${KMAKE[@]}" -s -j"$(nproc)" KCFLAGS="-mtune=cortex-a57" Image.gz modules
KREL="$("${KMAKE[@]}" -s kernelrelease)"
if [[ "$KREL" != *"-darcy-bbrv3-${BUILD_ID}" ]] || (( ${#KREL} > 64 )); then
  echo "ERROR: kernelrelease did not retain the unique build suffix: ${KREL}" >&2
  exit 4
fi
echo "  -> Built kernelrelease: ${KREL}"

echo "[6/7] Compiling darcy-system.dtb, firmware-only initramfs, and FIT image..."
cpp -nostdinc -undef -x assembler-with-cpp -D__DTS__ \
  -I "$SRC/arch/arm64/boot/dts" -I "$SRC/include" -I "$ROOT/kernel/dts" \
  -o "$STAGE/darcy-system.dts.pre" "$ROOT/kernel/dts/darcy-system.dts"
dtc -q -I dts -O dtb -o "$STAGE/darcy.dtb" "$STAGE/darcy-system.dts.pre"

# Fetch pinned open-source firmware blobs (XUSB host + RTL8168g Ethernet PHY) with mirror fallback
FW_COMMIT="2627913c0f298b6b2f4206e3bdabec5ed90c9a52"
FW_DIR="$WORK/firmware"
mkdir -p "$FW_DIR/nvidia/tegra210" "$FW_DIR/rtl_nic"
fetch_fw() {
  local rel="$1" dst="$2"
  curl -fsSL --connect-timeout 15 --max-time 45 -o "$dst" \
    "https://gitlab.com/kernel-firmware/linux-firmware/-/raw/${FW_COMMIT}/${rel}" || \
  curl -fsSL --connect-timeout 15 --max-time 45 -o "$dst" \
    "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/${rel}?id=${FW_COMMIT}"
}
fetch_fw "nvidia/tegra210/xusb.bin" "$FW_DIR/nvidia/tegra210/xusb.bin"
fetch_fw "rtl_nic/rtl8168g-2.fw" "$FW_DIR/rtl_nic/rtl8168g-2.fw"
echo "941873a6a70993b5c40a608cedc4608c281458c11949092d4bce125b96a92025  $FW_DIR/nvidia/tegra210/xusb.bin" | sha256sum -c -
echo "f878ec719f78e0b104bc73362a9862611858bec893f58a1b3b289a0a57d71d25  $FW_DIR/rtl_nic/rtl8168g-2.fw" | sha256sum -c -

gcc -O2 -o "$STAGE/gen_init_cpio" "$SRC/usr/gen_init_cpio.c"
cat > "$STAGE/initramfs.list" <<EOF
dir /dev 0755 0 0
nod /dev/console 0600 0 0 c 5 1
dir /proc 0755 0 0
dir /sys 0755 0 0
dir /lib 0755 0 0
dir /lib/firmware 0755 0 0
dir /lib/firmware/nvidia 0755 0 0
dir /lib/firmware/nvidia/tegra210 0755 0 0
dir /lib/firmware/rtl_nic 0755 0 0
file /lib/firmware/nvidia/tegra210/xusb.bin $FW_DIR/nvidia/tegra210/xusb.bin 0644 0 0
file /lib/firmware/rtl_nic/rtl8168g-2.fw $FW_DIR/rtl_nic/rtl8168g-2.fw 0644 0 0
EOF
"$STAGE/gen_init_cpio" -t 0 "$STAGE/initramfs.list" | gzip -9 -n > "$STAGE/initramfs.cpio.gz"

cp "$OUT/arch/arm64/boot/Image.gz" "$STAGE/Image.gz"
cp "$ROOT/kernel/darcy.its" "$STAGE/darcy.its"
FIT_NAME="darcy-kernel-${KREL}.itb"
(cd "$STAGE" && mkimage -q -f darcy.its "$DIST/$FIT_NAME")

FIT_SIZE=$(stat -c %s "$DIST/$FIT_NAME")
if (( FIT_SIZE > 24000000 )); then
  echo "ERROR: FIT size $FIT_SIZE exceeds safe 24MB limit!" >&2
  exit 5
fi

echo "[7/7] Packaging stripped kernel modules & release metadata..."
MOD_STAGE="$STAGE/modroot"
mkdir -p "$MOD_STAGE"
"${KMAKE[@]}" -s INSTALL_MOD_PATH="$MOD_STAGE" INSTALL_MOD_STRIP=1 modules_install
rm -f "$MOD_STAGE/lib/modules/${KREL}/build" "$MOD_STAGE/lib/modules/${KREL}/source"
MOD_NAME="modules-${KREL}.tar.gz"
tar -C "$MOD_STAGE/lib/modules" -czf "$DIST/$MOD_NAME" "${KREL}"

FIT_SHA=$(sha256sum "$DIST/$FIT_NAME" | awk '{print $1}')
MOD_SHA=$(sha256sum "$DIST/$MOD_NAME" | awk '{print $1}')
cat > "$DIST/release-meta.json" <<EOF
{
  "kernel_version": "${KERNEL_VER}",
  "kernel_release": "${KREL}",
  "bbr_version": 3,
  "bbr_cong_name": "bbr",
  "fit_file": "${FIT_NAME}",
  "fit_size": ${FIT_SIZE},
  "fit_sha256": "${FIT_SHA}",
  "modules_file": "${MOD_NAME}",
  "modules_sha256": "${MOD_SHA}",
  "built_at_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
(cd "$DIST" && sha256sum "$FIT_NAME" "$MOD_NAME" release-meta.json > SHA256SUMS.txt)
ls -lh "$DIST"
cat "$DIST/release-meta.json"
