#!/usr/bin/env python3
"""
Apply Shield TV 2017 (darcy / P2894) Dual-Slot FAT32 CAC & Auto-Rollback modifications
cleanly onto LineageOS U-Boot after patches 0001..0003.
Every target block is verified by exact match before replacement.
"""
import os
import sys

def replace_exact(path, old, new):
    txt = open(path, "r", encoding="utf-8").read()
    cnt = txt.count(old)
    if cnt != 1:
        raise RuntimeError(f"{path}: expected 1 match for block, found {cnt}\n---TARGET---\n{old[:200]}")
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(txt.replace(old, new, 1))
    print(f"  -> patched {os.path.relpath(path, sys.argv[1])}")

def main():
    src = sys.argv[1]

    # 1. arch/arm/dts/tegra210-p2894.dts: enable internal eMMC (sdhci@700b0600, mmc0)
    dts = os.path.join(src, "arch/arm/dts/tegra210-p2894.dts")
    replace_exact(
        dts,
        '\taliases {\n\t\ti2c0 = "/i2c@7000d000";\n\t};',
        '\taliases {\n\t\ti2c0 = "/i2c@7000d000";\n\t\tmmc0 = "/sdhci@700b0600";\n\t};',
    )
    replace_exact(
        dts,
        '\ti2c@7000d000 {\n\t\tstatus = "okay";\n\t\tclock-frequency = <400000>;\n\t};',
        '\ti2c@7000d000 {\n\t\tstatus = "okay";\n\t\tclock-frequency = <400000>;\n\t};\n\n'
        '\tsdhci@700b0600 {\n\t\tstatus = "okay";\n\t\tbus-width = <8>;\n\t\tnon-removable;\n\t};',
    )

    # 2. board/nvidia/p2894/p2894.c: crash/watchdog auto-recover to stable slot + tag darcy.slot
    cfile = os.path.join(src, "board/nvidia/p2894/p2894.c")
    replace_exact(
        cfile,
        '\tif (payload && ramoops_layout(payload, &oops) &&\n'
        '\t    (!system_payload || dump_recorded(&oops) || watchdog_reset()) &&\n'
        '\t    report_last_log(&oops)) {\n'
        '\t\tsecs = env_get_ulong("darcy_log_secs", 10, 60);\n'
        '\t\tprintf("Rebooting into the bootloader menu (fastboot) in %lu s\\n",\n'
        '\t\t       secs);\n'
        '\t\tmdelay(secs * 1000);\n'
        '\t\treboot_to(true);\n'
        '\t}',
        '\tif (payload && ramoops_layout(payload, &oops) &&\n'
        '\t    (!system_payload || dump_recorded(&oops) || watchdog_reset()) &&\n'
        '\t    report_last_log(&oops)) {\n'
        '\t\tif (system_payload) {\n'
        '\t\t\tprintf("DARCY: crash/watchdog detected, auto-recovering via stable fallback in 2 s...\\n");\n'
        '\t\t\tenv_set("darcy_crashed", "1");\n'
        '\t\t\tmdelay(2000);\n'
        '\t\t} else {\n'
        '\t\t\tsecs = env_get_ulong("darcy_log_secs", 10, 60);\n'
        '\t\t\tprintf("Rebooting into the bootloader menu (fastboot) in %lu s\\n",\n'
        '\t\t\t       secs);\n'
        '\t\t\tmdelay(secs * 1000);\n'
        '\t\t\treboot_to(true);\n'
        '\t\t}\n'
        '\t} else if (system_payload && watchdog_reset()) {\n'
        '\t\tprintf("DARCY: watchdog reset detected (no ramoops), skipping trial slot...\\n");\n'
        '\t\tenv_set("darcy_crashed", "1");\n'
        '\t}',
    )
    replace_exact(
        cfile,
        'static int tag_bootargs(void *blob)\n'
        '{\n'
        '\tconst char *args;\n'
        '\tchar *tagged;\n'
        '\tint node, err;\n\n'
        '\tnode = fdt_find_or_add_subnode(blob, 0, "chosen");\n'
        '\tif (node < 0)\n'
        '\t\treturn node;\n\n'
        '\targs = fdt_getprop(blob, node, "bootargs", NULL);\n'
        '\ttagged = malloc((args ? strlen(args) + 1 : 0) + sizeof(LOG_TAG));\n'
        '\tif (!tagged)\n'
        '\t\treturn -FDT_ERR_NOSPACE;\n\n'
        '\tsprintf(tagged, "%s%s" LOG_TAG, args ? args : "", args ? " " : "");\n'
        '\terr = fdt_setprop_string(blob, node, "bootargs", tagged);\n'
        '\tfree(tagged);\n\n'
        '\treturn err;\n'
        '}',
        'static int tag_bootargs(void *blob)\n'
        '{\n'
        '\tconst char *args, *slot, *crashed;\n'
        '\tchar *tagged;\n'
        '\tint node, err;\n\n'
        '\tnode = fdt_find_or_add_subnode(blob, 0, "chosen");\n'
        '\tif (node < 0)\n'
        '\t\treturn node;\n\n'
        '\targs = fdt_getprop(blob, node, "bootargs", NULL);\n'
        '\tslot = env_get("darcy_boot_slot");\n'
        '\tif (!slot || !*slot)\n'
        '\t\tslot = "builtin";\n'
        '\tcrashed = env_get("darcy_crashed");\n'
        '\ttagged = malloc((args ? strlen(args) + 1 : 0) + sizeof(LOG_TAG) +\n'
        '\t\t\tstrlen(slot) + 48);\n'
        '\tif (!tagged)\n'
        '\t\treturn -FDT_ERR_NOSPACE;\n\n'
        '\tsprintf(tagged, "%s%s" LOG_TAG " darcy.slot=%s%s",\n'
        '\t\targs ? args : "", args ? " " : "", slot,\n'
        '\t\t(crashed && !strcmp(crashed, "1")) ? " darcy.crashed=1" : "");\n'
        '\terr = fdt_setprop_string(blob, node, "bootargs", tagged);\n'
        '\tfree(tagged);\n\n'
        '\treturn err;\n'
        '}',
    )

    # 3. board/nvidia/p2894/p2894.env: one-shot trial -> stable -> built-in LNX fallback
    envf = os.path.join(src, "board/nvidia/p2894/p2894.env")
    replace_exact(
        envf,
        'darcy_boot=\n'
        '\tif test -n "${cboot_fit_start}"; then\n'
        '\t\tsetenv fdt_high;\n'
        '\t\techo "Booting the FIT image at ${cboot_fit_start}";\n'
        '\t\tbootm ${cboot_fit_start};\n'
        '\tfi;\n'
        '\techo "Nothing to boot.";',
        '/* Clean 256 MiB DRAM window (0xa0000000..0xafffffff), clear of fb & ramoops */\n'
        'darcy_fit_addr=0xa0000000\n'
        'darcy_boot_slot=builtin\n\n'
        'darcy_boot=\n'
        '\tsetenv fdt_high;\n'
        '\tif mmc dev 0; then\n'
        '\t\tsetenv cac_part 14;\n'
        '\t\tpart number mmc 0 CAC cac_part;\n'
        '\t\tif test "${darcy_crashed}" != "1"; then\n'
        '\t\t\tif fatsize mmc 0:${cac_part} try.flag; then\n'
        '\t\t\t\techo "DARCY: trial boot requested on CAC part ${cac_part}";\n'
        '\t\t\t\tfatrm mmc 0:${cac_part} try.flag;\n'
        '\t\t\t\tif fatload mmc 0:${cac_part} ${darcy_fit_addr} slot-try.itb; then\n'
        '\t\t\t\t\tsetenv darcy_boot_slot try;\n'
        '\t\t\t\t\techo "DARCY: booting trial FIT from CAC:/slot-try.itb";\n'
        '\t\t\t\t\tbootm ${darcy_fit_addr};\n'
        '\t\t\t\t\techo "DARCY: trial FIT bootm failed, falling back to stable!";\n'
        '\t\t\t\tfi;\n'
        '\t\t\tfi;\n'
        '\t\telse\n'
        '\t\t\techo "DARCY: crash/watchdog recovery -> skipping trial slot";\n'
        '\t\t\tif fatsize mmc 0:${cac_part} try.flag; then\n'
        '\t\t\t\tfatrm mmc 0:${cac_part} try.flag;\n'
        '\t\t\tfi;\n'
        '\t\tfi;\n'
        '\t\tif fatload mmc 0:${cac_part} ${darcy_fit_addr} slot-stable.itb; then\n'
        '\t\t\tsetenv darcy_boot_slot stable;\n'
        '\t\t\techo "DARCY: booting stable FIT from CAC:/slot-stable.itb";\n'
        '\t\t\tbootm ${darcy_fit_addr};\n'
        '\t\t\techo "DARCY: stable FIT bootm failed, falling back to LNX built-in!";\n'
        '\t\tfi;\n'
        '\telse\n'
        '\t\techo "DARCY: mmc 0 unavailable, falling back to LNX built-in!";\n'
        '\tfi;\n'
        '\tif test -n "${cboot_fit_start}"; then\n'
        '\t\tsetenv darcy_boot_slot builtin;\n'
        '\t\techo "DARCY: booting LNX built-in fallback FIT at ${cboot_fit_start}";\n'
        '\t\tbootm ${cboot_fit_start};\n'
        '\tfi;\n'
        '\techo "Nothing to boot.";',
    )

    # 4. configs/p2894_defconfig: enable eMMC + FAT32 R/W + GPT part commands
    defcfg = os.path.join(src, "configs/p2894_defconfig")
    replace_exact(
        defcfg,
        '# CONFIG_CMD_MMC is not set',
        'CONFIG_CMD_MMC=y\nCONFIG_CMD_PART=y\nCONFIG_CMD_FAT=y',
    )
    replace_exact(
        defcfg,
        '# CONFIG_MMC_WRITE is not set\n# CONFIG_FAT_WRITE is not set',
        'CONFIG_MMC_SDHCI=y\nCONFIG_MMC_SDHCI_TEGRA=y\nCONFIG_MMC_WRITE=y\n'
        'CONFIG_FS_FAT=y\nCONFIG_FAT_WRITE=y\nCONFIG_EFI_PARTITION=y\nCONFIG_PARTITION_UUIDS=y',
    )

if __name__ == "__main__":
    main()
