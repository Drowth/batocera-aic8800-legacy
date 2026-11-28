#!/bin/bash
# build-modules.sh - build the shenmintao/aic8800d80 "legacy-mcu1" kernel modules (aic_load_fw,
# aic8800_fdrv, aic_zlp_quirk) for Batocera 44 x86_64 / x86_64_v3 against the exact kernel Batocera 44
# ships: Linux 7.2.8 with Batocera's own x86 config, config fragment and patches (tag batocera-44).
#
# Symbol versions: Batocera's kernel has CONFIG_MODVERSIONS=y, so the modules must carry the CRCs of
# every kernel symbol they import or their compatibility cannot be verified before loading.
#   SYMVERS_MODE=file SYMVERS_FILE=<file>   exact CRCs read from the Batocera box: <file> is the Module.symvers
#                                           that scripts/01-diagnose.sh writes (from-batocera/aic8800-symvers.txt,
#                                           built from the live export table and the stock modules).  Fast and
#                                           exact.  Default when SYMVERS_FILE is set.
#   SYMVERS_MODE=vmlinux                    build vmlinux from the same source and config to regenerate the
#                                           exported symbol versions (vmlinux.symvers, about 25 minutes on a
#                                           4-core runner).  Default without SYMVERS_FILE.
#   SYMVERS_MODE=none                       compile test only; kernel-symbol CRCs are left out, so the
#                                           result is NOT for installation.
#
# Run on any x86_64 Linux (Debian/Ubuntu package names below; see Dockerfile and github-workflow.yml).
# Output: ../modules/<kernel release>/*.ko plus SHA256SUMS and BUILD-INFO.txt.
# Overrides (env): KVER BATO_REF LEGACY_SHA LEGACY_SRC (local source tree instead of the download)
#                  WORK OUT JOBS SYMVERS_MODE SYMVERS_FILE
set -euo pipefail
KVER=${KVER:-7.2.8}
BATO_REF=${BATO_REF:-batocera-44}
LEGACY_REPO=${LEGACY_REPO:-shenmintao/aic8800d80}
LEGACY_SHA=${LEGACY_SHA:-3e9b91be1da35cb4d11556288b44c1b4d04f0670}   # legacy-mcu1 head, 2026-11-24
LEGACY_FMAC_SHA256=1ec680c2b63dcaa0e5d33c5fb6d1857d030f8145c05c385e243760388a61a0da   # 327,037-byte SDK V3 FMAC
HERE="$(cd "$(dirname "$0")" && pwd)"
PKG="$(cd "$HERE/.." && pwd)"
WORK=${WORK:-"$HERE/work"}
OUT=${OUT:-"$PKG/modules"}
JOBS=${JOBS:-$(nproc)}
SYMVERS_FILE=${SYMVERS_FILE:-}
if [ -z "${SYMVERS_MODE:-}" ]; then
	if [ -n "$SYMVERS_FILE" ]; then SYMVERS_MODE=file; else SYMVERS_MODE=vmlinux; fi
fi
RAW="https://raw.githubusercontent.com/batocera-linux/batocera.linux/$BATO_REF"
API="https://api.github.com/repos/batocera-linux/batocera.linux/contents"

MISSING=0
for t in gcc make bc flex bison perl python3 curl xz tar patch openssl sha256sum cpio; do
	command -v "$t" >/dev/null 2>&1 || { echo "missing tool: $t"; MISSING=1; }
done
echo '#include <gelf.h>' | gcc -E - >/dev/null 2>&1 || { echo "missing libelf-dev (gelf.h)"; MISSING=1; }
echo '#include <openssl/bio.h>' | gcc -E - >/dev/null 2>&1 || { echo "missing libssl-dev (openssl/bio.h)"; MISSING=1; }
if [ "$MISSING" = 1 ]; then
	echo "Debian/Ubuntu: sudo apt-get install -y build-essential bc flex bison libssl-dev libelf-dev xz-utils curl patch python3 kmod cpio"
	exit 1
fi
case "$SYMVERS_MODE" in file|vmlinux|none) ;; *) echo "SYMVERS_MODE must be file, vmlinux or none"; exit 1 ;; esac
if [ "$SYMVERS_MODE" = file ] && [ ! -s "$SYMVERS_FILE" ]; then echo "SYMVERS_FILE not found: $SYMVERS_FILE"; exit 1; fi

mkdir -p "$WORK" "$OUT"
cd "$WORK"

