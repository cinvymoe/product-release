#!/bin/bash
# 制品通道同步 — 从内网 NAS 拉取大文件 (update.img / 产品运行时 / USB 升级包)
#
# 用法:
#   ./deploy/lib/sync.sh                      # 缺省: 固件 + 各产品当前文件 (跳过 usb/ 下历史 tag 目录)
#   ./deploy/lib/sync.sh --tag v1.2.3         # 额外/只同步该 tag 的历史目录
#   ./deploy/lib/sync.sh --all-tags           # 全量 (含所有历史 tag 目录)
#   ./deploy/lib/sync.sh --only flash         # 只同步固件
#   ./deploy/lib/sync.sh --only products      # 只同步产品运行时/当前文件
#   ./deploy/lib/sync.sh --list               # 只列清单, 不下载
#   ./deploy/lib/sync.sh --verify             # 按同一选择范围只校验本地已有文件的 sha256
#
# 制品来源 (优先级从高到低):
#   1. $ARTIFACTS_URL         —— http(s)://host:8080/product-release / //host/share / file:///mnt/nas
#   2. $ARTIFACTS_MOUNT       —— 已挂载的本地路径, 如 /mnt/nas/product-release
#   3. 仓库内 artifacts/nas.conf 的 ARTIFACTS_URL (交付端可改成本地地址)
#   4. (全无) 内置默认        —— http://192.168.110.96:8080/product-release (内网, 匿名只读)
#
# 为什么默认走 HTTP 而不是 SMB: Windows 10 1709+/11 默认 AllowInsecureGuestAuth=0,
# 客户端直接拒绝匿名 SMB 来宾访问 ("组织的安全策略阻止未经身份验证的来宾访问"), 服务端无法绕过。
# HTTP 与 SMB 两条通道都可用, 数据是同一份目录。
#
# 校验: artifacts/MANIFEST.sha256 逐行 "<sha256>  <相对路径>", 与 rsync/scp 后实测比对。
# 同步行为 (HTTP): 远端文件更新后跑一次就对 —— 已有本地文件先尝试续传 (curl -C -) 到
#   <文件>.part 临时文件并校验 sha256; 校验不过自动删临时文件、不带 -C - 整份重下一次再校验,
#   通过后原子改名到位; 仍不过报「下载后 sha256 校验失败」并以退出码 3 退出 (最多重下一次, 不无限重试)。
# 自检: bash deploy/lib/sync-selftest.sh  (临时骨架 + 127.0.0.1 假制品服务, 不碰真 artifacts/、不联网)
# 退出码: 0 成功 / 1 参数或清单错误 / 2 下载失败 / 3 校验失败

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ARTIFACTS_DIR="$REPO_ROOT/artifacts"
MANIFEST="$ARTIFACTS_DIR/MANIFEST.sha256"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info() { echo -e "${YELLOW}$*${NC}"; }
ok()   { echo -e "${GREEN}$*${NC}"; }
die()  { echo -e "${RED}错误: $1${NC}" >&2; exit "${2:-1}"; }

ONLY=""
LIST_ONLY=0
VERIFY_ONLY=0
TAG=""
ALL_TAGS=0
while [ $# -gt 0 ]; do
	case "$1" in
		--only)     ONLY="${2:?--only 需要参数 flash|products}"; shift 2 ;;
		--tag)      TAG="${2:?--tag 需要参数 vX.Y.Z}"; shift 2 ;;
		--all-tags) ALL_TAGS=1; shift ;;
		--list)     LIST_ONLY=1; shift ;;
		--verify)   VERIFY_ONLY=1; shift ;;
		-h|--help) sed -n '2,29p' "$0"; exit 0 ;;
		*) die "未知参数: $1" 1 ;;
	esac
done
case "$ONLY" in
	""|flash|products) ;;
	*) die "--only 只支持 flash|products: $ONLY" 1 ;;
esac
if [ -n "$TAG" ] && [ "$ALL_TAGS" -eq 1 ]; then
	die "--tag 与 --all-tags 不能同时使用" 1
fi

# ---- 来源解析 ----
NAS_CONF="$REPO_ROOT/artifacts/nas.conf"
if [ -z "${ARTIFACTS_URL:-}" ] && [ -z "${ARTIFACTS_MOUNT:-}" ] && [ -f "$NAS_CONF" ]; then
	# shellcheck disable=SC1090
	. "$NAS_CONF"
fi

