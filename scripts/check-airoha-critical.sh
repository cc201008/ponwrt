#!/usr/bin/env bash
#
# 关键功能断言：补丁栈“能套用”不代表硬件功能还在。
#
# 这些检查针对 airoha/an7583 的 USB 存储链路，覆盖本次 916 对应的回归：
#   - SCU SerDes 的 set_mode 接受 USB host/OTG 模式（否则 xhci-mtk probe -EINVAL）
#   - DTS 里 usb0 / usb_phy 是 okay
#   - an7583 内核配置启用了 xHCI 和 AN7583 USB PHY
#   - 设备 profile 仍带 automount / block-mount / usb-storage / fs-*
#
# 既可以在内核 prepare 之后跑，也可以在 prepare 之前只检查 patch 文本。
#
#   scripts/check-airoha-critical.sh
#
# 退出码：0 = 全部通过；1 = 有缺失。

set -euo pipefail

cd "$(cd "$(dirname "$0")" && pwd)/.." || exit 1

fail=0
ok()   { printf '  ✓ %s\n' "$*"; }
bad()  { printf '  ✗ %s\n' "$*"; fail=1; }
warn() { printf '  ! %s\n' "$*"; }

echo "== 916 USB SerDes host mode =="
prepared_clk=$(ls -1 build_dir/target-*/linux-airoha_an7583/linux-*/drivers/clk/clk-en7523.c 2>/dev/null | head -n1 || true)
if [ -n "$prepared_clk" ]; then
	if grep -q 'PHY_MODE_USB_HOST' "$prepared_clk" && grep -q 'PHY_MODE_USB_OTG' "$prepared_clk"; then
		ok "预处理后的 clk-en7523.c 接受 USB_HOST/USB_OTG"
	else
		bad "预处理后的 clk-en7523.c 缺少 USB_HOST/USB_OTG（916 的 clk hunk 丢失？）"
	fi
else
	warn "未找到预处理后的 clk-en7523.c，改为检查 916 patch 文本"
	patch916="target/linux/airoha/patches-6.18/916-phy-airoha-fix-AN7583-USB-SerDes-mode-setup.patch"
	if [ -f "$patch916" ] \
		&& grep -q '^--- a/drivers/clk/clk-en7523.c$' "$patch916" \
		&& grep -q 'PHY_MODE_USB_HOST' "$patch916" \
		&& grep -q 'PHY_MODE_USB_OTG' "$patch916"; then
		ok "916 patch 含 clk-en7523.c 的 USB_HOST/USB_OTG hunk"
	else
		bad "916 patch 缺少 clk-en7523.c 的 USB_HOST/USB_OTG hunk"
	fi
fi

echo "== USB DTS nodes =="
dts="target/linux/airoha/dts/an7583-nokia_xg-040g-mf-common.dtsi"
if [ -f "$dts" ]; then
	for node in usb0 usb_phy; do
		if awk -v node="$node" '
			$0 ~ "^&" node " \\{" { inside=1; next }
			inside && /status = "okay"/ { found=1 }
			inside && /^};/ { exit }
			END { exit !found }
		' "$dts"; then
			ok "&$node status = okay"
		else
			bad "&$node 不是 okay"
		fi
	done
else
	bad "找不到 $dts"
fi

echo "== an7583 kernel config =="
kcfg="target/linux/airoha/an7583/config-6.18"
if [ -f "$kcfg" ]; then
	for sym in CONFIG_USB=y CONFIG_USB_XHCI_MTK=y CONFIG_PHY_AIROHA_AN7583_USB=y; do
		if grep -qx "$sym" "$kcfg"; then
			ok "$sym"
		else
			bad "$kcfg 缺少 $sym"
		fi
	done
else
	bad "找不到 $kcfg"
fi

echo "== USB storage packages =="
imgmk="target/linux/airoha/image/Makefile"
devmk="target/linux/airoha/image/an7583.mk"
if [ -f "$imgmk" ] && grep -q 'AIROHA_USB_STORAGE_PACKAGES' "$imgmk" \
	&& grep -q 'kmod-usb-storage-uas' "$imgmk" \
	&& grep -q 'kmod-fs-exfat' "$imgmk"; then
	ok "AIROHA_USB_STORAGE_PACKAGES 定义包含 uas / fs 驱动"
else
	bad "AIROHA_USB_STORAGE_PACKAGES 定义不完整"
fi
if [ -f "$devmk" ] && grep -q 'kmod-usb3 automount' "$devmk"; then
	ok "an7583 设备 profile 包含 kmod-usb3 + automount"
else
	bad "an7583 设备 profile 缺少 kmod-usb3/automount"
fi
if [ -f "$devmk" ] && grep -q 'define Device/nokia_xg-140g-mf-ubi' "$devmk"; then
	ok "存在 nokia_xg-140g-mf-ubi profile"
else
	bad "找不到 nokia_xg-140g-mf-ubi profile"
fi

# 构建完成后可选地校验 profiles.json（包含每设备包列表）
profiles="bin/targets/airoha/an7583/profiles.json"
if [ -f "$profiles" ]; then
	if python3 - "$profiles" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
p = d.get('profiles', {}).get('nokia_xg-140g-mf-ubi')
if not p:
    sys.exit(1)
need = {'automount', 'block-mount', 'kmod-usb-storage', 'kmod-usb-storage-uas'}
have = set(p.get('device_packages', []))
sys.exit(0 if need <= have else 1)
PY
	then
		ok "profiles.json 的 140G device_packages 包含 USB 存储包"
	else
		bad "profiles.json 的 140G device_packages 缺少 USB 存储包"
	fi
else
	warn "还没有 profiles.json（未构建），跳过构建产物校验"
fi

echo "== 镜像配方命令 =="
if python3 - <<'PY'
import glob, re, sys
defined = set()
for f in glob.glob('include/*.mk'):
    try:
        s = open(f, encoding='utf-8', errors='ignore').read()
    except OSError:
        continue
    defined |= set(re.findall(r'define\s+Build/([A-Za-z0-9_-]+)', s))
builtin = {'kernel-bin', 'fit', 'lzma', 'pad-to', 'pad-rootfs', 'pad-offset',
           'append-kernel', 'append-rootfs', 'append-metadata', 'append-dtb',
           'append-ubi', 'append-squashfs4-fakeroot', 'check-size', 'check-hash'}
missing = {}
for f in sorted(glob.glob('target/linux/airoha/image/*')):
    if f.endswith('/Makefile'):
        continue
    for i, line in enumerate(open(f, encoding='utf-8', errors='ignore'), 1):
        if not re.match(r'\s*(KERNEL|KERNEL_INITRAMFS|IMAGE/[^:=\s]+)\s*[:+]?=', line):
            continue
        for part in line.split('|')[1:]:
            tok = part.strip().split()[0].strip('\\') if part.strip() else ''
            if not tok or tok.startswith('$'):
                continue
            if tok not in defined and tok not in builtin:
                missing.setdefault(tok, []).append(f'{f}:{i}')
if missing:
    for tok, locs in sorted(missing.items()):
        print(f'  未定义的镜像命令 Build/{tok}: ' + ', '.join(locs[:3]), file=sys.stderr)
    sys.exit(1)
PY
then
	ok "airoha 镜像配方引用的 Build/ 命令均已定义"
else
	bad "airoha 镜像配方引用了未定义的 Build/ 命令（上游可能已移除，如 Build/gzip -> libdeflate-gzip）"
fi

echo
if [ "$fail" -eq 0 ]; then
	echo "✓ airoha 关键 USB 断言全部通过"
	exit 0
fi
echo "✗ airoha 关键 USB 断言失败"
exit 1
