#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UBOOT_REPO="https://github.com/LineageOS/android_hardware_nvidia_u-boot.git"
UBOOT_COMMIT="0b3cd412eadc0c7ec321eb410d8701fa19854839"
WORK="${WORK_DIR:-$ROOT/build/work}"
SRC="$WORK/u-boot-src"
OUT="$WORK/u-boot-out"
DIST="${DIST_DIR:-$ROOT/dist}"

mkdir -p "$WORK" "$OUT" "$DIST"

if [[ ! -d "$SRC/.git" ]]; then
  echo "[1/5] Fetching LineageOS Tegra U-Boot @ $UBOOT_COMMIT..."
  git init -q "$SRC"
  git -C "$SRC" remote add origin "$UBOOT_REPO"
  git -C "$SRC" fetch --depth 1 origin "$UBOOT_COMMIT"
fi

echo "[2/5] Resetting U-Boot tree & applying darcy dual-slot patches..."
git -C "$SRC" -c advice.detachedHead=false checkout -q -f "$UBOOT_COMMIT"
git -C "$SRC" clean -q -fd
for p in "$ROOT"/patches/u-boot/*.patch; do
  echo "  -> applying $(basename "$p")"
  git -C "$SRC" apply --whitespace=nowarn "$p"
done
python3 "$ROOT/scripts/apply-uboot-dualslot.py" "$SRC"
git -C "$SRC" --no-pager diff --stat

echo "[3/5] Building p2894 dual-slot U-Boot..."
CROSS="${CROSS_COMPILE:-aarch64-linux-gnu-}"
if [[ "$(uname -m)" == "aarch64" ]]; then
  CROSS=""
fi
MAKE_ARGS=(-C "$SRC" "O=$OUT")
[[ -n "$CROSS" ]] && MAKE_ARGS+=("CROSS_COMPILE=$CROSS")

make "${MAKE_ARGS[@]}" -s p2894_defconfig
make "${MAKE_ARGS[@]}" -s -j"$(nproc)" u-boot-dtb.bin
make "${MAKE_ARGS[@]}" -s u-boot-initial-env

echo "[4/5] Verifying Shield TV safety & dual-slot invariants..."
grep -qx 'bootcmd=run darcy_boot' "$OUT/u-boot-initial-env" || { echo "FAIL: bootcmd"; exit 1; }
for req in CONFIG_ENV_IS_NOWHERE CONFIG_HUSH_PARSER CONFIG_FIT CONFIG_CMD_MMC CONFIG_MMC_SDHCI_TEGRA CONFIG_MMC_WRITE CONFIG_CMD_FAT CONFIG_FS_FAT CONFIG_FAT_WRITE CONFIG_EFI_PARTITION CONFIG_CMD_PART; do
  grep -qx "${req}=y" "$OUT/.config" || { echo "FAIL: missing ${req}=y"; exit 1; }
done
for forbid in CONFIG_TEGRA_GPU CONFIG_NET CONFIG_EFI_LOADER CONFIG_CMD_SAVEENV CONFIG_CMD_SF; do
  if grep -qx "${forbid}=y" "$OUT/.config"; then
    echo "FAIL: forbidden ${forbid}=y is enabled"; exit 1
  fi
done
[[ "$(fdtget "$OUT/arch/arm/dts/tegra210-p2894.dtb" /framebuffer status)" == "disabled" ]] || { echo "FAIL: framebuffer not disabled"; exit 1; }
[[ "$(fdtget "$OUT/arch/arm/dts/tegra210-p2894.dtb" /sdhci@700b0600 status)" == "okay" ]] || { echo "FAIL: eMMC sdhci@700b0600 not okay"; exit 1; }

for sym in "fatrm" "fatsize" "fatload" "slot-try.itb" "slot-stable.itb" "darcy.slot=" "0xa0000000"; do
  grep -a -q "$sym" "$OUT/u-boot-dtb.bin" || { echo "FAIL: missing symbol '$sym' in u-boot-dtb.bin"; exit 1; }
done

echo "[5/5] Packaging gzipped U-Boot artifact..."
cp "$OUT/u-boot-dtb.bin" "$DIST/u-boot-p2894-dualslot.bin"
gzip -9 -n -c "$OUT/u-boot-dtb.bin" > "$DIST/u-boot-p2894-dualslot.bin.gz"
cp "$ROOT/scripts/make-bootimg.py" "$DIST/make-bootimg.py"
cp "$OUT/u-boot-initial-env" "$DIST/u-boot-initial-env.txt"
(cd "$DIST" && sha256sum u-boot-p2894-dualslot.bin u-boot-p2894-dualslot.bin.gz make-bootimg.py > SHA256SUMS.txt)
ls -lh "$DIST"
cat "$DIST/SHA256SUMS.txt"
