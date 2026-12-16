#!/bin/bash
# factory-deploy.sh — Linux 出厂部署（只支持 factory 流程，不支持增量/调试部署）
#
# 用法:
#   sudo ./deploy/factory-deploy.sh --product loader
#   sudo ./deploy/factory-deploy.sh --product reachstacker --skip-flash
#   ./deploy/factory-deploy.sh --product grabber --dry-run
#   ./deploy/factory-deploy.sh --product folding --boot boot_emmc
#   ./deploy/factory-deploy.sh --list
#   ./deploy/factory-deploy.sh --product folding --list-boot
#   ./deploy/factory-deploy.sh --product folding --strategy update --boot boot_emmc
#
# 七步（与交付流程图一致）:
#   1 校验制品 (sync.sh --verify)
#   2 选产品 + 板型
#   3 校验 md5 + 烧录固件（缺省按 manifest strategy=partition 逐分区；整包 update 仅显式）
#   4 出厂擦除 (purge-data)
#   5 推产品文件 (运行时 + 出厂配置 + 最小 USB 包)
#   6 覆盖 custom (公司 / APN / MQTT)
#   7 装自启 + 冷启动验收
#
# boot 变体: --boot <变体名或文件名>；不传=flash/<board>/boot-variants.toml 的 default。
# 整包 update.img 装的是厂家原版 boot，不按变体清单；整包模式只允许缺省 boot 变体。
#
# 退出码: 0 成功 / 1 参数或前置失败 / 2 烧录失败 / 3 部署失败 / 4 验收失败

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARTIFACTS="$REPO_ROOT/artifacts"

DEVICE_DIR="/data/local/tmp/qt-rust-demo"
DATA_DIR_arm32="/var/lib/qt-rust-demo"
DATA_DIR_arm64="/userdata/qt-rust-demo"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
step() { echo; echo -e "${YELLOW}══ $* ══${NC}"; }
ok()   { echo -e "${GREEN}  ✓ $*${NC}"; }
warn() { echo -e "${YELLOW}  ⚠ $*${NC}"; }
die()  { echo -e "${RED}错误: $1${NC}" >&2; exit "${2:-1}"; }

# ---- 产品表 ----
declare -A ARCH BOARD CRATE
ARCH[folding]=arm32;       BOARD[folding]=rk3506;        CRATE[folding]=qt-app-folding
ARCH[loader]=arm32;        BOARD[loader]=rk3506;         CRATE[loader]=qt-app-loader
ARCH[truckcrane]=arm32;    BOARD[truckcrane]=rk3506;     CRATE[truckcrane]=qt-app-truckcrane
ARCH[grabber]=arm64;       BOARD[grabber]=rk3568-s962;   CRATE[grabber]=qt-app-grabber
ARCH[reachstacker]=arm64;  BOARD[reachstacker]=rk3568-s962; CRATE[reachstacker]=qt-app-reachstacker
ALL_PRODUCTS="folding loader truckcrane grabber reachstacker"

PRODUCT=""; SKIP_FLASH=0; SKIP_VERIFY=0; DRY_RUN=0; CUSTOM=""; YES=0
BOOT_SEL=""; STRATEGY="auto"; LIST_BOOT=0
while [ $# -gt 0 ]; do
	case "$1" in
		--product|-p)   PRODUCT="${2:?--product 需要参数}"; shift 2 ;;
		--custom|-c)    CUSTOM="${2:?--custom 需要参数}"; shift 2 ;;
		--boot)         BOOT_SEL="${2:?--boot 需要变体名或文件名}"; shift 2 ;;
		--strategy)     STRATEGY="${2:?--strategy 需要 auto|partition|update}"; shift 2 ;;
		--list-boot)    LIST_BOOT=1; shift ;;
		--skip-flash)   SKIP_FLASH=1; shift ;;
		--skip-verify)  SKIP_VERIFY=1; shift ;;
		--dry-run|-n)   DRY_RUN=1; shift ;;
		--yes|-y)       YES=1; shift ;;
		--list)         printf '%s\n' $ALL_PRODUCTS; exit 0 ;;
		-h|--help)      sed -n '2,29p' "$0"; exit 0 ;;
		*)              die "未知参数: $1" 1 ;;
	esac
