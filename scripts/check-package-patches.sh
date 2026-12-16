#!/usr/bin/env bash
#
# 检查 package/ 与 tools/ 下的本地补丁能否干净、完整地套用。
#
# 为什么需要：target/linux 的内核补丁栈由 check-patch-stack.sh 覆盖，但包补丁
# 只在 prepare 阶段才真正 apply。上游 bump 了某个包的 PKG_SOURCE_VERSION /
# PKG_VERSION 后，补丁文件没变、被补丁的源码变了，构建会在 prepare 阶段以
# .rej 失败（2026-12-16 的 mt76 0003 就是这样漏掉的）。
#
# 做法：按 `git diff <旧基线> <新提交>` 找出“源码版本变了 + 带 patches/”的包，
# 从 dl/ 取出对应源码归档解包成干净树，按构建顺序用与 scripts/patch-kernel.sh
# 相同的参数回放补丁，并检查：
#   - 是否套用失败 / 留下 .rej
#   - patch 文件结构（末尾换行、@@ 前空行）
#   - diffstat 头声明的文件是否真的出现在正文里（默认警告；--stat-strict 算错误）
#   - 每个 @@ 是否都有对应的 "Hunk #N succeeded"（抓 patch(1) 静默丢 hunk）
#   - offset / fuzz（默认报告，--strict 时算错误）
# 归档不在 dl/ 时回退到 make prepare（--no-prepare 可禁用）。不依赖 build_dir。
#
# 用法：
#   scripts/check-package-patches.sh <旧基线> [<新提交>] [选项]
#   scripts/check-package-patches.sh --pkg mt76 --pkg iwinfo [选项]
#   scripts/check-package-patches.sh --all [选项]
#
# 选项：
#   --max-offset N   offset 报告阈值，默认 0（任何非 0 offset 都会列出）
#   --strict         把 offset / fuzz 也当作错误（要求 0 offset / 0 fuzz）
#   --stat-strict    把 diffstat 与正文不一致也当作错误
#                    （上游不少补丁的 diffstat 头是旧的，默认只警告）
#   --keep           保留解包目录，便于排查
#   --pkg NAME       强制检查指定包（可重复；目录名或相对路径）
#   --all            检查 package/ 下所有带 patches/ 的包
#   --with-tools     把 tools/ 也纳入自动选包（默认只看 package/）
#   --prepare        跳过源码回放，全部走 make clean + prepare
#   --no-prepare     源码归档缺失时直接报失败，不调用 make
#   -h, --help       显示本帮助
#
# 退出码：0 = 没有硬错误；1 = 有失败/结构问题/--strict 下的 offset/fuzz；2 = 用法错误。
#
# 注意：回退到 make prepare 会先 clean 该包的 build_dir，不要在完整构建进行时用
# （检测到 make 在跑时该包会被跳过）。

set -euo pipefail

cd "$(cd "$(dirname "$0")" && pwd)/.." || exit 1
repo=$PWD

old=""
new="HEAD"
max_offset=0
strict=0
stat_strict=0
keep=0
all=0
force_prepare=0
allow_prepare=1
with_tools=0
pkgs=()

usage() {
	sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
	exit "${1:-2}"
}

while [ $# -gt 0 ]; do
	case "$1" in
	--max-offset) max_offset=${2:?--max-offset 需要一个数字}; shift 2 ;;
	--strict) strict=1; shift ;;
	--stat-strict) stat_strict=1; shift ;;
	--keep) keep=1; shift ;;
	--pkg) pkgs+=("${2:?--pkg 需要一个包名}"); shift 2 ;;
	--all) all=1; shift ;;
	--with-tools) with_tools=1; shift ;;
	--prepare) force_prepare=1; shift ;;
	--no-prepare) allow_prepare=0; shift ;;
	-h|--help) usage 0 ;;
	-*) echo "未知选项: $1" >&2; usage 2 ;;
	*)
		if [ -z "$old" ]; then
			old=$1
		elif [ "$new" = HEAD ]; then
			new=$1
		else
			echo "多余的参数: $1" >&2
			usage 2
		fi
		shift
		;;
	esac
done

if [ "$all" -eq 0 ] && [ "${#pkgs[@]}" -eq 0 ]; then
	[ -n "$old" ] || usage 2
fi

