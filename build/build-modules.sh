#!/bin/bash
# build-modules.sh - build the shenmintao/aic8800d80 "legacy-mcu1" kernel modules (aic_load_fw,
# aic8800_fdrv, aic_zlp_quirk) for Batocera 44 x86_64 / x86_64_v3 against the exact kernel Batocera 44
# ships: Linux 7.2.8 with Batocera's own x86 config, config fragment and patches (tag batocera-44),
# compiled with the same compiler generation (gcc 14).
#
# Why the compiler matters: Batocera built 7.2.8 with gcc 14.3.  Since Linux 6.x the headers gate the
# __counted_by attribute on CONFIG_CC_HAS_COUNTED_BY, which only gcc >= 15 satisfies, and genksyms folds
# attribute text into the symbol CRCs (CONFIG_MODVERSIONS).  A gcc 15 build therefore produces different
# CRCs for every networking/cfg80211 symbol and the modules are rightly refused.  KCC selects the compiler
# (default: gcc-14, then gcc-13, else gcc with a warning).
#
# Symbol versions:
#   SYMVERS_MODE=vmlinux (default)          build vmlinux from the same source/config/compiler; its
#                                           vmlinux.symvers provides the CRCs for the module build.
#   REF_SYMVERS=<file>                      the real kernel's export table (from-batocera/aic8800-symvers.txt,
#                                           extracted from the Batocera kernel image).  When given, the rebuilt
#                                           vmlinux.symvers must be IDENTICAL to it (all symbols, all CRCs) or
#                                           the build stops: that proves the headers reproduce the kernel.
#                                           Never used as input to modpost; it is a check only.
#   SYMVERS_MODE=file SYMVERS_FILE=<file>   use a Module.symvers from elsewhere for modpost.  Diagnostic
#                                           only: it makes modules carry CRCs without proving the headers match.
#   SYMVERS_MODE=none                       compile test only; no kernel CRCs; never install.
#   ALLOW_SYMVERS_DIFF=1                    continue after a failed REF_SYMVERS comparison (diagnostic build).
#
# Output: ../modules/<kernel release>/*.ko, SHA256SUMS, BUILD-INFO.txt, build-artifacts/{kernel.config,
# vmlinux.symvers,symvers-compare.txt}.  Overrides (env): KVER BATO_REF LEGACY_SHA LEGACY_SRC WORK OUT JOBS KCC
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
SYMVERS_MODE=${SYMVERS_MODE:-vmlinux}
SYMVERS_FILE=${SYMVERS_FILE:-}
REF_SYMVERS=${REF_SYMVERS:-}
ALLOW_SYMVERS_DIFF=${ALLOW_SYMVERS_DIFF:-0}
RAW="https://raw.githubusercontent.com/batocera-linux/batocera.linux/$BATO_REF"
API="https://api.github.com/repos/batocera-linux/batocera.linux/contents"

KCC=${KCC:-}
if [ -z "$KCC" ]; then
	for c in gcc-14 gcc-13; do command -v "$c" >/dev/null 2>&1 && { KCC=$c; break; }; done
fi
KCC=${KCC:-gcc}
command -v "$KCC" >/dev/null 2>&1 || { echo "compiler $KCC not found"; exit 1; }
KCC_VER=$("$KCC" -dumpfullversion 2>/dev/null || "$KCC" -dumpversion)
echo "kernel compiler: $KCC ($KCC_VER)"
case "$KCC_VER" in
	14.*|13.*) ;;
	*) echo "WARNING: Batocera 44 built its kernel with gcc 14.3; $KCC $KCC_VER will enable __counted_by (gcc >= 15) and change the symbol CRCs. Install gcc-14 or set KCC." ;;
esac

MISSING=0
for t in make bc flex bison perl python3 curl xz tar patch openssl sha256sum cpio; do
	command -v "$t" >/dev/null 2>&1 || { echo "missing tool: $t"; MISSING=1; }