done
case "$STRATEGY" in auto|partition|update) ;; *) die "非法 --strategy '$STRATEGY' (auto|partition|update)" 1 ;; esac

# ---- boot 变体清单解析 (bash/awk, 不引第三方依赖) ----
toml_get() {   # $1=file $2=section $3=key
	[ -f "$1" ] || return 0
	awk -v sec="$2" -v key="$3" '
		{ line=$0; sub(/\r$/, "", line) }
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*\[/ {
			s=line; sub(/^[[:space:]]*\[/, "", s); sub(/\].*/, "", s); gsub(/[[:space:]]/, "", s)
			cur=s; next
		}
		cur==sec {
			k=line; sub(/=.*/, "", k); gsub(/[[:space:]]/, "", k)
			if (k != key) next
			v=line; sub(/^[^=]*=[[:space:]]*/, "", v)
			if (v ~ /^"/) { sub(/^"/, "", v); sub(/".*/, "", v) }
			else if (v ~ /^'\''/) { sub(/^'\''/, "", v); sub(/'\''.*/, "", v) }
			else { sub(/[[:space:]]*#.*/, "", v); sub(/[[:space:]]+$/, "", v) }
			print v; exit
		}
	' "$1"
}

variants_default() { toml_get "$1" "" "default"; }
variants_get()     { toml_get "$1" "variants.$2" "$3"; }
variants_names() {
	[ -f "$1" ] || return 0
	awk '
		{ line=$0; sub(/\r$/, "", line) }
		/^[[:space:]]*\[[[:space:]]*variants\./ {
			s=line; sub(/^[[:space:]]*\[[[:space:]]*variants\./, "", s); sub(/\].*/, "", s)
			gsub(/[[:space:]]/, "", s); print s
		}
	' "$1"
}
variants_find_by_file() {   # $1=file $2=file-name -> 变体名
	local vf="$1" want="$2" n
	for n in $(variants_names "$vf"); do
		[ "$(variants_get "$vf" "$n" file)" = "$want" ] && { printf '%s\n' "$n"; return 0; }
	done
	return 1
}
variants_available() {
	local vf="$1" n out=""
	[ -f "$vf" ] || { echo "无 boot-variants.toml"; return 0; }
	for n in $(variants_names "$vf"); do
		out="${out:+$out, }$n ($(variants_get "$vf" "$n" file))"
	done
	echo "${out:-无}"
}


[ -n "$PRODUCT" ] || [ "$LIST_BOOT" = "1" ] || die "必须指定 --product <$(echo $ALL_PRODUCTS | tr ' ' '|')>"
if [ -n "$PRODUCT" ]; then
	[ -n "${ARCH[$PRODUCT]:-}" ] || die "非法产品 '$PRODUCT';可用: $ALL_PRODUCTS"
fi

run() {
	if [ "$DRY_RUN" = "1" ]; then echo "  [dry-run] $*"; else "$@"; fi
}
run_sh() {
	if [ "$DRY_RUN" = "1" ]; then echo "  [dry-run] adb shell $*"; else adb shell "$@" </dev/null; fi
}

# ---- 烧录计划 helpers (与主仓 scripts/flash-firmware.sh 同规则) ----
parse_parameter() {   # $1=parameter.txt -> PART_NAMES/PART_SIZES/PART_OFFSETS
	local ptf="$1" line mtd item name size offset
	local -a items=()
	[ -f "$ptf" ] || die "缺少 parameter.txt: $ptf" 2
	line="$(grep -m1 'mtdparts=' "$ptf" 2>/dev/null || true)"
	[ -n "$line" ] || die "parameter.txt 中未找到 mtdparts 分区定义: $ptf" 2
	mtd="${line#*mtdparts=}"; mtd="${mtd%%[[:space:]]*}"
	mtd="${mtd#:}"; [ -n "$mtd" ] || die "parameter.txt 中 mtdparts 为空: $ptf" 2
	PART_NAMES=(); PART_SIZES=(); PART_OFFSETS=()
	IFS=',' read -r -a items <<<"$mtd"
	for item in "${items[@]}"; do
		item="${item%$'\r'}"
		if [[ "$item" =~ ^([^@]+)@([^(]+)\(([^)]+)\)$ ]]; then
			size="${BASH_REMATCH[1]}"; offset="${BASH_REMATCH[2]}"; name="${BASH_REMATCH[3]}"
			name="${name%%:*}"
			PART_SIZES+=("$size"); PART_OFFSETS+=("$offset"); PART_NAMES+=("$name")
		else
			die "无法解析分区项: $item (parameter.txt: $ptf)" 2
		fi
	done
	[ "${#PART_NAMES[@]}" -gt 0 ] || die "parameter.txt 未解析到任何分区: $ptf" 2
}

partition_flag() {
	case "$1" in
	parameter) printf '%s' '-p' ;;
	uboot) printf '%s' '-u' ;;
	boot) printf '%s' '-b' ;;
	recovery) printf '%s' '-r' ;;
	misc) printf '%s' '-m' ;;
	trust) printf '%s' '-t' ;;
	kernel) printf '%s' '-k' ;;
	system) printf '%s' '-s' ;;
	resource) printf '%s' '-re' ;;
	*) printf '%s' "-$1" ;;
	esac
}