if [ -n "$old" ]; then
	git rev-parse --verify -q "$old^{commit}" >/dev/null || {
		echo "未知的基线提交: $old" >&2
		exit 2
	}
	git rev-parse --verify -q "$new^{commit}" >/dev/null || {
		echo "未知的目标提交: $new" >&2
		exit 2
	}
	echo "基线: $(git rev-parse --short "$old")  目标: $(git rev-parse --short "$new")"
fi

workroot="$(mktemp -d /tmp/opencode/package-patches.XXXXXX)"
cleanup() { [ "$keep" -eq 1 ] || rm -rf "$workroot"; }
trap cleanup EXIT INT TERM

patch_bin=staging_dir/host/bin/patch
[ -x "$patch_bin" ] || patch_bin="$(command -v patch)"

echo "patch: $patch_bin ($("$patch_bin" --version 2>/dev/null | head -n1))"
echo "offset: 最多 ${max_offset} 行（0 = 必须精确命中）$([ "$strict" -eq 1 ] && echo '，--strict')"
echo "工作目录: $workroot"
echo

checked=0
failed=0
skipped=0
applied=0
apply_failed=0
lint_failed=0
hunk_failed=0
offset_failed=0
offset_warned=0
fuzz_failed=0
fuzz_warned=0
stat_failed=0
stat_warned=0
log_warned=0

# ---- 从 Makefile 读变量 ------------------------------------------------------

declare -A VARS