# 内网默认制品通道 —— 全新 clone 未做任何配置时也能直接 sync。
# 覆盖优先级: ARTIFACTS_MOUNT > ARTIFACTS_URL > artifacts/nas.conf > 本默认值
DEFAULT_ARTIFACTS_URL="http://192.168.110.96:8080/product-release"
if [ -z "${ARTIFACTS_URL:-}" ] && [ -z "${ARTIFACTS_MOUNT:-}" ]; then
	ARTIFACTS_URL="$DEFAULT_ARTIFACTS_URL"
	info "未指定制品来源, 使用默认制品通道: $ARTIFACTS_URL"
fi

SRC=""
if [ -n "${ARTIFACTS_MOUNT:-}" ]; then
	SRC="$ARTIFACTS_MOUNT"
elif [ -n "${ARTIFACTS_URL:-}" ]; then
	case "$ARTIFACTS_URL" in
		file://*) SRC="${ARTIFACTS_URL#file://}" ;;
		http://*|https://*) SRC="$ARTIFACTS_URL" ;;  # 走 curl 分支
		/*)       SRC="$ARTIFACTS_URL" ;;
		smb://*|//*) SRC="$ARTIFACTS_URL" ;;  # 走 smbclient 分支
		*) die "ARTIFACTS_URL 协议不支持: $ARTIFACTS_URL (支持 http(s):// / file:// 本地路径 / smb:// / //host/share)" 1 ;;
	esac
fi

[ -n "$SRC" ] || die "未配置制品来源。设置 ARTIFACTS_URL 或 ARTIFACTS_MOUNT, 或写 artifacts/nas.conf" 1

[ -f "$MANIFEST" ] || die "缺少清单 $MANIFEST (由构建机 make release-stage 生成)" 1

# ---- 清单筛选 ----
mapfile -t LINES < <(grep -v '^\s*#' "$MANIFEST" | grep -v '^\s*$')
[ "${#LINES[@]}" -gt 0 ] || die "清单为空: $MANIFEST" 1

# usb/ 下的历史 tag 目录形如 products/<product>-<arch>/usb/<product>-<arch>-<tag>/...
# 当前文件直接位于 usb/ 根 (upgrade.tar.gz / upgrade.sha256 / manifest.json)。
is_usb_tag_path() {
	local path="$1"
	[[ "$path" =~ ^products/[^/]+/usb/[^/]+/ ]]
}

match_tag_path() {   # $1=path $2=tag；接受 vX.Y.Z 也接受完整目录名 <product>-<arch>-vX.Y.Z
	local path="$1" tag="$2" prod dir
	[[ "$path" =~ ^products/([^/]+)/usb/([^/]+)/ ]] || return 1
	prod="${BASH_REMATCH[1]}"; dir="${BASH_REMATCH[2]}"
	[ "$dir" = "$tag" ] && return 0
	[ "$dir" = "$prod-$tag" ] && return 0
	[[ "$dir" == *-"$tag" ]] && return 0
	return 1
}

selected=()
for line in "${LINES[@]}"; do
	path="${line#*  }"
	case "$ONLY" in
		flash)    [[ "$path" == flash/* ]] || continue ;;
		products) [[ "$path" == products/* ]] || continue ;;
	esac
	if [ -n "$TAG" ]; then
		match_tag_path "$path" "$TAG" || continue
	elif [ "$ALL_TAGS" -eq 0 ]; then
		is_usb_tag_path "$path" && continue
	fi
	selected+=("$line")
done

if [ "$LIST_ONLY" -eq 1 ]; then
	printf '%s\n' "${selected[@]}"
	exit 0
fi

[ "${#selected[@]}" -gt 0 ] || die "清单中没有匹配选择范围 (--only=${ONLY:-all} --tag=${TAG:-none} --all-tags=$ALL_TAGS) 的条目" 1

# ---- 校验 ----
verify_one() {
	local want="$1" rel="$2" local_path="$ARTIFACTS_DIR/$rel"
	[ -f "$local_path" ] || { echo "缺失: $rel"; return 1; }
	local got
	got=$(sha256sum "$local_path" | awk '{print $1}')
	[ "$got" = "$want" ] || { echo "不匹配: $rel (期望 $want, 实际 $got)"; return 1; }
	return 0
}

if [ "$VERIFY_ONLY" -eq 1 ]; then
	fail=0
	for line in "${selected[@]}"; do
		want="${line%%  *}"; rel="${line#*  }"
		verify_one "$want" "$rel" || fail=1
	done
	if [ "$fail" -eq 0 ]; then ok "✓ 全部 ${#selected[@]} 个文件校验通过"; exit 0; fi
	die "校验失败" 3
fi

# ---- 下载 ----
info "制品来源: $SRC"
info "待同步: ${#selected[@]} 个文件"
mkdir -p "$ARTIFACTS_DIR"

fail=0
if [[ "$SRC" == http://* || "$SRC" == https://* ]]; then
	command -v curl >/dev/null || die "需要 curl" 1
	base="${SRC%/}"
	checksum_fail=0
	for line in "${selected[@]}"; do
		want="${line%%  *}"; rel="${line#*  }"
		dest="$ARTIFACTS_DIR/$rel"
		part="$dest.part"
		if verify_one "$want" "$rel" >/dev/null 2>&1; then
			echo "  · $rel 已是最新"; continue
		fi
		mkdir -p "$(dirname "$dest")"
		rm -f "$part"
		# 首次尝试: 已有本地文件时拷到临时文件作为续传基底 (curl -C -)。
		# 远端换新后"旧前缀 + 新尾部"校验必然不过 -> 删临时文件整份重下一次。
		if [ -f "$dest" ]; then cp -f "$dest" "$part"; fi
		if curl -fS --retry 3 --retry-delay 2 -C - -o "$part" "$base/$rel" 2>/dev/null; then
			got="$(sha256sum "$part" 2>/dev/null | awk '{print $1}')"
			if [ "$got" = "$want" ]; then
				mv -f "$part" "$dest"
				echo "  ✓ $rel"
				continue
			fi
		fi
		# 续传/首次下载校验不过 (或 curl 失败, 如远端变短拿到 416):
		# 删临时文件, 不带 -C - 整份重下一次并再校验; 通过后原子改名到位。
		rm -f "$part"
		if curl -fS --retry 3 --retry-delay 2 -o "$part" "$base/$rel" 2>/dev/null; then
			got="$(sha256sum "$part" 2>/dev/null | awk '{print $1}')"
			if [ "$got" = "$want" ]; then
				mv -f "$part" "$dest"
				echo "  ✓ $rel"
				continue
			fi
			rm -f "$part" "$dest"
			echo "  ✗ $rel (下载后 sha256 校验失败)"
			checksum_fail=1
		else
			rm -f "$part"
			echo "  ✗ $rel"
			fail=1
		fi
	done
	[ "$fail" -eq 0 ] || die "部分文件下载失败" 2
	[ "$checksum_fail" -eq 0 ] || die "下载后 sha256 校验失败" 3
elif [[ "$SRC" == smb://* || "$SRC" == //* ]]; then
	command -v smbclient >/dev/null || die "需要 smbclient (apt install smbclient)" 1
	share="$SRC"; [ "${share#//}" = "$share" ] && share="//${SRC#smb://}"
	for line in "${selected[@]}"; do
		want="${line%%  *}"; rel="${line#*  }"
		if verify_one "$want" "$rel" >/dev/null 2>&1; then
			echo "  · $rel 已是最新"; continue
		fi
		mkdir -p "$ARTIFACTS_DIR/$(dirname "$rel")"
		if smbclient "$share" -N -c "get \"$rel\" \"$ARTIFACTS_DIR/$rel\"" >/dev/null 2>&1; then
			echo "  ✓ $rel"
		else
			echo "  ✗ $rel"; fail=1
		fi
	done
else
	[ -d "$SRC" ] || die "来源路径不存在: $SRC" 1
	for line in "${selected[@]}"; do
		want="${line%%  *}"; rel="${line#*  }"
		if verify_one "$want" "$rel" >/dev/null 2>&1; then
			echo "  · $rel 已是最新"; continue
		fi
		mkdir -p "$ARTIFACTS_DIR/$(dirname "$rel")"
		if rsync -a --partial "$SRC/$rel" "$ARTIFACTS_DIR/$rel"; then
			echo "  ✓ $rel"
		else
			echo "  ✗ $rel"; fail=1
		fi
	done
fi

[ "$fail" -eq 0 ] || die "部分文件下载失败" 2

# ---- 同步后校验 ----
fail=0
for line in "${selected[@]}"; do
	want="${line%%  *}"; rel="${line#*  }"
	verify_one "$want" "$rel" || fail=1
done
[ "$fail" -eq 0 ] || die "下载后 sha256 校验失败" 3

ok "✓ 制品已同步并校验 (${#selected[@]} 个文件)"