boot_lookup_path() {   # $1=file -> 镜像路径 (镜像目录优先, 兼容板型目录)
	local file="$1" c
	for c in "$img_dir/$file" "$bdir/$file"; do
		[ -f "$c" ] && { printf '%s\n' "$c"; return 0; }
	done
	return 1
}

boot_md5_lookup() {   # $1=file -> md5sum.txt 中登记的 md5
	local file="$1" f="$BOOT_SUMS_FILE"
	[ -n "$f" ] && [ -f "$f" ] || return 0
	awk -v n="$file" '$2 == n { print $1; exit }' "$f" | tr -d '\r'
}

validate_boot_variant() {   # $1=变体名(可空) $2=镜像文件名
	local name="$1" file="$2" path want got m5 sha got_sha
	path="$(boot_lookup_path "$file" || true)"
	[ -n "$path" ] || die "boot 镜像不存在: $file；可用变体: $(variants_available "$var_file")" 2
	want="$(boot_md5_lookup "$file" || true)"
	[ -n "$want" ] || die "boot 镜像未在 md5sum.txt 登记: $file（拒绝烧录未登记镜像）；可用变体: $(variants_available "$var_file")" 2
	got="$(md5sum "$path" | awk '{print $1}')"
	[ "$got" = "$want" ] || die "boot 镜像 md5 不匹配: $file（实际 $got / 期望 $want）" 2
	if [ -n "$name" ]; then
		m5="$(variants_get "$var_file" "$name" md5)"
		sha="$(variants_get "$var_file" "$name" sha256)"
		[ -n "$m5" ] || die "boot 变体清单 [$name] 缺少 md5 字段: $var_file" 2
		[ -n "$sha" ] || die "boot 变体清单 [$name] 缺少 sha256 字段: $var_file" 2
		[ "$got" = "$m5" ] || die "boot 变体清单 md5 不符: $name ($file) 实际 $got / 期望 $m5" 2
		got_sha="$(sha256sum "$path" | awk '{print $1}')"
		[ "$got_sha" = "$sha" ] || die "boot 变体清单 sha256 不符: $name ($file) 实际 $got_sha / 期望 $sha" 2
	fi
	BOOT_NAME="$name"; BOOT_FILE="$file"; BOOT_PATH="$path"
}