load_vars() {
	local mk=$1 key val
	VARS=()
	while IFS=$'\t' read -r key val; do
		VARS[$key]=$val
	done < <(awk '
		match($0, /^[ \t]*[A-Za-z_][A-Za-z0-9_]*[ \t]*[:+?]?=/) {
			s = substr($0, RSTART, RLENGTH)
			sub(/[ \t]*[:+?]?=[ \t]*$/, "", s)
			gsub(/^[ \t]+|[ \t]+$/, "", s)
			v = substr($0, RSTART + RLENGTH)
			print s "\t" v
		}' "$mk")
	# make 的 += 只保留最后一条也可以：这里只关心 PKG_SOURCE* 之类的标量。
	while IFS= read -r line; do
		key=${line%%$'\t'*}
		val=${line#*$'\t'}
		case "$key" in
		PKG_SOURCE|PKG_SOURCE_VERSION|PKG_SOURCE_DATE|PKG_VERSION|PKG_NAME|PKG_SOURCE_SUBDIR|PKG_BUILD_DIR)
			VARS[$key]=$val
			;;
		esac
	done < <(awk '
		match($0, /^[ \t]*(PKG_SOURCE|PKG_SOURCE_VERSION|PKG_SOURCE_DATE|PKG_VERSION|PKG_NAME|PKG_SOURCE_SUBDIR|PKG_BUILD_DIR)[ \t]*[:+?]?=/) {
			s = substr($0, RSTART, RLENGTH)
			sub(/[ \t]*[:+?]?=[ \t]*$/, "", s)
			gsub(/^[ \t]+|[ \t]+$/, "", s)
			v = substr($0, RSTART + RLENGTH)
			print s "\t" v
		}' "$mk")
}

expand() { # 展开 $(PKG_NAME) / ${PKG_VERSION} / $(call version_abbrev,...)
	local s=$1 i k
	for i in 1 2 3 4 5 6 7 8; do
		case "$s" in *'$('*|*'${'*) ;; *) break ;; esac
		if [[ $s =~ \$\(subst[[:space:]]*([^,]*),([^,]*),\$\(([A-Za-z_][A-Za-z0-9_]*)\)\) ]]; then
			local from=${BASH_REMATCH[1]} to=${BASH_REMATCH[2]} inner=${VARS[${BASH_REMATCH[3]}]:-}
			s=${s//${BASH_REMATCH[0]}/${inner//$from/$to}}
			continue
		fi
		if [[ $s =~ \$\(subst[[:space:]]*([^,]*),([^,]*),([^\)]*)\) ]]; then
			local from=${BASH_REMATCH[1]} to=${BASH_REMATCH[2]} inner=${BASH_REMATCH[3]}
			s=${s//${BASH_REMATCH[0]}/${inner//$from/$to}}
			continue
		fi
		if [[ $s =~ \$\(call[[:space:]]+version_abbrev,[[:space:]]*([^\)]*)\) ]]; then
			local h=${BASH_REMATCH[1]}
			h=${h// /}
			s=${s//${BASH_REMATCH[0]}/${h:0:8}}
		fi
		for k in PKG_NAME PKG_VERSION PKG_SOURCE_DATE PKG_SOURCE_VERSION PKG_SOURCE_SUBDIR PKG_RELEASE; do
			s=${s//\$\($k\)/${VARS[$k]:-}}
			s=${s//\$\{$k\}/${VARS[$k]:-}}
		done
	done
	printf '%s\n' "$s"
}

# ---- 补丁结构检查（与 check-patch-stack.sh 相同的规则） ----------------------

lint_patch() {
	local p=$1 bad=0
	if [ -n "$(tail -c 1 "$p" 2>/dev/null)" ]; then
		echo "  LINT $(basename "$p"): 缺少末尾换行（patch(1) 可能丢最后一个 hunk）"
		bad=1
	fi
	if awk 'prev=="" && /^@@/{found=1} {prev=$0} END{exit !found}' "$p"; then
		echo "  LINT $(basename "$p"): @@ 前有空行（patch(1) 可能静默丢 hunk）"
		bad=1
	fi
	return $bad
}

account_hunks() {
	local p=$1 log=$2 declared applied
	declared=$(grep -c '^@@' "$p" || true)
	applied=$(grep -cE '^Hunk #[0-9]+ succeeded' "$log" || true)
	if [ "$declared" -gt 0 ] && [ "$declared" -ne "$applied" ]; then
		echo "  HUNK $(basename "$p"): 声明 ${declared} 个，实际应用 ${applied} 个（patch(1) 静默丢 hunk）"
		return 1
	fi
	return 0
}

scan_log() { # 返回 1 表示该补丁有硬错误
	local p=$1 log=$2 fatal=0 off abs
	if grep -qiE 'unexpectedly ends in middle of line|trailing garbage|Hunk #[0-9]+ FAILED|out of [0-9]+ hunk|can.t find file to patch|Skipping patch' "$log"; then
		echo "  LOG  $(basename "$p"): [警告] patch(1) 报告结构问题（hunk 数一致时通常只是 format-patch 尾部签名）："
		grep -inE 'unexpectedly ends in middle of line|trailing garbage|Hunk #[0-9]+ FAILED|out of [0-9]+ hunk|can.t find file to patch|Skipping patch' "$log" | head -5 | sed 's/^/       /'
		log_warned=$((log_warned + 1))
	fi

	if grep -q ' with fuzz ' "$log"; then
		if [ "$strict" -eq 1 ]; then
			echo "  FUZZ $(basename "$p"): $(grep -oE 'with fuzz [0-9]+' "$log" | tr '\n' ' ')"
			fuzz_failed=$((fuzz_failed + 1))
			fatal=1
		else
			echo "  FUZZ $(basename "$p"): [警告] $(grep -oE 'with fuzz [0-9]+' "$log" | tr '\n' ' ')"
			fuzz_warned=$((fuzz_warned + 1))
		fi
	fi

	for off in $(grep -oE '\(offset -?[0-9]+ lines?\)' "$log" | grep -oE '\-?[0-9]+' || true); do
		abs=${off#-}
		if [ "$abs" -gt "$max_offset" ]; then
			if [ "$strict" -eq 1 ]; then
				echo "  OFFSET $(basename "$p"): ${off} 行（允许 ${max_offset}）"
				offset_failed=$((offset_failed + 1))
				fatal=1
			else
				echo "  OFFSET $(basename "$p"): [警告] ${off} 行（允许 ${max_offset}）"
				offset_warned=$((offset_warned + 1))
			fi
		fi
	done
	return $fatal
}

# ---- 源码定位与回放 ----------------------------------------------------------

extract_archive() {
	local archive=$1 dest=$2
	mkdir -p "$dest"
	case "$archive" in
	*.tar.zst)
		PATH="$repo/staging_dir/host/bin:$PATH" tar --zstd -xf "$archive" -C "$dest"
		;;
	*.tar.xz|*.tar.gz|*.tar.bz2|*.tar)
		tar -xf "$archive" -C "$dest"
		;;
	*.zip)
		unzip -q "$archive" -d "$dest"
		;;
	*)
		return 1
		;;
	esac
}

find_archive() {
	local name src date vers short cand
	name=$(expand "${VARS[PKG_NAME]:-}")
	src=$(expand "${VARS[PKG_SOURCE]:-}")

	if [ -n "$src" ] && [ ! -e "dl/$src" ]; then
		# 允许 dl/ 里的归档换过压缩后缀
		cand=$(ls -1 "dl/${src%.tar.*}".tar.* 2>/dev/null | head -n1)
		[ -n "$cand" ] && { printf '%s\n' "$cand"; return 0; }
	fi
	if [ -n "$src" ] && [ -e "dl/$src" ]; then
		printf 'dl/%s\n' "$src"
		return 0
	fi

	date=$(expand "${VARS[PKG_SOURCE_DATE]:-}")
	[ -n "$date" ] || date=$(expand "${VARS[PKG_VERSION]:-}")
	vers=$(expand "${VARS[PKG_SOURCE_VERSION]:-}")
	short=${vers:0:8}

	if [ -n "$name" ] && [ -n "$date" ]; then
		[ -n "$short" ] || short=*
		for cand in "dl/${name}-${date}~${short}".tar.* "dl/${name}-${date}".tar.* "dl/${name}-${date}~${short}"*; do
			[ -e "$cand" ] || continue
			printf '%s\n' "$cand"
			return 0
		done
	fi
	if [ -n "$name" ]; then
		cand=$(ls -1 "dl/${name}-"*.tar.* 2>/dev/null | LC_ALL=C sort -V | tail -n1)
		[ -n "$cand" ] && { printf '%s\n' "$cand"; return 0; }
	fi
	return 1
}

collect_patches() { # 输出补丁路径，一行一个
	local pkgdir=$1
	if [ -s "$pkgdir/patches/series" ]; then
		sed -e 's/#.*//' "$pkgdir/patches/series" |
			awk 'NF {print $1}' |
			while IFS= read -r p; do
				[ -e "$pkgdir/patches/$p" ] && printf '%s\n' "$pkgdir/patches/$p"
			done
	else
		find "$pkgdir/patches" -type f -name '*.patch' -print | LC_ALL=C sort
	fi
}

apply_patches() { # $1=源码根目录 $2=日志目录 $3..=补丁
	local root=$1 logdir=$2
	shift 2
	local p log bad abort=0 n=0 f=0 pkg_bad=0

	mkdir -p "$logdir"
	for p in "$@"; do
		n=$((n + 1))
		applied=$((applied + 1))
		log="$logdir/$(basename "$p").log"
		bad=0

		if ! lint_patch "$p"; then
			lint_failed=$((lint_failed + 1))
			bad=1
		fi
		if ! python3 scripts/check-patch-stat.py "$p" >"$logdir/stat" 2>&1; then
			if [ "$stat_strict" -eq 1 ]; then
				echo "  STAT $(basename "$p"): diffstat 声明了正文里不存在的文件："
				sed 's/^/       /' "$logdir/stat"
				stat_failed=$((stat_failed + 1))
				bad=1
			else
				echo "  STAT $(basename "$p"): [警告] diffstat 与正文不一致（上游补丁常见，--stat-strict 可升级为错误）："
				sed 's/^/       /' "$logdir/stat" | head -3
				stat_warned=$((stat_warned + 1))
			fi
		fi

		if ! LC_ALL=C "$patch_bin" -f -p1 --fuzz=2 --verbose --no-backup-if-mismatch \
				-d "$root" -i "$p" >"$log" 2>&1; then
			f=$((f + 1))
			apply_failed=$((apply_failed + 1))
			applied=$((applied - 1))
			echo "  ✗ $(basename "$p")"
			grep -E 'FAILED|saving rejects|unexpectedly ends|Skipping patch|can.t find file' "$log" |
				head -5 | sed 's/^/      /'
			printf '      日志: %s\n' "$log"
			bad=1
			pkg_bad=1
			abort=1
			break
		fi

		if ! account_hunks "$p" "$log"; then
			hunk_failed=$((hunk_failed + 1))
			bad=1
		fi
		if ! scan_log "$p" "$log"; then
			bad=1
		fi
		[ "$bad" -eq 1 ] && pkg_bad=1
		[ "$bad" -eq 0 ] && echo "  ✓ $(basename "$p")"
	done

	if [ "$abort" -eq 0 ]; then
		printf '  应用 %3d 个补丁，失败 %d\n' "$n" "$f"
	fi
	return $([ "$pkg_bad" -eq 0 ] && echo 0 || echo 1)
}

build_running() { pgrep -x make >/dev/null 2>&1; }

run_prepare() { # 回退路径：make clean + prepare
	local pkgdir=$1 log
	if build_running; then
		echo "  有 make 在运行，跳过回退（避免 clean 抢占 build_dir）"
		return 2
	fi
	log="$workroot/make-prepare.log"
	if ! make -C "$repo" "$pkgdir/clean" >"$log.clean" 2>&1; then
		echo "  clean 失败，见 $log.clean"
		return 1
	fi
	if ! make -C "$repo" "$pkgdir/prepare" V=s -j1 >"$log" 2>&1; then
		if grep -q 'No rule to make target' "$log"; then
			echo "  该包没有 prepare 目标（host/tools 包），跳过"
			return 2
		fi
		echo "  prepare 失败，见 $log"
		grep -E 'FAILED|saving rejects|Error [0-9]+' "$log" | head -5 | sed 's/^/      /'
		applied=$((applied + 1))
		apply_failed=$((apply_failed + 1))
		return 1
	fi
	if grep -qE 'Hunk #[0-9]+ FAILED|saving rejects' "$log"; then
		echo "  prepare 留下 .rej，见 $log"
		applied=$((applied + 1))
		apply_failed=$((apply_failed + 1))
		return 1
	fi
	# 回退路径的 offset/fuzz 也一并统计（报错信息与 -i 回放一致）
	scan_log "$log" "$log" >/dev/null 2>&1 || true
	applied=$((applied + 1))
	echo "  通过（make prepare）"
	return 0
}

check_pkg() { # $1=包目录
	local pkgdir=$1 name archive root subdir buildbase logdir
	name=$(basename "$pkgdir")
	local pdirs=()
	while IFS= read -r p; do
		case "$p" in /*) pdirs+=("$p") ;; *) pdirs+=("$repo/$p") ;; esac
	done < <(collect_patches "$pkgdir")

	echo "==> $pkgdir（${#pdirs[@]} 个补丁）"

	if [ "${#pdirs[@]}" -eq 0 ]; then
		echo "  patches/ 为空，跳过"
		return 0
	fi

	if [ "$force_prepare" -eq 1 ]; then
		run_prepare "$pkgdir"
		case $? in
		0) return 0 ;;
		2) skipped=$((skipped + 1)); return 0 ;;
		*) failed=$((failed + 1)); return 1 ;;
		esac
	fi

	if ! archive=$(find_archive); then
		if [ "$allow_prepare" -eq 1 ]; then
			echo "  dl/ 里没有对应归档，回退到 make clean + prepare"
			run_prepare "$pkgdir"
			case $? in
			0) return 0 ;;
			2) skipped=$((skipped + 1)); return 0 ;;
			*) failed=$((failed + 1)); return 1 ;;
			esac
		fi
		echo "  dl/ 里没有对应归档（用 make download 补齐，或去掉 --no-prepare）"
		failed=$((failed + 1))
		return 1
	fi
	echo "  源码: $archive"

	root="$workroot/$name/src"
	logdir="$workroot/$name/log"
	rm -rf "$workroot/$name"
	if ! extract_archive "$repo/$archive" "$root"; then
		echo "  解包失败: $archive"
		failed=$((failed + 1))
		return 1
	fi

	# 归档通常带一层顶层目录；没有的话按 PKG_SOURCE_SUBDIR / PKG_BUILD_DIR 找。
	local entries=("$root"/*)
	if [ "${#entries[@]}" -eq 1 ] && [ -d "${entries[0]}" ]; then
		root=${entries[0]}
	else
		subdir=$(expand "${VARS[PKG_SOURCE_SUBDIR]:-}")
		buildbase=$(basename "$(expand "${VARS[PKG_BUILD_DIR]:-}")")
		if [ -n "$subdir" ] && [ -d "$root/$subdir" ]; then
			root="$root/$subdir"
		elif [ -n "$buildbase" ] && [ -d "$root/$buildbase" ]; then
			root="$root/$buildbase"
		fi
	fi
	echo "  源码树: ${root#$workroot/}"

	apply_patches "$root" "$logdir" "${pdirs[@]}" || failed=$((failed + 1))
	if [ "$keep" -eq 1 ]; then
		echo "  现场: $workroot/$name"
	fi
}

# ---- 选包 --------------------------------------------------------------------

selected=()  # 相对仓库根的包目录

add_pkgdir() {
	local d=$1
	[ -d "$d" ] || return 0
	[ -f "$d/Makefile" ] || return 0
	[ -d "$d/patches" ] || return 0
	selected+=("$d")
}

scope=(package)
[ "$with_tools" -eq 1 ] && scope+=(tools)
echo "范围: ${scope[*]}$([ "$with_tools" -eq 0 ] && echo '（tools/ 用 --with-tools 加入）')"

if [ "${#pkgs[@]}" -gt 0 ]; then
	for want in "${pkgs[@]}"; do
		found=0
		while IFS= read -r d; do
			add_pkgdir "$d"
			found=1
		done < <(find "${scope[@]}" -maxdepth 3 -type d -name "$want" 2>/dev/null | LC_ALL=C sort)
		if [ "$found" -eq 0 ] && [ -d "$want" ]; then
			add_pkgdir "$want"
			found=1
		fi
		[ "$found" -eq 1 ] || echo "警告: 没找到包 $want" >&2
	done
fi

if [ "$all" -eq 1 ]; then
	while IFS= read -r d; do add_pkgdir "$d"; done < <(
		find "${scope[@]}" -type d -name patches -prune 2>/dev/null |
			while IFS= read -r p; do dirname "$p"; done
	)
fi

if [ -n "$old" ]; then
	while IFS= read -r mk; do
		d=$(dirname "$mk")
		add_pkgdir "$d"
	done < <(git diff --name-only "$old" "$new" -- "${scope[@]}" |
		grep -E '(^|/)Makefile$' || true)
fi

# 去重
if [ "${#selected[@]}" -gt 0 ]; then
	mapfile -t selected < <(printf '%s\n' "${selected[@]}" | LC_ALL=C sort -u)
fi

if [ "${#selected[@]}" -eq 0 ]; then
	echo "没有发现需要检查的补丁包"
	exit 0
fi

for pkgdir in "${selected[@]}"; do
	# 自动选包时只看源码版本发生变化的包；--pkg / --all 强制检查全部。
	if [ -n "$old" ] && [ "${#pkgs[@]}" -eq 0 ] && [ "$all" -eq 0 ]; then
		if ! git diff "$old" "$new" -- "$pkgdir/Makefile" |
			grep -qE '^[-+][[:space:]]*(PKG_SOURCE_VERSION|PKG_SOURCE_DATE|PKG_VERSION)[[:space:]]*[:+?]?='; then
			continue
		fi
	fi
	checked=$((checked + 1))
	load_vars "$repo/$pkgdir/Makefile"
	check_pkg "$pkgdir" || true
done

echo
echo "检查 ${checked} 个包，失败 ${failed} 个$([ "$skipped" -gt 0 ] && echo "，跳过 ${skipped} 个")"
echo "补丁 ${applied}，应用失败 ${apply_failed}，lint ${lint_failed}，hunk ${hunk_failed}，"
echo "offset 错误 ${offset_failed} / 警告 ${offset_warned}，fuzz 错误 ${fuzz_failed} / 警告 ${fuzz_warned}，"
echo "stat 错误 ${stat_failed} / 警告 ${stat_warned}，结构警告 ${log_warned}"

if [ "$failed" -eq 0 ] && [ "$apply_failed" -eq 0 ] && [ "$lint_failed" -eq 0 ] \
	&& [ "$hunk_failed" -eq 0 ] && [ "$offset_failed" -eq 0 ] && [ "$fuzz_failed" -eq 0 ] \
	&& [ "$stat_failed" -eq 0 ]; then
	echo "✓ 包补丁没有硬错误"
	[ "$offset_warned" -eq 0 ] && [ "$fuzz_warned" -eq 0 ] ||
		echo "  注意：有 ${offset_warned} 条 offset 警告、${fuzz_warned} 条 fuzz 警告；需要强制 0 offset / 0 fuzz 时加 --strict"
	exit 0
fi
echo "✗ 包补丁存在问题，见上面的 ✗/STAT/LINT/HUNK/OFFSET/FUZZ 行"
exit 1