echo "== 1. kernel source linux-$KVER"
TARBALL="linux-$KVER.tar.xz"
KURL="https://cdn.kernel.org/pub/linux/kernel/v${KVER%%.*}.x"
[ -f "$TARBALL" ] || curl -fL -o "$TARBALL" "$KURL/$TARBALL"
curl -fsSL -o sha256sums.asc "$KURL/sha256sums.asc"
grep " $TARBALL\$" sha256sums.asc | sha256sum -c -
[ -d "linux-$KVER" ] || tar -xf "$TARBALL"
KDIR="$WORK/linux-$KVER"

echo "== 2. Batocera x86 kernel patches ($BATO_REF)"
mkdir -p bato/patches bato/cfg
if [ ! -f bato/patches/.done ]; then
	curl -fsSL "$API/board/batocera/x86/linux_patches?ref=$BATO_REF" \
		| python3 -c 'import json,sys; [print(e["name"], e["download_url"]) for e in json.load(sys.stdin) if e["type"]=="file"]' \
		> bato/patches/list.txt
	while read -r name url; do
		case "$name" in *.patch) curl -fsSL -o "bato/patches/$name" "$url" ;; esac
	done < bato/patches/list.txt
	cd "$KDIR"
	for p in "$WORK"/bato/patches/*.patch; do        # alphabetical, like Buildroot's apply-patches.sh
		echo "   applying $(basename "$p")"
		patch -p1 -E --no-backup-if-mismatch -g0 -s -N < "$p" || { echo "FAILED: $(basename "$p")"; exit 1; }
	done
	cd "$WORK"
	touch bato/patches/.done
fi

echo "== 3. kernel config: Batocera defconfig + fragment, then olddefconfig (as Buildroot does)"
curl -fsSL -o bato/cfg/linux_x86_64-defconfig.config "$RAW/board/batocera/x86/linux_x86_64-defconfig.config"
curl -fsSL -o bato/cfg/linux-defconfig-fragment.config "$RAW/board/batocera/linux-defconfig-fragment.config"
cd "$KDIR"
if [ ! -f .config ]; then
	KCONFIG_CONFIG=.config scripts/kconfig/merge_config.sh -m \
		"$WORK/bato/cfg/linux_x86_64-defconfig.config" "$WORK/bato/cfg/linux-defconfig-fragment.config" >/dev/null
	make olddefconfig
fi
grep -E '^CONFIG_(LOCALVERSION|MODVERSIONS|MODULE_SIG|MODULE_SIG_FORCE|PREEMPT_BUILD|SMP|MODULE_COMPRESS_NONE|EXTENDED_MODVERSIONS|BASIC_MODVERSIONS)=' .config || true
make -j"$JOBS" modules_prepare
UTS=$(sed -n 's/.*UTS_RELEASE "\(.*\)"/\1/p' include/generated/utsrelease.h)
echo "   kernel release: $UTS"

echo "== 3b. symbol versions ($SYMVERS_MODE)"
MODPOST_WARN=""
case "$SYMVERS_MODE" in
	file)
		# Module.symvers format: 0x<crc>\t<symbol>\t<module>\t<EXPORT_SYMBOL...>\t<namespace>
		grep -E '^0x[0-9a-fA-F]{8}[[:space:]]' "$SYMVERS_FILE" | sed 's/\r$//' > Module.symvers
		n=$(wc -l < Module.symvers)
		echo "   $n exported symbol versions taken from $SYMVERS_FILE"
		[ "$n" -ge 1000 ] || { echo "too few entries: is this the aic8800-symvers.txt written by 01-diagnose.sh?"; exit 1; }
		grep -q $'\tmodule_layout\t' Module.symvers || { echo "module_layout CRC missing from $SYMVERS_FILE"; exit 1; }
		;;
	vmlinux)
		echo "   building vmlinux to regenerate the exported symbol versions (long)"
		make -j"$JOBS" vmlinux
		# since Linux 5.x "make vmlinux" writes vmlinux.symvers (the CRCs of everything the kernel image
		# exports); Module.symvers is only assembled by the modules target.  External module builds read
		# $(objtree)/Module.symvers, so provide it from vmlinux.symvers.
		if [ ! -s Module.symvers ] && [ -s vmlinux.symvers ]; then cp vmlinux.symvers Module.symvers; fi
		[ -s Module.symvers ] || { echo "neither Module.symvers nor vmlinux.symvers was produced"; exit 1; }
		grep -q $'\tmodule_layout\t' Module.symvers || { echo "module_layout CRC missing from the symbol versions"; exit 1; }
		echo "   $(wc -l < Module.symvers) symbol versions"
		;;
	none)
		: > Module.symvers
		MODPOST_WARN="KBUILD_MODPOST_WARN=1"
		echo "   WARNING: compile test only; kernel-symbol CRCs will be absent from the modules"
		;;
esac

echo "== 4. driver source: $LEGACY_REPO @ $LEGACY_SHA (legacy-mcu1)"
cd "$WORK"
if [ -n "${LEGACY_SRC:-}" ]; then
	SRC="$LEGACY_SRC"
	echo "   using local source tree $SRC"
else
	SRC="$WORK/aic8800d80-$LEGACY_SHA"
	if [ ! -d "$SRC" ]; then
		curl -fL -o "legacy-$LEGACY_SHA.tar.gz" "https://github.com/$LEGACY_REPO/archive/$LEGACY_SHA.tar.gz"
		tar -xzf "legacy-$LEGACY_SHA.tar.gz"
	fi
fi
[ -f "$SRC/drivers/aic8800/Makefile" ] || { echo "not a shenmintao/aic8800d80 tree: $SRC"; exit 1; }
find "$SRC/drivers" -type f \( -name '*.c' -o -name '*.h' \) -exec sed -i 's/\r$//' {} +
echo "   checking the matched SDK V3 firmware is in this tree"
echo "$LEGACY_FMAC_SHA256  $SRC/fw/aic8800D80/fmacfw_8800d80_u02.bin" | sha256sum -c - || { echo "this is not the legacy-mcu1 firmware set"; exit 1; }
grep -q 'AIC8800D80 legacy: using Radxa SDK V3 loader profile' "$SRC/drivers/aic8800/aic_load_fw/aic_compat_8800d80.c" || { echo "loader lacks the legacy MCU1 profile"; exit 1; }
grep -q 'USB_PRODUCT_ID_AIC8800D80_UGREEN' "$SRC/drivers/aic8800/aic8800_fdrv/aicwf_usb.c" || { echo "fdrv lacks the UGREEN 368b:8d88 id"; exit 1; }

echo "== 5. build the three modules"
make -C "$KDIR" M="$SRC/drivers/aic8800" ARCH=x86_64 WERROR=0 KVER="$UTS" $MODPOST_WARN -j"$JOBS" modules

echo "== 6. collect"
DEST="$OUT/$UTS"
mkdir -p "$DEST"
cp -f "$SRC/drivers/aic8800/aic_load_fw/aic_load_fw.ko" "$SRC/drivers/aic8800/aic8800_fdrv/aic8800_fdrv.ko" \
      "$SRC/drivers/aic8800/aic_zlp_quirk/aic_zlp_quirk.ko" "$DEST/"
{
	echo "kernel release: $UTS"
	echo "kernel source: linux-$KVER.tar.xz (kernel.org), Batocera patches/config from $BATO_REF"
	echo "config sha256: $(sha256sum "$KDIR/.config" | cut -c1-64)"
	echo "driver: $LEGACY_REPO @ $LEGACY_SHA (legacy-mcu1)${LEGACY_SRC:+ from local tree $LEGACY_SRC}"
	echo "symbol versions: $SYMVERS_MODE${SYMVERS_FILE:+ ($SYMVERS_FILE)}"
	echo "compiler: $(gcc --version | head -1)"
	echo "built: $(date -u +%FT%TZ)"
} > "$DEST/BUILD-INFO.txt"
for k in "$DEST"/*.ko; do
	printf '   %s  %s bytes  vermagic=%s\n' "$(basename "$k")" "$(stat -c %s "$k")" "$(modinfo -F vermagic "$k" 2>/dev/null || echo '?')"
done
echo "   module_layout version carried by aic8800_fdrv.ko: $(modprobe --dump-modversions "$DEST/aic8800_fdrv.ko" 2>/dev/null | grep -w module_layout || echo 'NONE (SYMVERS_MODE=none?)')"
echo "   368b:8d88 alias present: $(modinfo -F alias "$DEST/aic8800_fdrv.ko" 2>/dev/null | grep -ci 'v368Bp8D88')"
( cd "$DEST" && sha256sum *.ko > SHA256SUMS && cat SHA256SUMS )
cat "$DEST/BUILD-INFO.txt"
echo "done: $DEST  ->  copy the whole package (with modules/$UTS) to the Batocera USB stick and run scripts/03-install.sh"