done
echo '#include <gelf.h>' | gcc -E - >/dev/null 2>&1 || { echo "missing libelf-dev (gelf.h)"; MISSING=1; }
echo '#include <openssl/bio.h>' | gcc -E - >/dev/null 2>&1 || { echo "missing libssl-dev (openssl/bio.h)"; MISSING=1; }
if [ "$MISSING" = 1 ]; then
	echo "Debian/Ubuntu: sudo apt-get install -y build-essential gcc-14 bc flex bison libssl-dev libelf-dev xz-utils curl patch python3 kmod cpio"
	exit 1
fi
case "$SYMVERS_MODE" in file|vmlinux|none) ;; *) echo "SYMVERS_MODE must be vmlinux, file or none"; exit 1 ;; esac
if [ "$SYMVERS_MODE" = file ] && [ ! -s "$SYMVERS_FILE" ]; then echo "SYMVERS_FILE not found: $SYMVERS_FILE"; exit 1; fi
if [ -n "$REF_SYMVERS" ] && [ ! -s "$REF_SYMVERS" ]; then echo "REF_SYMVERS not found: $REF_SYMVERS"; exit 1; fi
NOT_FOR_INSTALL=""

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

echo "== 3. kernel config: Batocera defconfig + fragment, then olddefconfig with $KCC (as Buildroot does)"
curl -fsSL -o bato/cfg/linux_x86_64-defconfig.config "$RAW/board/batocera/x86/linux_x86_64-defconfig.config"
curl -fsSL -o bato/cfg/linux-defconfig-fragment.config "$RAW/board/batocera/linux-defconfig-fragment.config"
cd "$KDIR"
if [ ! -f .config ]; then
	KCONFIG_CONFIG=.config scripts/kconfig/merge_config.sh -m \
		"$WORK/bato/cfg/linux_x86_64-defconfig.config" "$WORK/bato/cfg/linux-defconfig-fragment.config" >/dev/null
	make CC="$KCC" olddefconfig
fi
grep -E '^CONFIG_(LOCALVERSION|MODVERSIONS|MODULE_SIG|MODULE_SIG_FORCE|PREEMPT_BUILD|SMP|MODULE_COMPRESS_NONE|BASIC_MODVERSIONS|CC_VERSION_TEXT|GCC_VERSION|CC_HAS_COUNTED_BY|CC_HAS_MULTIDIMENSIONAL_NONSTRING)=' .config || true
grep -E '^# CONFIG_CC_HAS_COUNTED_BY is not set' .config || true
make CC="$KCC" -j"$JOBS" modules_prepare
UTS=$(sed -n 's/.*UTS_RELEASE "\(.*\)"/\1/p' include/generated/utsrelease.h)
echo "   kernel release: $UTS"

echo "== 3b. symbol versions ($SYMVERS_MODE)"
MODPOST_WARN=""
case "$SYMVERS_MODE" in
	vmlinux)
		echo "   building vmlinux with $KCC to regenerate the exported symbol versions (long)"
		make CC="$KCC" -j"$JOBS" vmlinux
		# "make vmlinux" writes vmlinux.symvers; Module.symvers is only assembled by the modules target.
		[ -s vmlinux.symvers ] || { echo "vmlinux.symvers was not produced"; exit 1; }
		cp -f vmlinux.symvers Module.symvers
		;;
	file)
		grep -E '^0x[0-9a-fA-F]{8}[[:space:]]' "$SYMVERS_FILE" | sed 's/\r$//' > Module.symvers
		echo "   WARNING: symbol versions taken from $SYMVERS_FILE; the headers are NOT proven to match the kernel"
		NOT_FOR_INSTALL="symbol versions imported from a file"
		;;
	none)
		: > Module.symvers
		MODPOST_WARN="KBUILD_MODPOST_WARN=1"
		echo "   WARNING: compile test only; kernel-symbol CRCs will be absent from the modules"
		NOT_FOR_INSTALL="no symbol versions"
		;;