resolve_boot() {   # 使用 globals: BOOT_SEL var_file fw_manifest img_dir bdir manifest_boot
	local sel="$BOOT_SEL" dname dfile name file c
	BOOT_SUMS_FILE=""
	if [ -f "$img_dir/md5sum.txt" ]; then BOOT_SUMS_FILE="$img_dir/md5sum.txt"
	elif [ -f "$bdir/md5sum.txt" ]; then BOOT_SUMS_FILE="$bdir/md5sum.txt"; fi
	if [ -n "$sel" ]; then
		case "$sel" in
		/*|*/*|*\\*|*..*)
			die "非法 --boot '$sel': 只接受变体名或文件名（不接受路径、/、\\、..）；可用变体: $(variants_available "$var_file")" 1 ;;
		esac
		if [ -f "$var_file" ]; then
			file="$(variants_get "$var_file" "$sel" file)"
			if [ -n "$file" ]; then
				name="$sel"
			else
				name="$(variants_find_by_file "$var_file" "$sel" || true)"
				[ -n "$name" ] && file="$(variants_get "$var_file" "$name" file)"
			fi
			[ -n "$name" ] && [ -n "$file" ] || die "未知 boot 变体 '$sel'；可用变体: $(variants_available "$var_file")" 1
			validate_boot_variant "$name" "$file"
		else
			validate_boot_variant "" "$sel"
		fi
		return 0
	fi
	if [ -f "$var_file" ]; then
		dname="$(variants_default "$var_file")"
		[ -n "$dname" ] || die "boot 变体清单缺少 default: $var_file" 2
		dfile="$(variants_get "$var_file" "$dname" file)"
		[ -n "$dfile" ] || die "boot 变体清单 default='$dname' 缺少 file 字段: $var_file" 2
		validate_boot_variant "$dname" "$dfile"
	else
		for c in ${manifest_boot:+"$manifest_boot"} boot_emmc.img boot.img boot_nand.img; do
			if [ -f "$img_dir/$c" ] || [ -f "$bdir/$c" ]; then
				validate_boot_variant "" "$c"
				return 0
			fi
		done
		die "未找到 boot 镜像（候选: ${manifest_boot:+$manifest_boot }boot_emmc.img boot.img boot_nand.img）" 2
	fi
}

readback_boot_and_verify() {   # $1=工具 $2=boot 镜像 $3=起始扇区 $4=镜像回读扇区数
	local tool="$1" img="$2" start="$3" secs="$4" src dst tmp
	src="$(sha256sum "$img" | awk '{print $1}')"
	tmp="$(mktemp "${TMPDIR:-/tmp}/rk-boot.XXXXXX")" || die "无法创建回读临时文件" 2
	if ! "$tool" RL "$start" "$secs" "$tmp" >/dev/null 2>&1; then
		rm -f "$tmp"
		die "boot 分区回读失败: upgrade_tool RL $start $secs（开始扇区来自 parameter.txt）" 2
	fi
	dst="$(sha256sum "$tmp" | awk '{print $1}')"
	rm -f "$tmp"
	if [ "$src" != "$dst" ]; then
		die "boot 分区回读 sha256 不一致: 实际 $dst / 期望 $src (RL $start $secs, 镜像 $(basename "$img"))" 2
	fi
	ok "✓ boot 分区回读校验通过: $(basename "$img") (sha256 $dst)"
}

