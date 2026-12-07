# Shield TV 2017 (`darcy`) Dual-Slot Kernel & U-Boot CI

Automated GitHub Actions build pipeline for **NVIDIA SHIELD TV 2017 (P2894 / `darcy`)** running headless Debian 13 ARM64:

- **Dual-Slot Brick-Proof U-Boot (`build-uboot.yml`)**: Upgrades LineageOS `p2894` U-Boot `2025.07` with internal eMMC (`sdhci@700b0600`) + FAT32 `CAC` (`mmc 0:14`) support, one-shot trial boot (`try.flag` removed before `bootm`), 150s Tegra hardware watchdog auto-rollback directly into `slot-stable.itb`, and Tier-3 fallback to the embedded `LNX` FIT payload.
- **Automated Mainline Kernel + BBRv3 (`build-kernel.yml`)**: Daily checks `kernel.org` latest `stable`, applies `BBRv3` (`BBR_VERSION=3`) + `darcy` hardware patches, builds `darcy-kernel-<ver>-darcy-bbrv3.itb` + stripped `modules-<ver>-darcy-bbrv3.tar.gz`, and publishes verified SHA256 Releases.