esac
if [ "$SYMVERS_MODE" != none ]; then
	grep -q $'\tmodule_layout\t' Module.symvers || { echo "module_layout missing from the symbol versions"; exit 1; }
	echo "   $(wc -l < Module.symvers) symbol versions"
fi

REFRESULT="not checked (no REF_SYMVERS)"
if [ -n "$REF_SYMVERS" ] && [ "$SYMVERS_MODE" = vmlinux ]; then
	echo "== 3c. comparing the rebuilt vmlinux.symvers with the real kernel's export table"
	set +e
	python3 - "$REF_SYMVERS" vmlinux.symvers > symvers-compare.txt <<'PY'
import sys
tabs = []
for path in sys.argv[1:3]:
    d = {}
    for line in open(path, errors="replace"):
        p = line.rstrip("\r\n").split("\t")
        if len(p) >= 2 and p[0].startswith("0x"):
            d[p[1]] = int(p[0], 16) & 0xffffffff
    tabs.append(d)
ref, got = tabs
common = sorted(set(ref) & set(got))
mism = [s for s in common if ref[s] != got[s]]
only_ref = sorted(set(ref) - set(got)); only_got = sorted(set(got) - set(ref))
print(f"reference {len(ref)} symbols, rebuilt {len(got)}; common {len(common)}; CRC mismatches {len(mism)}; "
      f"only in kernel {len(only_ref)}; only in rebuild {len(only_got)}")
for s in mism[:60]: print(f"  mismatch {s}: kernel 0x{ref[s]:08x} rebuilt 0x{got[s]:08x}")
for s in only_ref[:20]: print("  only in kernel:", s)
for s in only_got[:20]: print("  only in rebuild:", s)
sys.exit(0 if not (mism or only_ref or only_got) else 1)
PY
	cmp_rc=$?
	set -e
	cat symvers-compare.txt
	if [ "$cmp_rc" -eq 0 ]; then
		REFRESULT="PASS: rebuilt export table identical to the kernel's ($(wc -l < vmlinux.symvers) symbols)"
		echo "   $REFRESULT"
	else
		REFRESULT="FAILED: see build-artifacts/symvers-compare.txt"
		echo "   the rebuilt kernel headers do NOT reproduce the running kernel's symbol versions"
		if [ "$ALLOW_SYMVERS_DIFF" = 1 ]; then
			echo "   continuing because ALLOW_SYMVERS_DIFF=1 (diagnostic build, NOT for installation)"
			NOT_FOR_INSTALL="export table differs from the kernel"
		else
			mkdir -p "$OUT/$UTS/build-artifacts"
			cp -f .config "$OUT/$UTS/build-artifacts/kernel.config"; cp -f vmlinux.symvers symvers-compare.txt "$OUT/$UTS/build-artifacts/"
			exit 1
		fi
	fi
fi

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

echo "== 5. build the three modules with $KCC"
make -C "$KDIR" CC="$KCC" M="$SRC/drivers/aic8800" ARCH=x86_64 WERROR=0 KVER="$UTS" $MODPOST_WARN -j"$JOBS" modules

echo "== 6. collect"
DEST="$OUT/$UTS"
mkdir -p "$DEST/build-artifacts"
cp -f "$SRC/drivers/aic8800/aic_load_fw/aic_load_fw.ko" "$SRC/drivers/aic8800/aic8800_fdrv/aic8800_fdrv.ko" \
      "$SRC/drivers/aic8800/aic_zlp_quirk/aic_zlp_quirk.ko" "$DEST/"
