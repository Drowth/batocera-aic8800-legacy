# batocera-aic8800-legacy

Builds the shenmintao/aic8800d80 `legacy-mcu1` kernel modules (AICSemi AIC8800D80, chip_mcu_id=1;
UGREEN AX900 and similar) against Batocera 44's x86_64 / x86_64_v3 kernel, Linux 7.2.8 with Batocera's
own config and patches.

Every push to `main` runs `.github/workflows/build.yml`, which runs `build/build-modules.sh` and publishes
the result as the workflow artifact `aic8800-legacy-batocera-44-modules` and on the `built` branch
(`modules/7.2.8/*.ko`, `SHA256SUMS`, `BUILD-INFO.txt`, `build.log`, `STATUS.txt`).

If `from-batocera/aic8800-kallsyms.txt` (a root copy of `/proc/kallsyms` from the Batocera box) is
committed, the build takes the exact symbol CRCs from it (about 10 minutes); otherwise it rebuilds vmlinux
to regenerate `Module.symvers` (30 to 90 minutes).

The modules are installed on Batocera with the scripts of the accompanying package
(`02-verify-modules.sh` checks vermagic and symbol CRCs against the running kernel before `03-install.sh`
writes anything).