# ---- --list-boot ----
if [ "$LIST_BOOT" = "1" ]; then
	if [ -n "$PRODUCT" ]; then
		[ -n "${BOARD[$PRODUCT]:-}" ] || die "非法产品 '$PRODUCT';可用: $ALL_PRODUCTS" 1
		boards=("${BOARD[$PRODUCT]}")
	else
		boards=()
		for f in "$REPO_ROOT"/flash/*/boot-variants.toml; do
			[ -f "$f" ] || continue
			boards+=("$(basename "$(dirname "$f")")")
		done
	fi
	for b in "${boards[@]}"; do
		vf="$REPO_ROOT/flash/$b/boot-variants.toml"
		[ -f "$vf" ] || die "flash/$b 没有 boot-variants.toml" 1
		dn="$(variants_default "$vf")"
		echo "板型 $b boot 变体 (default: $dn):"
		for n in $(variants_names "$vf"); do
			f="$(variants_get "$vf" "$n" file)"
			mark=""; [ "$n" = "$dn" ] && mark=" [default]"
			echo "  $n  $f$mark  $(variants_get "$vf" "$n" description)"
		done
	done
	exit 0
fi

[ -n "$PRODUCT" ] || die "必须指定 --product <$(echo $ALL_PRODUCTS | tr ' ' '|')>"
arch="${ARCH[$PRODUCT]}"; board="${BOARD[$PRODUCT]}"; crate="${CRATE[$PRODUCT]}"
dest="$REPO_ROOT/products/$PRODUCT-$arch"
art="$ARTIFACTS/products/$PRODUCT-$arch"

echo "=================================================================="
echo " 出厂部署: $PRODUCT ($arch / $board)"
echo " 设备目录: $DEVICE_DIR"
[ "$DRY_RUN" = "1" ] && echo " *** DRY-RUN 模式，不改动任何东西 ***"
echo "=================================================================="

# ---- 1 校验制品 ----
step "[1/7] 校验制品 (sha256)"
if [ "$SKIP_VERIFY" = "1" ]; then
	warn "跳过校验 (--skip-verify)"
else
	[ -d "$art" ] || die "缺少制品目录 $art — 先跑 ./deploy/lib/sync.sh" 1
	[ -f "$ARTIFACTS/MANIFEST.sha256" ] || die "缺少制品清单 $ARTIFACTS/MANIFEST.sha256 — 先跑 ./deploy/lib/sync.sh" 1
	if [ "$DRY_RUN" = "1" ]; then
		echo "  [dry-run] ./deploy/lib/sync.sh --verify"
	else
		bash "$SCRIPT_DIR/lib/sync.sh" --verify >/dev/null || die "制品校验失败 — 重新跑 ./deploy/lib/sync.sh" 1
	fi
	ok "制品校验通过"
fi

# ---- 2 选产品 + 板型 ----
step "[2/7] 产品 $PRODUCT / 板型 $board / 架构 $arch"
[ -f "$REPO_ROOT/flash/$board/manifest.toml" ] || die "缺少固件清单 flash/$board/manifest.toml" 1
ok "固件清单: flash/$board/manifest.toml"

# ---- 3 烧录 ----
step "[3/7] 校验 md5 + 烧录固件"
if [ "$SKIP_FLASH" = "1" ]; then
	warn "跳过烧录 (--skip-flash)"
else
	[ "$DRY_RUN" = "1" ] || command -v adb >/dev/null || die "需要 adb (Android platform-tools)" 2
	fw_manifest="$REPO_ROOT/flash/$board/manifest.toml"
	var_file="$REPO_ROOT/flash/$board/boot-variants.toml"
	bdir="$REPO_ROOT/flash/$board"
	manifest_boot="$(toml_get "$fw_manifest" flash boot)"

	# boot 变体清单存在时: manifest [flash].boot 不再是更高优先级的缺省, 只做一致性校验
	if [ -f "$var_file" ]; then
		dname="$(variants_default "$var_file")"
		[ -n "$dname" ] || die "boot 变体清单缺少 default: $var_file" 2
		dfile="$(variants_get "$var_file" "$dname" file)"
		[ -n "$dfile" ] || die "boot 变体清单 default='$dname' 缺少 file 字段: $var_file" 2
		if [ -n "$manifest_boot" ] && [ "$manifest_boot" != "$dname" ] && [ "$manifest_boot" != "$dfile" ]; then
			die "flash/$board/manifest.toml [flash].boot='$manifest_boot' 与 boot-variants.toml default='$dname' ($dfile) 不一致；请修改其中一处使其一致" 2
		fi
	fi

	# 策略: --strategy auto -> manifest [flash].strategy -> 按架构推断 (rk3506 manifest=partition)
	strategy="$STRATEGY"
	if [ "$strategy" = "auto" ]; then
		manifest_strategy="$(toml_get "$fw_manifest" flash strategy)"
		if [ -n "$manifest_strategy" ]; then
			strategy="$manifest_strategy"
		elif [ "$arch" = "arm64" ]; then
			strategy="update"
		else
			strategy="partition"
		fi
	fi
	case "$strategy" in partition|update) ;; *) die "非法烧录策略 '$strategy' (auto|partition|update)" 1 ;; esac
	echo "  烧录策略: $strategy"

	tool="$REPO_ROOT/tools/linux/upgrade_tool"
	[ -x "$tool" ] || die "缺少 $tool" 2
	img_sub="$(toml_get "$fw_manifest" image dir)"
	[ -n "$img_sub" ] || img_sub="image"
	img_dir="$ARTIFACTS/flash/$board/$img_sub"
	loader_name="$(toml_get "$fw_manifest" flash loader)"
	[ -n "$loader_name" ] || loader_name="MiniLoaderAll.bin"
	loader_bin="$img_dir/$loader_name"
	[ -f "$loader_bin" ] || loader_bin="$ARTIFACTS/flash/$board/$loader_name"
	img="$ARTIFACTS/flash/$board/update.img"
	BOOT_NAME=""; BOOT_FILE=""; BOOT_PATH=""

	if [ "$strategy" = "update" ]; then
		if [ "$arch" = "arm64" ] && [ -n "$BOOT_SEL" ]; then
			die "ARM64 板不支持 boot 变体 (--boot '$BOOT_SEL')" 1
		fi
		if [ -n "$BOOT_SEL" ]; then
			resolve_boot
			if [ -f "$var_file" ]; then
				dname="$(variants_default "$var_file")"
				if [ "$BOOT_NAME" != "$dname" ]; then
					die "整包模式只允许缺省 boot 变体: --boot '$BOOT_SEL' 对应 '$BOOT_FILE'，default='$dname'；整包 update.img 装的是厂家原版 boot，不按变体清单" 1
				fi
			else
				legacy_default="${manifest_boot:-boot_emmc.img}"
				[ "$BOOT_FILE" = "$legacy_default" ] || die "整包模式只允许缺省 boot 变体: --boot '$BOOT_SEL' 对应 '$BOOT_FILE'，缺省='$legacy_default'" 1
			fi
		fi
		warn "整包 update.img 装的是厂家原版 boot，不按变体清单"
		[ -f "$img" ] || die "缺少固件 $img — 先跑 ./deploy/lib/sync.sh --only flash" 2
		md5_want="$(toml_get "$fw_manifest" image md5)"
		if [ -n "$md5_want" ]; then
			md5_got="$(md5sum "$img" | awk '{print $1}')"
			[ "$md5_got" = "$md5_want" ] || die "md5 不匹配: 期望 $md5_want 实际 $md5_got" 2
			ok "md5 校验通过"
		fi
		if [ "$arch" = "arm64" ]; then
			echo "  → adb reboot loader; upgrade_tool uf update.img"
			run_sh "reboot loader" || true
			[ "$DRY_RUN" = "1" ] || sleep 8
			run "$tool" uf "$img"
		else
			[ -f "$loader_bin" ] || die "缺少 $loader_bin — 先跑 ./deploy/lib/sync.sh --only flash" 2
			warn "ARM32 只有 maskrom 模式: 请断电重上电 (或按住 maskrom 键) 让板子进入 maskrom"
			if [ "$YES" != "1" ] && [ "$DRY_RUN" != "1" ]; then
				read -r -p "  板子已进入 maskrom? [y/N] " a
				[ "$a" = "y" ] || die "用户取消" 2
			fi
			run "$tool" db "$loader_bin"
			run "$tool" uf "$img"
		fi
	else
		# ---- partition: 按 parameter.txt 逐分区写入 (一次 maskrom 完成) ----
		resolve_boot
		param_src=""
		for c in "$REPO_ROOT/flash/$board/parameter.txt" "$img_dir/parameter.txt" "$bdir/parameter.txt"; do
			[ -f "$c" ] && { param_src="$c"; break; }
		done
		[ -n "$param_src" ] || die "缺少 parameter.txt (flash/$board 或制品 flash/$board/image)" 2
		parse_parameter "$param_src"

		P_NAMES=(); P_FLAGS=(); P_FILES=(); P_PATHS=()
		b_idx=""
		for idx in "${!PART_NAMES[@]}"; do
			name="${PART_NAMES[$idx]}"
			case "$name" in
			parameter)
				if [ -f "$img_dir/parameter.txt" ]; then p="$img_dir/parameter.txt"; else p="$param_src"; fi
				f="parameter.txt"
				;;
			boot)
				p="$BOOT_PATH"; f="$BOOT_FILE"
				;;
			*)
				p="$img_dir/$name.img"; f="$name.img"
				[ -f "$p" ] || p="$bdir/$name.img"
				[ -f "$p" ] || die "缺少分区镜像 $img_dir/$name.img — 先跑 ./deploy/lib/sync.sh --only flash" 2
				;;
			esac
			flag="$(partition_flag "$name")"
			psize="${PART_SIZES[$idx]}"
			if [ "$psize" != "-" ]; then
				bytes="$(stat -c '%s' "$p")"
				[ "$bytes" -le $((psize * 512)) ] || die "镜像 $f ($bytes B) 超过分区 $name 大小 ($((psize * 512)) B)" 2
			fi
			P_NAMES+=("$name"); P_FLAGS+=("$flag"); P_FILES+=("$f"); P_PATHS+=("$p")
			[ "$name" = "boot" ] && b_idx="$idx"
		done
		[ -n "$b_idx" ] || die "parameter.txt 中没有 boot 分区" 2
		boot_start="${PART_OFFSETS[$b_idx]}"
		boot_part_size="${PART_SIZES[$b_idx]}"
		[ -n "$boot_start" ] && [ "$boot_start" != "-" ] || die "无法从 parameter.txt 获得 boot 起始扇区" 2
		boot_img_bytes="$(stat -c '%s' "$BOOT_PATH")"
		boot_secs=$(( (boot_img_bytes + 511) / 512 ))
		[ -f "$loader_bin" ] || die "缺少 $loader_bin — 先跑 ./deploy/lib/sync.sh --only flash" 2

		if [ "$DRY_RUN" = "1" ]; then
			echo "  → 分区烧录计划 (parameter.txt: $param_src)"
			echo "    upgrade_tool db $loader_name"
			for i in "${!P_NAMES[@]}"; do
				echo "    upgrade_tool di ${P_FLAGS[$i]} ${P_FILES[$i]}"
			done
			echo "    upgrade_tool RL $boot_start $boot_secs <tmp>  # boot 回读校验 (起始扇区来自 parameter.txt, 镜像 ${boot_secs} 扇区 / 分区 ${boot_part_size} 扇区)"
			echo "    upgrade_tool rd"
		else
			warn "ARM32 只有 maskrom 模式: 请断电重上电 (或按住 maskrom 键) 让板子进入 maskrom"
			if [ "$YES" != "1" ]; then
				read -r -p "  板子已进入 maskrom? [y/N] " a
				[ "$a" = "y" ] || die "用户取消" 2
			fi
			"$tool" db "$loader_bin" || die "upgrade_tool db 失败: $loader_bin" 2
			for i in "${!P_NAMES[@]}"; do
				"$tool" di "${P_FLAGS[$i]}" "${P_PATHS[$i]}" || die "烧录分区 ${P_NAMES[$i]} 失败: upgrade_tool di ${P_FLAGS[$i]} ${P_FILES[$i]}" 2
			done
			readback_boot_and_verify "$tool" "$BOOT_PATH" "$boot_start" "$boot_secs"
			"$tool" rd >/dev/null 2>&1 || warn "rd 未成功返回, 设备可能已自行复位"
		fi
	fi
	ok "烧录完成"
fi

# ---- 4 出厂擦除 ----
step "[4/7] 出厂擦除 (purge-data)"
if [ "$arch" = "arm32" ]; then data_dir="$DATA_DIR_arm32"; else data_dir="$DATA_DIR_arm64"; fi
run_sh "killall $crate 2>/dev/null || true"
run_sh "rm -rf $DEVICE_DIR/config $DEVICE_DIR/lib $DEVICE_DIR/plugins $DEVICE_DIR/qml_modules $DEVICE_DIR/fonts"
run_sh "rm -rf $data_dir"
run_sh "mkdir -p $DEVICE_DIR $data_dir"
ok "已清空设备部署目录与数据目录"

# ---- 5 推产品文件 ----
step "[5/7] 推产品文件 (运行时 + 出厂配置 + 最小 USB 包)"
[ -d "$art/runtime" ] || die "缺少运行时 $art/runtime — 先跑 ./deploy/lib/sync.sh" 3
run_sh "mkdir -p $DEVICE_DIR/lib $DEVICE_DIR/plugins $DEVICE_DIR/qml_modules $DEVICE_DIR/fonts $DEVICE_DIR/config"
for d in lib plugins qml_modules fonts; do
	[ -d "$art/runtime/$d" ] || continue
	run adb push "$art/runtime/$d/." "$DEVICE_DIR/$d/"
done
run adb push "$art/runtime/$crate" "$DEVICE_DIR/$crate"
run_sh "chmod +x $DEVICE_DIR/$crate"
# 出厂配置: 逐文件推送（禁止目录级 rm -rf，见 ADR-013）
if [ -d "$dest/config" ]; then
	while IFS= read -r f; do
		rel="${f#$dest/config/}"
		run_sh "mkdir -p $DEVICE_DIR/config/$(dirname "$rel")"
		run_sh "rm -f $DEVICE_DIR/config/$rel"
		run adb push "$f" "$DEVICE_DIR/config/$rel"
	done < <(find "$dest/config" -type f | sort)
fi
# 最小 USB 升级包 → 设备侧备份一份（现场可直接拷 U 盘）
if [ -f "$art/usb/upgrade.tar.gz" ]; then
	run adb push "$art/usb/upgrade.tar.gz" "$DEVICE_DIR/upgrade.tar.gz"
	ok "最小 USB 升级包已随包落地 (upgrade.tar.gz)"
fi
ok "产品文件推送完成"

# ---- 6 覆盖 custom ----
step "[6/7] 覆盖产品自定义 (公司 / APN / MQTT)"
if [ -n "$CUSTOM" ]; then
	custom_dir="$REPO_ROOT/custom/$CUSTOM"
	[ -d "$custom_dir" ] || die "缺少 custom 目录: $custom_dir" 3
	if [ -d "$custom_dir/config" ]; then
		while IFS= read -r f; do
			rel="${f#$custom_dir/config/}"
			run_sh "mkdir -p $DEVICE_DIR/config/$(dirname "$rel")"
			run_sh "rm -f $DEVICE_DIR/config/$rel"
			run adb push "$f" "$DEVICE_DIR/config/$rel"
		done < <(find "$custom_dir/config" -type f | sort)
	fi
	if [ -f "$custom_dir/apn" ]; then
		apn="$(tr -d '[:space:]' < "$custom_dir/apn")"
		run_sh "echo '$apn' > /etc/ec200a-apn"
		ok "APN: $apn"
	fi
	ok "custom/$CUSTOM 已覆盖"
else
	warn "未指定 --custom <客户代号>，保持出厂默认 (公司=见 config/shared/system/company.toml, APN=mobile)"
fi

# ---- 7 自启 + 验收 ----
step "[7/7] 装自启 + 冷启动验收"
if [ "$arch" = "arm32" ]; then
	init_src="$SCRIPT_DIR/device/pre_init-S10qt-app-$PRODUCT"
	[ -f "$init_src" ] || die "缺少 $init_src" 3
	run adb push "$init_src" "/etc/init.d/pre_init/S10qt-app-$PRODUCT"
	run_sh "chmod +x /etc/init.d/pre_init/S10qt-app-$PRODUCT"
	[ -f "$SCRIPT_DIR/device/S98ec200a" ] && {
		run adb push "$SCRIPT_DIR/device/S98ec200a" "/etc/init.d/S98ec200a"
		run_sh "chmod +x /etc/init.d/S98ec200a"
	}
else
	launch="$SCRIPT_DIR/device/kiosk-launch-$PRODUCT.sh"
	[ -f "$launch" ] || die "缺少 $launch" 3
	run adb push "$launch" "$DEVICE_DIR/kiosk-launch.sh"
	run_sh "chmod +x $DEVICE_DIR/kiosk-launch.sh"
	run adb push "$SCRIPT_DIR/device/S49weston" "/etc/init.d/S49weston"
	run_sh "chmod +x /etc/init.d/S49weston"
	run_sh "mv /etc/init.d/S50launcher /etc/init.d/K50launcher 2>/dev/null || true"
fi
run_sh "sync"

if [ "$DRY_RUN" = "1" ]; then
	echo; echo "  [dry-run] adb reboot && 等待首帧"
	exit 0
fi

echo "  重启设备并等待首帧…"
adb reboot </dev/null
sleep 45
for i in $(seq 1 12); do
	if adb shell "pidof $crate" </dev/null >/dev/null 2>&1; then
		ok "冷启动验收通过: $crate 已运行 (PID $(adb shell "pidof $crate" </dev/null | tr -d '\r'))"
		echo
		ok "=== 出厂部署完成: $PRODUCT ($arch) ==="
		exit 0
	fi
	sleep 10
done
die "冷启动验收失败: 60s 内未见 $crate 进程 (查 $DEVICE_DIR/startup.log)" 4