cp -f "$KDIR/.config" "$DEST/build-artifacts/kernel.config"
[ -f "$KDIR/vmlinux.symvers" ] && cp -f "$KDIR/vmlinux.symvers" "$DEST/build-artifacts/"
[ -f "$KDIR/symvers-compare.txt" ] && cp -f "$KDIR/symvers-compare.txt" "$DEST/build-artifacts/"
MODCHECK="not checked"
if [ -n "$REF_SYMVERS" ]; then
	echo "   module symbol versions against the real kernel table:"
	MODCHECK=$(python3 - "$REF_SYMVERS" "$DEST"/aic_load_fw.ko "$DEST"/aic8800_fdrv.ko "$DEST"/aic_zlp_quirk.ko <<'PY'
import struct, sys, os
ref = {}
for line in open(sys.argv[1], errors="replace"):
    p = line.rstrip("\r\n").split("\t")
    if len(p) >= 2 and p[0].startswith("0x"):
        ref[p[1]] = int(p[0], 16) & 0xffffffff
out = []
for path in sys.argv[2:]:
    b = open(path, "rb").read()
    shoff = struct.unpack_from("<Q", b, 0x28)[0]
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", b, 0x3a)
    secs = [struct.unpack_from("<IIQQQQ", b, shoff + i * shentsize) for i in range(shnum)]
    stroff = secs[shstrndx][4]
    name = lambda n: b[stroff + n:b.index(b"\0", stroff + n)].decode()
    vers = {}
    for s in secs:
        if name(s[0]) == "__versions":
            for p in range(s[4], s[4] + s[5] - 63, 64):
                crc = struct.unpack_from("<Q", b, p)[0] & 0xffffffff
                nm = b[p + 8:p + 64].split(b"\0", 1)[0].decode()
                if nm: vers[nm] = crc
    bad = [s for s, c in vers.items() if s in ref and ref[s] != c]
    unk = [s for s in vers if s not in ref]
    out.append(f"{os.path.basename(path)}: {len(vers) - len(bad) - len(unk)}/{len(vers)} CRCs match the kernel, {len(bad)} differ{(' ' + str(bad[:6])) if bad else ''}, {len(unk)} provided by aic_load_fw")
print("\n".join(out))
sys.exit(1 if any(" differ" in o and not ", 0 differ" in o for o in out) else 0)
PY
) || { echo "$MODCHECK"; echo "   module CRCs differ from the kernel"; NOT_FOR_INSTALL="module CRCs differ from the kernel"; }
	echo "$MODCHECK" | sed 's/^/   /'
fi
{
	echo "kernel release: $UTS"
	echo "kernel source: linux-$KVER.tar.xz (kernel.org), Batocera patches/config from $BATO_REF"
	echo "config sha256: $(sha256sum "$KDIR/.config" | cut -c1-64)"
	echo "driver: $LEGACY_REPO @ $LEGACY_SHA (legacy-mcu1)${LEGACY_SRC:+ from local tree $LEGACY_SRC}"
	echo "symbol versions: $SYMVERS_MODE${SYMVERS_FILE:+ ($SYMVERS_FILE)}"
	echo "export table vs real kernel: $REFRESULT"
	echo "module CRCs vs real kernel: $MODCHECK" | tr '\n' ' '; echo
	echo "compiler: $KCC $($KCC --version | head -1)"
	echo "built: $(date -u +%FT%TZ)"
	[ -n "$NOT_FOR_INSTALL" ] && echo "NOT FOR INSTALLATION: $NOT_FOR_INSTALL"
} > "$DEST/BUILD-INFO.txt"
for k in "$DEST"/*.ko; do
	printf '   %s  %s bytes  vermagic=%s\n' "$(basename "$k")" "$(stat -c %s "$k")" "$(modinfo -F vermagic "$k" 2>/dev/null || echo '?')"
done
echo "   module_layout version carried by aic8800_fdrv.ko: $(modprobe --dump-modversions "$DEST/aic8800_fdrv.ko" 2>/dev/null | grep -w module_layout || echo 'NONE')"
echo "   368b:8d88 alias present: $(modinfo -F alias "$DEST/aic8800_fdrv.ko" 2>/dev/null | grep -ci 'v368Bp8D88')"
( cd "$DEST" && sha256sum *.ko > SHA256SUMS && cat SHA256SUMS )
cat "$DEST/BUILD-INFO.txt"
if [ -n "$NOT_FOR_INSTALL" ]; then echo "RESULT: diagnostic build only ($NOT_FOR_INSTALL)"; exit 1; fi
echo "done: $DEST"
