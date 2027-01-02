#!/bin/bash
# factory-deploy.sh — Linux 出厂部署（只支持 factory 流程，不支持增量/调试部署）
#
# 用法:
#   ./deploy/factory-deploy.sh --guide          # 交互式部署引导 (选产品/参数/设备 → 计划+注意事项 → 确认)
#   ./deploy/factory-deploy.sh                  # 交互终端且不带任何参数时同样进入引导
#   sudo ./deploy/factory-deploy.sh --product loader
#   sudo ./deploy/factory-deploy.sh --product reachstacker --skip-flash
#   sudo ./deploy/factory-deploy.sh --product truckcrane --custom <定制>   # 选一套车型定制盖上
#   ./deploy/factory-deploy.sh --product grabber --dry-run
#   ./deploy/factory-deploy.sh --product folding --boot boot_emmc
#   ./deploy/factory-deploy.sh --list            # 列出 vehicles.tsv 的车型
#   ./deploy/factory-deploy.sh --product folding --list-boot
#   ./deploy/factory-deploy.sh --product folding --strategy update --boot boot_emmc
#   ./deploy/factory-deploy.sh --product truckcrane --list-load-charts
#   ./deploy/factory-deploy.sh --product truckcrane --load-charts urv505wk-cnf-standard,sany-spc100-front --dry-run
#   ./deploy/factory-deploy.sh --product lorrycrane --load-charts urv505wk-cnf-standard --dry-run
#
# 产品来源: 仓根 vehicles.tsv (主仓 scripts/release-stage.sh 生成, 发布仓唯一产品清单), 每车型一行:
#   id  model  arch  board  crate  prefix  torque  customs  default_custom
#   arch ∈ arm32|arm64; board 如 rk3506 / rk3568-s962; crate 如 qt-app-lorrycrane; prefix 如 lorry_crane;
#   torque = 1 的车型才能选载荷表; customs = 该车型可选的定制 (逗号分隔, 至少含 standard)。
#
# 出厂三步 (在 校验制品 → 选产品/板型 → 可选烧录 → 出厂擦除 之后, 自启之前):
#   5 推程序      artifacts/products/<车型>-<架构>/runtime + 最小 USB 包
#   6 推出厂集    products/<车型>-<架构>/config/**   (随版本走 + 设备初值的整套默认配置)
#   7 盖上定制    --custom <定制> (须在该车型 customs 里) → custom/<车型>/<定制>/config/** 逐文件覆盖
#   8 推载荷表    仅清单 torque = 1 且发布仓带 products/<车型>-<架构>/load-charts/ 的车型
#   9 装自启 + 冷启动验收
# 不带 --custom = 只推前两步 (出厂集已按车型默认定制拼好)。三样的本地文件在擦除设备之前先校验齐。
# 定制目录按车型出: custom/<车型>/<定制>/config/** (同名定制会被多个车型共用, 不能都堆在按定制名分的同一个目录里)。
# 新定制只放功能开关; 旧手写 custom 里的 apn 这类非配置预填不搬, 本脚本不写 /etc/ec200a-apn。
# 与出厂集逐字节一致的定制不出目录 (主仓快照的规矩; git 也存不了空目录): --custom 指到该车型 default_custom 而没有目录 = 没有要盖的文件, 照常部署; 其余缺目录在擦除设备之前就报错退出 3。
#
# boot 变体: --boot <变体名或文件名>；不传=flash/<board>/boot-variants.toml 的 default。
# 整包 update.img 装的是厂家原版 boot，不按变体清单；整包模式只允许缺省 boot 变体。
#
# 载荷表工况 (清单 torque = 1 的车型; 还要发布仓带载荷表库):
#   --list-load-charts  只读列出 products/<车型>-<架构>/load-charts/ 可选工况 (不需要制品/设备/adb; 不带 --product 时逐车型列)
#   --load-charts <k1,k2>  按代号多选; 不传时交互终端弹编号菜单(回车=default)，非交互/--yes 取 default
#   生成 <prefix>_load_charts.toml 与 <prefix>_working_condition.toml (prefix 取清单; selected_key=用户顺序第一项)
#   torque = 1 但发布仓不带库的车型 (载荷表现场手工拷贝): 出厂照常并提示; 显式要载荷表则报错
#
# 自测: bash deploy/factory-deploy-selftest.sh (假 adb, 不碰设备)
#
# 引导: --guide 或无参交互终端进入；取消/EOF 退出 0，Ctrl+C 退出 130，引导定位为只读计划后确认执行。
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

# ---- 产品清单: 仓根 vehicles.tsv (主仓 scripts/release-stage.sh 生成; 发布仓唯一产品来源) ----
# 每车型一行, 制表符分隔, 空列 (如未定型号的 model) 原样保留 —— bash 的 read 把制表符当空白, 会吞掉空列, 所以逐列切。
VEHICLES_TSV="$REPO_ROOT/vehicles.tsv"
VEHICLES_COLS=(id model arch board crate prefix torque customs default_custom)
declare -A VEH=()        # "<车型 id>|<列名>" → 值
declare -a VEH_IDS=()    # 清单行序
tsv_split() {   # $1=一行 → TSV_F[] 逐列
	local line="$1"
	TSV_F=()
	while [[ "$line" == *$'\t'* ]]; do
		TSV_F+=("${line%%$'\t'*}")
		line="${line#*$'\t'}"
	done
	TSV_F+=("$line")
}
veh_get() { printf '%s' "${VEH["$1|$2"]:-}"; }   # veh_get <车型> <列名>
vehicle_ids() { printf '%s\n' "${VEH_IDS[@]}"; }
vehicle_known() { [ -n "${VEH["$1|arch"]:-}" ]; }
customs_has() {   # $1=逗号分隔的定制清单 $2=定制名
	local c=""
	for c in ${1//,/ }; do
		[ "$c" = "$2" ] && return 0
	done
	return 1
}
veh_has_custom() { customs_has "$(veh_get "$1" customs)" "$2"; }   # $1=车型 $2=定制
validate_vehicle_row() {   # $@=9 列 → 输出问题描述 (空=合法)
	local id="$1" arch="$3" board="$4" crate="$5" prefix="$6" torque="$7" customs="$8" dcustom="$9" c=""
	case "$id" in ''|*[!A-Za-z0-9_-]*) printf '车型 id 只能由字母/数字/_/- 组成: %s' "'$id'"; return ;; esac
	case "$arch" in arm32|arm64) ;; *) printf '架构应为 arm32|arm64: %s' "'$arch'"; return ;; esac
	case "$board$crate" in *[!A-Za-z0-9_.-]*|'') printf '板型/crate 非法: %s' "'$board' / '$crate'"; return ;; esac
	case "$prefix" in *[!A-Za-z0-9_]*|'') printf '前缀非法: %s' "'$prefix'"; return ;; esac
	case "$torque" in 0|1) ;; *) printf '力矩标志应为 0|1: %s' "'$torque'"; return ;; esac
	case "$customs" in ''|','|*,,*|,*|*,) printf '定制清单非法: %s' "'$customs'"; return ;; esac
	for c in ${customs//,/ }; do
		case "$c" in *[!A-Za-z0-9_-]*) printf '定制名非法: %s' "'$c'"; return ;; esac
	done
	customs_has "$customs" standard || { printf '定制清单须含 standard: %s' "'$customs'"; return; }
	customs_has "$customs" "$dcustom" || printf '默认定制须在该车型定制清单里: %s' "'$dcustom'"
}
load_vehicles() {
	local -a f=()
	local line="" n=0 i=0 id="" bad=""
	[ -f "$VEHICLES_TSV" ] || die "缺少产品清单 $VEHICLES_TSV（主仓 scripts/release-stage.sh 生成到发布仓根）" 1
	tsv_split "$(head -n 1 "$VEHICLES_TSV")"; f=("${TSV_F[@]}")
	# ${数组[*]} 用 IFS 首字符连接 (默认空格); 表头是制表符, 比较时两边都按制表符拼
	if [ "$(IFS=$'\t'; printf '%s' "${f[*]}")" != "$(IFS=$'\t'; printf '%s' "${VEHICLES_COLS[*]}")" ]; then
		die "产品清单表头不符: $VEHICLES_TSV（应为制表符分隔的 ${VEHICLES_COLS[*]}）" 1
	fi
	while IFS= read -r line; do
		line="${line%$'\r'}"
		case "$line" in ''|'#'*) continue ;; esac
		n=$((n + 1))
		tsv_split "$line"; f=("${TSV_F[@]}")
		[ "${#f[@]}" -eq "${#VEHICLES_COLS[@]}" ] || die "产品清单第 $((n + 1)) 行应为 ${#VEHICLES_COLS[@]} 列: $line" 1
		id="${f[0]}"
		bad="$(validate_vehicle_row "${f[@]}")"
		[ -z "$bad" ] || die "产品清单第 $((n + 1)) 行（车型 ${id:-?}）: $bad" 1
		[ -z "${VEH[$id|arch]:-}" ] || die "产品清单车型重复: $id" 1
		for i in "${!VEHICLES_COLS[@]}"; do VEH["$id|${VEHICLES_COLS[$i]}"]="${f[$i]}"; done
		VEH_IDS+=("$id")
	done < <(tail -n +2 "$VEHICLES_TSV")
	[ "${#VEH_IDS[@]}" -gt 0 ] || die "产品清单没有车型: $VEHICLES_TSV" 1
}
vehicles_text() { vehicle_ids | tr '\n' ' '; }

ARGC=$#
GUIDE=0
PRODUCT=""; SKIP_FLASH=0; SKIP_VERIFY=0; DRY_RUN=0; CUSTOM=""; YES=0
BOOT_SEL=""; STRATEGY="auto"; LIST_BOOT=0
LIST_LOAD_CHARTS=0; LOAD_CHARTS_SET=0; LOAD_CHARTS_RAW=""
while [ $# -gt 0 ]; do
	case "$1" in
		--guide)        GUIDE=1; shift ;;
		--product|-p)   PRODUCT="${2:?--product 需要参数}"; shift 2 ;;
		--custom|-c)    CUSTOM="${2:?--custom 需要参数}"; shift 2 ;;
		--boot)         BOOT_SEL="${2:?--boot 需要变体名或文件名}"; shift 2 ;;
		--strategy)     STRATEGY="${2:?--strategy 需要 auto|partition|update}"; shift 2 ;;
		--list-boot)    LIST_BOOT=1; shift ;;
		--list-load-charts) LIST_LOAD_CHARTS=1; shift ;;
		--load-charts)
			[ $# -ge 2 ] || die "--load-charts 需要代号 (逗号分隔)" 1
			LOAD_CHARTS_RAW="$2"; LOAD_CHARTS_SET=1; shift 2 ;;
		--skip-flash)   SKIP_FLASH=1; shift ;;
		--skip-verify)  SKIP_VERIFY=1; shift ;;
		--dry-run|-n)   DRY_RUN=1; shift ;;
		--yes|-y)       YES=1; shift ;;
		--list)         load_vehicles; vehicle_ids; exit 0 ;;
		-h|--help)      sed -n '2,/^$/p' "$0"; exit 0 ;;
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

# ---- 载荷表库 (清单 torque = 1 且发布仓带 products/<车型>-<架构>/load-charts/ 的车型; python3 标准库解析/校验/生成) ----
load_charts_lib() { printf '%s\n' "$REPO_ROOT/products/$1-$(veh_get "$1" arch)/load-charts"; }
load_charts_enabled() { [ "$(veh_get "$1" torque)" = "1" ]; }
load_charts_has_lib() { [ -f "$(load_charts_lib "$1")/load-charts.toml" ]; }
# 显式要载荷表 (--load-charts / --list-load-charts) 的门槛: 力矩车型 + 发布仓带库
load_charts_gate() {   # $1=车型
	load_charts_enabled "$1" || die "--load-charts / --list-load-charts 只用于清单 torque = 1 的车型（当前 --product $1）" 1
	load_charts_has_lib "$1" || die "车型 $1 是力矩车型，但发布仓没有载荷表库 $(load_charts_lib "$1")/（该车型载荷表须手工拷贝，出厂部署不生成）" 1
	command -v python3 >/dev/null 2>&1 || die "需要 python3 (解析载荷表库)" 1
}

load_charts_py() {
	python3 - "$@" <<'PY'
import sys
import os
import re
import hashlib
import tomllib


class LibError(Exception):
    pass


def die(msg):
    sys.stderr.write("错误: " + msg + "\n")
    sys.exit(1)


NUM_RE = re.compile(r"^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$")
REQUIRED = [
    "key", "file", "model", "name_zh", "name_en", "unit",
    "hook_deducted", "hook_note", "origin", "sha256", "kind",
]
STRING_FIELDS = [
    "key", "file", "model", "name_zh", "name_en", "unit",
    "hook_note", "origin", "sha256", "kind",
]


def parse_num(token, what):
    if not NUM_RE.match(token):
        raise LibError(f"{what} 不是数字: {token!r}")
    val = float(token)
    if val != val or val in (float("inf"), float("-inf")):
        raise LibError(f"{what} 不是有限数字: {token!r}")
    return val


def parse_csv(path, key):
    try:
        with open(path, "r", encoding="utf-8") as f:
            text = f.read()
    except OSError as e:
        raise LibError(f"无法读取 CSV {key}: {e}")
    except UnicodeDecodeError as e:
        raise LibError(f"CSV {key} 不是有效 UTF-8: {e}")
    radii_tokens = []
    rows = []
    have_header = False
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        cells = [c.strip() for c in line.split(",")]
        if not have_header:
            if cells[0] != "L/R(m)":
                raise LibError(f"CSV {key} 第 {lineno} 行表头首列应为 L/R(m)，实际 {cells[0]!r}")
            if len(cells) < 2:
                raise LibError(f"CSV {key} 表头缺少幅度列")
            prev = None
            for idx, tok in enumerate(cells[1:], 2):
                if tok == "":
                    raise LibError(f"CSV {key} 表头第 {idx} 列幅度为空")
                v = parse_num(tok, f"CSV {key} 表头幅度")
                if v <= 0:
                    raise LibError(f"CSV {key} 表头幅度必须 > 0: {tok}")
                if prev is not None and v <= prev:
                    raise LibError(f"CSV {key} 表头半径必须严格递增: {radii_tokens[-1]} -> {tok}")
                prev = v
                radii_tokens.append(tok)
            have_header = True
            continue
        if cells[0] == "":
            raise LibError(f"CSV {key} 第 {lineno} 行臂长为空")
        boom_tok = cells[0]
        boom = parse_num(boom_tok, f"CSV {key} 第 {lineno} 行臂长")
        if boom <= 0:
            raise LibError(f"CSV {key} 第 {lineno} 行臂长必须 > 0: {boom_tok}")
        if rows and boom <= rows[-1][0]:
            raise LibError(f"CSV {key} 臂长必须严格递增: 第 {lineno} 行 {boom_tok} <= 上一行 {rows[-1][1]}")
        if len(cells) - 1 > len(radii_tokens):
            raise LibError(f"CSV {key} 第 {lineno} 行列数 ({len(cells)}) 超过表头列数 ({len(radii_tokens) + 1})")
        points = []
        for i, tok in enumerate(cells[1:]):
            if tok == "":
                continue
            load = parse_num(tok, f"CSV {key} 第 {lineno} 行载荷")
            if load <= 0:
                raise LibError(f"CSV {key} 第 {lineno} 行载荷必须 > 0: {tok}")
            points.append((radii_tokens[i], tok))
        if len(points) < 2:
            raise LibError(f"CSV {key} 第 {lineno} 行有效载荷点 < 2 ({len(points)})")
        rows.append((boom, boom_tok, points))
    if not have_header:
        raise LibError(f"CSV {key} 没有表头行")
    if len(rows) < 2:
        raise LibError(f"CSV {key} 数据行 < 2 ({len(rows)})")
    return rows


def load_library(libdir):
    manifest_path = os.path.join(libdir, "load-charts.toml")
    if not os.path.isdir(libdir):
        raise LibError(f"缺少载荷表库目录: {libdir}")
    if not os.path.isfile(manifest_path):
        raise LibError(f"缺少载荷表库清单: {manifest_path}")
    try:
        with open(manifest_path, "rb") as f:
            doc = tomllib.load(f)
    except Exception as e:
        raise LibError(f"解析 {manifest_path} 失败: {e}")
    charts_raw = doc.get("charts")
    if not isinstance(charts_raw, dict) or not charts_raw:
        raise LibError(f"{manifest_path} 缺少 [charts.<key>] 条目")
    default = doc.get("default")
    if not isinstance(default, list) or not default:
        raise LibError(f"{manifest_path} 缺少非空 default 列表")
    charts = {}
    order = []
    for section_key, raw in charts_raw.items():
        if not isinstance(raw, dict):
            raise LibError(f"[charts.{section_key}] 不是表")
        missing = [f for f in REQUIRED if f not in raw]
        if missing:
            raise LibError(f"[charts.{section_key}] 缺少字段: {', '.join(missing)}")
        for field in STRING_FIELDS:
            if not isinstance(raw[field], str) or not raw[field].strip():
                raise LibError(f"[charts.{section_key}] 字段 {field} 必须是非空字符串")
        if not isinstance(raw["hook_deducted"], bool):
            raise LibError(f"[charts.{section_key}] 字段 hook_deducted 必须是布尔值 true/false")
        key = raw["key"]
        if key != section_key:
            raise LibError(f"[charts.{section_key}] key='{key}' 与节名不一致")
        if key in ("", ".", "..") or "/" in key or "\\" in key or ".." in key or "," in key or any(ch.isspace() for ch in key):
            raise LibError(f"[charts.{section_key}] 非法 key: {key!r}")
        file_name = raw["file"]
        if file_name in ("", ".", "..") or "/" in file_name or "\\" in file_name or ".." in file_name:
            raise LibError(f"[charts.{key}] 非法 file: {file_name!r}")
        csv_path = os.path.join(libdir, file_name)
        if not os.path.isfile(csv_path):
            raise LibError(f"[charts.{key}] CSV 不存在: {file_name}")
        sha = raw["sha256"]
        if not re.fullmatch(r"[0-9a-fA-F]{64}", sha):
            raise LibError(f"[charts.{key}] sha256 格式非法: {sha!r}")
        try:
            with open(csv_path, "rb") as f:
                got = hashlib.sha256(f.read()).hexdigest()
        except OSError as e:
            raise LibError(f"[charts.{key}] 无法读取 CSV {file_name}: {e}")
        if got != sha.lower():
            raise LibError(f"[charts.{key}] CSV sha256 不匹配: 期望 {sha.lower()} 实际 {got}")
        if raw["unit"] != "t":
            raise LibError(f"[charts.{key}] unit 必须为 t，实际 {raw['unit']!r}")
        rows = parse_csv(csv_path, key)
        charts[key] = {
            "key": key,
            "file": file_name,
            "model": raw["model"],
            "name_zh": raw["name_zh"],
            "name_en": raw["name_en"],
            "unit": raw["unit"],
            "hook_deducted": raw["hook_deducted"],
            "hook_note": raw["hook_note"],
            "origin": raw["origin"],
            "sha256": sha.lower(),
            "kind": raw["kind"],
            "rows": rows,
            "csv_path": csv_path,
        }
        order.append(key)
    seen_default = set()
    for d in default:
        if not isinstance(d, str) or d not in charts:
            raise LibError(f"default 包含未知代号: {d!r}；可用代号: {', '.join(order)}")
        if d in seen_default:
            raise LibError(f"default 存在重复代号: {d!r}")
        seen_default.add(d)
    return {
        "path": libdir,
        "manifest": manifest_path,
        "default": list(default),
        "charts": charts,
        "order": order,
    }


def origin_summary(text, limit=72):
    s = " ".join(text.split())
    if len(s) <= limit:
        return s
    return s[:limit - 1] + "…"


def cmd_list(libdir):
    lib = load_library(libdir)
    print(f"载荷表库: {libdir} (default: {', '.join(lib['default'])})")
    for i, key in enumerate(lib["order"], 1):
        c = lib["charts"][key]
        tags = []
        tags.append("默认" if key in lib["default"] else "非默认")
        if c["kind"] == "sample":
            tags.append("测试样本")
        else:
            tags.append(c["kind"])
        tags.append("未扣吊钩重" if not c["hook_deducted"] else "已扣吊钩重")
        print(f"  {i}. {key}  [{'] ['.join(tags)}]  {c['model']}  {c['name_zh']} / {c['name_en']}")
        print(f"     hook_note: {c['hook_note']}")
        print(f"     origin: {origin_summary(c['origin'])}")


def available_text(lib):
    return ", ".join(
        f"{k} ({lib['charts'][k]['name_zh']} / {lib['charts'][k]['name_en']})"
        for k in lib["order"]
    )


def resolve_keys(lib, raw, allow_tokens):
    avail = available_text(lib)
    if raw is None or raw.strip() == "":
        raise LibError(f"载荷表选择为空；可用代号: {avail}；用法: --load-charts <k1,k2>（逗号分隔，不带空项）")
    tokens = [t.strip() for t in raw.split(",")]
    keys = []
    seen = set()
    for tok in tokens:
        if tok == "":
            raise LibError(f"载荷表选择含空元素: {raw!r}；可用代号: {avail}；用法: --load-charts <k1,k2>（逗号分隔，不带空项）")
        if "/" in tok or "\\" in tok or ".." in tok:
            raise LibError(f"非法载荷表代号 {tok!r}（不接受 /、\\、..）；可用代号: {avail}")
        if allow_tokens and re.fullmatch(r"[0-9]+", tok):
            idx = int(tok)
            if idx < 1 or idx > len(lib["order"]):
                raise LibError(f"编号超出范围: {tok} (可选 1-{len(lib['order'])} 或代号)；可用代号: {avail}")
            key = lib["order"][idx - 1]
        else:
            if tok not in lib["charts"]:
                raise LibError(f"未知载荷表代号 {tok!r}；可用代号: {avail}")
            key = tok
        if key in seen:
            raise LibError(f"重复载荷表代号 {key!r}；每个工况只能选一次；可用代号: {avail}")
        seen.add(key)
        keys.append(key)
    return keys


def toml_escape(s):
    out = []
    for ch in s:
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif ord(ch) < 0x20 or ord(ch) == 0x7F:
            out.append("\\u%04X" % ord(ch))
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'


def generate(lib, keys, outdir, libdir, product, prefix, crane_label):
    for k in keys:
        if k not in lib["charts"]:
            raise LibError(f"内部错误: 未知载荷表代号 {k!r}")
    selected_key = keys[0]
    sorted_keys = sorted(keys)
    selected_list = ",".join(keys)
    hook_warning = any(not lib["charts"][k]["hook_deducted"] for k in keys)
    lines = [
        f"# {crane_label}载荷表 (臂长 × 幅度 → 额定载荷)",
        "#",
        f"# 本文件由发布仓 deploy/factory-deploy 按所选工况生成 (载荷表库: products/{os.path.basename(os.path.dirname(libdir))}/load-charts/)。",
        f"# 所选工况(用户顺序): {selected_list}; selected_key = {toml_escape(selected_key)} (见 {prefix}_working_condition.toml)。",
        "# 数值来源: 载荷表库 CSV (unit = t, 原表数值原样换算, 保留精确幅度; 各表 hook_note 见载荷表库清单)。",
    ]
    if hook_warning:
        lines.append("# 未扣吊钩重提示: hook_deducted = false 的表原表未扣 50 kg 吊钩及索具/附件重量, 现场须按实际钩重核定。")
    lines += [
        "#",
        "# 结构: schema_version = 2; [[tables]] 数量任意 (至少一张), 每项 key 在集合内唯一,",
        "# name_zh/name_en 为只读显示名; 每行一条 [[tables.rows]],",
        "# loads = [[幅度 m, 载荷 t], ...] (行内幅度严格递增, 每行 ≥2 点)。",
        "",
        "schema_version = 2",
    ]
    for key in sorted_keys:
        c = lib["charts"][key]
        lines += [
            "",
            "[[tables]]",
            f"key = {toml_escape(c['key'])}",
            f"name_zh = {toml_escape(c['name_zh'])}",
            f"name_en = {toml_escape(c['name_en'])}",
        ]
        for _boom, boom_tok, points in c["rows"]:
            lines += [
                "",
                "[[tables.rows]]",
                f"boom_length_m = {boom_tok}",
            ]
            loads = ", ".join(f"[{r}, {l}]" for r, l in points)
            lines.append(f"loads = [{loads}]")
    charts_text = "\n".join(lines) + "\n"
    wc_text = "\n".join([
        "# 选中载荷表配置 (设备自治: push/升级不覆盖)",
        f"# selected_key = 当前选中的载荷表 key, 须存在于 {prefix}_load_charts.toml",
        "# 支持任意表 key; 旧版 condition = full/half/none 读取时自动迁移为对应表 key",
        "# 键缺失/取值非法/指向已删除表 → 启动回退第一张有效表并原子写回",
        f"selected_key = {toml_escape(selected_key)}",
    ]) + "\n"
    os.makedirs(outdir, exist_ok=True)
    with open(os.path.join(outdir, f"{prefix}_load_charts.toml"), "w", encoding="utf-8", newline="\n") as f:
        f.write(charts_text)
    with open(os.path.join(outdir, f"{prefix}_working_condition.toml"), "w", encoding="utf-8", newline="\n") as f:
        f.write(wc_text)


def main():
    if len(sys.argv) < 3:
        die("内部用法错误: load_charts_py <list|resolve|generate> <libdir> ...")
    cmd = sys.argv[1]
    libdir = sys.argv[2]
    try:
        if cmd == "list":
            cmd_list(libdir)
        elif cmd == "resolve":
            if len(sys.argv) < 4:
                die("内部用法错误: resolve 需要 default|raw|tokens")
            mode = sys.argv[3]
            lib = load_library(libdir)
            if mode == "default":
                keys = list(lib["default"])
            elif mode == "raw":
                keys = resolve_keys(lib, sys.argv[4] if len(sys.argv) > 4 else "", False)
            elif mode == "tokens":
                keys = resolve_keys(lib, sys.argv[4] if len(sys.argv) > 4 else "", True)
            else:
                die(f"内部用法错误: 未知 resolve 模式 {mode}")
            for k in keys:
                print(k)
        elif cmd == "generate":
            if len(sys.argv) < 8:
                die("内部用法错误: generate 需要输出目录、产品、前缀、标签与至少一个代号")
            outdir = sys.argv[3]
            product = sys.argv[4]
            prefix = sys.argv[5]
            crane_label = sys.argv[6]
            keys = sys.argv[7:]
            lib = load_library(libdir)
            generate(lib, keys, outdir, libdir, product, prefix, crane_label)
        else:
            die(f"内部用法错误: 未知子命令 {cmd}")
    except LibError as e:
        die(str(e))


if __name__ == "__main__":
    main()
PY
}

# ---- 交互引导 (--guide 或无参交互终端；发布仓部署引导，与主仓 scripts/make-guide.sh 部署部分对齐) ----
guide_cancel() {
	printf '\n已取消，未执行任何操作\n'
	exit 0
}
guide_on_signal() {
	printf '\n已取消，未执行任何操作\n'
	exit 130
}
guide_read_line() {
	local __var="$1" __prompt="$2" __line=""
	printf '%s' "$__prompt"
	if ! IFS= read -r __line; then
		guide_cancel
	fi
	__line="${__line%$'\r'}"
	__line="${__line#"${__line%%[![:space:]]*}"}"
	__line="${__line%"${__line##*[![:space:]]}"}"
	if [ "$__line" = "q" ] || [ "$__line" = "Q" ]; then
		guide_cancel
	fi
	printf -v "$__var" '%s' "$__line"
}
guide_ask_yn() {
	local __var="$1" __prompt="$2" __ans="" __lc=""
	guide_read_line __ans "$__prompt"
	__lc="${__ans,,}"
	if [ "$__lc" = "y" ] || [ "$__lc" = "yes" ]; then
		printf -v "$__var" '%s' 1
	else
		printf -v "$__var" '%s' 0
	fi
}

run_guide() {
	trap guide_on_signal INT TERM
	local -a product_list=("${VEH_IDS[@]}")
	local p="" choice="" i="" p_arch="" p_board="" p_crate=""
	local n_products="${#product_list[@]}"
	echo "==================== 发布仓部署引导 (factory-deploy) ===================="
	echo "产品清单: $VEHICLES_TSV"
	echo "请选择产品（输入编号 1-$n_products 或车型名；输入 q 取消）:"
	for i in "${!product_list[@]}"; do
		p="${product_list[$i]}"
		printf '  %d) %-12s (%s / %s, crate %s)\n' "$((i + 1))" "$p" "$(veh_get "$p" arch)" "$(veh_get "$p" board)" "$(veh_get "$p" crate)"
	done
	while true; do
		guide_read_line choice "请选择产品 [1-$n_products 或车型名]: "
		if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= n_products )); then
			p="${product_list[$((choice - 1))]}"
			break
		fi
		local hit=0
		for i in "${product_list[@]}"; do
			if [ "$choice" = "$i" ]; then p="$i"; hit=1; break; fi
		done
		if [ "$hit" = "1" ]; then break; fi
		echo "无效选择，请重新输入编号 1-$n_products 或车型名（$(vehicles_text)）。"
	done
	p_arch="$(veh_get "$p" arch)"; p_board="$(veh_get "$p" board)"; p_crate="$(veh_get "$p" crate)"
	echo
	echo "产品: $p ($p_arch / $p_board / $p_crate)"

	# 第 2 步：补部署参数（只对支持的产品显示）
	local g_custom="" g_boot="" g_boot_supported=0 g_boot_default="" g_boot_available=""
	local g_strategy="auto" g_load_charts="" g_load_charts_supported=0
	local g_load_charts_default="" g_load_charts_keys=""
	local g_skip_flash=0 g_skip_verify=0 g_dry_run=0
	local boot_vf="$REPO_ROOT/flash/$p_board/boot-variants.toml"

	echo
	echo "---- 补部署参数（直接回车用默认；输入 q 取消）----"
	while true; do
		guide_read_line g_custom "CUSTOM（可选，车型定制代号，盖上 custom/$p/<定制>/config；可选: $(veh_get "$p" customs)；回车=不盖，用出厂集默认 $(veh_get "$p" default_custom)）: "
		[ -z "$g_custom" ] && break
		veh_has_custom "$p" "$g_custom" && break
		echo "车型 $p 没有定制 '$g_custom'，可选: $(veh_get "$p" customs)（见 vehicles.tsv 的 customs 列）。"
	done

	if [ "$p_arch" = "arm32" ] && [ -f "$boot_vf" ]; then
		g_boot_supported=1
		g_boot_default="$(variants_default "$boot_vf")"
		local vn="" vf_file="" vdesc="" vmark=""
		echo "可用 boot 变体 (板型 $p_board，等价 --list-boot):"
		for vn in $(variants_names "$boot_vf"); do
			vf_file="$(variants_get "$boot_vf" "$vn" file)"
			vdesc="$(variants_get "$boot_vf" "$vn" description)"
			vmark=""
			[ "$vn" = "$g_boot_default" ] && vmark=" [default]"
			echo "  $vn  $vf_file$vmark  $vdesc"
			g_boot_available="${g_boot_available:+$g_boot_available, }$vn"
		done
		guide_read_line g_boot "BOOT（可选，变体名或文件名；直接回车=清单 default ${g_boot_default:-无}）: "
	fi

	while true; do
		local strategy_in=""
		guide_read_line strategy_in "STRATEGY [auto|partition|update，回车默认 auto（ARM32 默认 partition，ARM64 默认 update）]: "
		if [ -z "$strategy_in" ]; then g_strategy="auto"; break; fi
		case "$strategy_in" in
			auto|partition|update) g_strategy="$strategy_in"; break ;;
			*) echo "无效 STRATEGY='${strategy_in}'，请输入 auto、partition 或 update（直接回车用默认 auto）。" ;;
		esac
	done

	if load_charts_enabled "$p" && load_charts_has_lib "$p"; then
		g_load_charts_supported=1
		local lc_lib="$(load_charts_lib "$p")"
		local lc_file="$lc_lib/load-charts.toml"
		if [ -f "$lc_file" ]; then
			g_load_charts_keys="$(grep -E '^\[charts\.' "$lc_file" 2>/dev/null | sed -E 's/^\[charts\.([^]]+)\].*/\1/' | paste -sd',' -)"
			g_load_charts_default="$(awk -F'"' '/^[[:space:]]*default[[:space:]]*=/{for(i=2;i<=NF;i+=2){if($i!=""){printf "%s%s",(n++?",":""),$i}}; exit}' "$lc_file" 2>/dev/null)"
		fi
		if command -v python3 >/dev/null 2>&1; then
			echo "可用载荷表工况 (等价 --list-load-charts):"
			load_charts_py list "$lc_lib" || true
		fi
		guide_read_line g_load_charts "LOAD_CHARTS（可选，逗号分隔代号；可用: ${g_load_charts_keys:-无}；库默认: ${g_load_charts_default:-无}；空=库默认）: "
	elif load_charts_enabled "$p"; then
		echo "车型 $p 是力矩车型，但发布仓没有载荷表库 $(load_charts_lib "$p")/：出厂部署不生成载荷表，须手工拷贝。"
	fi

	guide_ask_yn g_skip_flash "SKIP_FLASH=1? [y/N]（跳过烧录固件；默认 N）: "
	guide_ask_yn g_skip_verify "SKIP_VERIFY=1? [y/N]（跳过制品校验；默认 N）: "
	guide_ask_yn g_dry_run "DRY_RUN=1? [y/N]（只打印计划不改设备；默认 N）: "

	# 第 3 步：目标设备/序列号（只读 adb devices；失败/0 台不中断）
	echo
	local g_serial="" g_multi_device=0 g_device_status=""
	local -a g_devices=()
	local adb_ok=0 adb_out="" dline="" dserial="" dstate="" _d_rest=""
	if command -v adb >/dev/null 2>&1; then
		if adb_out="$(adb devices 2>/dev/null)"; then adb_ok=1; fi
	fi
	if [ "$adb_ok" = "1" ]; then
		while IFS= read -r dline; do
			dline="${dline%$'\r'}"
			[ -z "$dline" ] && continue
			[[ "$dline" == "List of devices attached"* ]] && continue
			[[ "$dline" == "*"* ]] && continue
			read -r dserial dstate _d_rest <<< "$dline" || true
			if [ "${dstate:-}" = "device" ] && [ -n "${dserial:-}" ]; then
				g_devices+=("$dserial")
			fi
		done <<< "$adb_out"
	fi
	if [ "${#g_devices[@]}" -eq 0 ]; then
		echo "未检测到 adb 设备"
		g_device_status="未检测到 adb 设备"
	elif [ "${#g_devices[@]}" -eq 1 ]; then
		g_serial="${g_devices[0]}"
		echo "检测到 1 台 adb 设备: ${g_serial}（自动采用 SERIAL=${g_serial}）"
		g_device_status="SERIAL=${g_serial}"
	else
		g_multi_device=1
		echo "检测到多台 adb 设备，请选择目标设备（输入编号或序列号；多台设备必须用 SERIAL=<序列号> 指定）:"
		for i in "${!g_devices[@]}"; do
			printf '  %d) %s\n' "$((i + 1))" "${g_devices[$i]}"
		done
		while true; do
			local dev_choice=""
			guide_read_line dev_choice "请选择目标设备（编号或序列号；输入 q 取消）: "
			if [[ "$dev_choice" =~ ^[0-9]+$ ]] && (( dev_choice >= 1 && dev_choice <= ${#g_devices[@]} )); then
				g_serial="${g_devices[$((dev_choice - 1))]}"
				break
			fi
			local matched=0 d=""
			for d in "${g_devices[@]}"; do
				if [ "$d" = "$dev_choice" ]; then g_serial="$d"; matched=1; break; fi
			done
			if [ "$matched" = "1" ]; then break; fi
			echo "无效选择，请重新输入编号或完整序列号（输入 q 取消）。"
		done
		g_device_status="SERIAL=${g_serial}"
	fi

	# 第 4 步：本次计划 + 注意事项
	local make_equiv="make deploy PRODUCT=$p"
	local script_equiv=""
	if [ -n "$g_serial" ]; then
		script_equiv="sudo env ANDROID_SERIAL=$g_serial ./deploy/factory-deploy.sh --product $p"
	else
		script_equiv="sudo ./deploy/factory-deploy.sh --product $p"
	fi
	if [ -n "$g_custom" ]; then make_equiv="$make_equiv CUSTOM=$g_custom"; script_equiv="$script_equiv --custom $g_custom"; fi
	if [ "$g_boot_supported" = "1" ] && [ -n "$g_boot" ]; then make_equiv="$make_equiv BOOT=$g_boot"; script_equiv="$script_equiv --boot $g_boot"; fi
	make_equiv="$make_equiv STRATEGY=$g_strategy"
	script_equiv="$script_equiv --strategy $g_strategy"
	if [ "$g_load_charts_supported" = "1" ] && [ -n "$g_load_charts" ]; then make_equiv="$make_equiv LOAD_CHARTS=$g_load_charts"; script_equiv="$script_equiv --load-charts $g_load_charts"; fi
	if [ "$g_skip_flash" = "1" ]; then make_equiv="$make_equiv SKIP_FLASH=1"; script_equiv="$script_equiv --skip-flash"; fi
	if [ "$g_skip_verify" = "1" ]; then make_equiv="$make_equiv SKIP_VERIFY=1"; script_equiv="$script_equiv --skip-verify"; fi
	if [ "$g_dry_run" = "1" ]; then make_equiv="$make_equiv DRY_RUN=1"; script_equiv="$script_equiv --dry-run"; fi
	if [ "${SKIP_SYNC:-0}" = "1" ]; then make_equiv="$make_equiv SKIP_SYNC=1"; fi
	if [ -n "$g_serial" ]; then make_equiv="$make_equiv SERIAL=$g_serial"; fi
	make_equiv="$make_equiv YES=1"
	script_equiv="$script_equiv --yes"

	echo
	echo "==================== 本次计划 + 注意事项 ===================="
	echo "产品: $p"
	echo "架构/板型/crate: $p_arch / $p_board / $p_crate"
	echo "部署动作: 出厂部署 (factory-deploy): 校验制品 → 可选烧录固件 → 出厂擦除 → 推程序 → 推出厂集 → 盖上定制 → 推载荷表(带库的力矩车型) → 装自启 + 冷启动验收"
	if [ "${SKIP_SYNC:-0}" = "1" ]; then
		echo "执行流程: SKIP_SYNC=1 跳过 deploy/lib/sync.sh，直接 sudo ./deploy/factory-deploy.sh --product $p ..."
	else
		echo "执行流程: 先运行 deploy/lib/sync.sh 同步制品，成功后再 sudo ./deploy/factory-deploy.sh --product $p ..."
	fi
	echo "等价命令 (make): $make_equiv"
	echo "等价命令 (脚本): $script_equiv"
	echo "目标设备: $g_device_status"
	if [ -n "$g_serial" ]; then
		echo "序列号 (SERIAL→ANDROID_SERIAL): $g_serial"
	else
		echo "序列号 (SERIAL→ANDROID_SERIAL): 未指定（未检测到 adb 设备；确认执行时再连接 adb 设备）"
	fi
	echo "参数当前值与默认值:"
	echo "  - CUSTOM: ${g_custom:-（空）}（可选: $(veh_get "$p" customs)；回车=不盖，用出厂集默认 $(veh_get "$p" default_custom)；指定时盖上 custom/$p/<定制>/config）"
	if [ "$g_boot_supported" = "1" ]; then
		echo "  - BOOT: ${g_boot:-（空，使用清单 default ${g_boot_default}）}（默认: flash/$p_board/boot-variants.toml 的 default=${g_boot_default}；空=默认；仅 ARM32 有 boot-variants 的产品）"
	else
		echo "  - BOOT: 不适用（仅 ARM32 有 boot-variants 的产品支持）"
	fi
	echo "  - STRATEGY: $g_strategy（默认 auto：ARM32 默认 partition / ARM64 默认 update）"
	if [ "$g_load_charts_supported" = "1" ]; then
		echo "  - LOAD_CHARTS: ${g_load_charts:-（空，使用库默认 ${g_load_charts_default:-无}）}（默认: 库 default；空=库默认；逗号分隔代号；仅清单 torque = 1 且带载荷表库的车型）"
	else
		echo "  - LOAD_CHARTS: 不适用（仅清单 torque = 1 且带载荷表库的车型）"
	fi
	echo "  - SKIP_FLASH=1: $g_skip_flash（默认 N/0=烧录固件；1=跳过烧录）"
	echo "  - SKIP_VERIFY=1: $g_skip_verify（默认 N/0=校验制品 sha256；1=跳过校验）"
	echo "  - DRY_RUN=1: $g_dry_run（默认 N/0=真实执行；1=只打印计划不改设备）"
	echo "现场配置/标定: 出厂部署先出厂擦除再推出厂配置，现场配置/标定会被清空"
	if [ "$g_load_charts_supported" = "1" ]; then
		echo "  $p 载荷表按 LOAD_CHARTS 选择（当前: ${g_load_charts:-库默认 ${g_load_charts_default:-无}}）；旧工况/载荷表会被擦除并替换为所选库表"
	fi
	echo " 普通 make deploy 不会跳过 deploy/lib/sync.sh 的制品校验（除非显式 SKIP_SYNC=1 或 SKIP_VERIFY=1）"
	echo "可选项（仅该产品支持的）:"
	echo "  - CUSTOM=<定制>（可选，车型定制，盖上 custom/$p/<定制>/config；可选: $(veh_get "$p" customs)）"
	if [ "$g_boot_supported" = "1" ]; then
		echo "  - BOOT=<变体名>（仅 ARM32 有 boot-variants 的产品；可用: ${g_boot_available:-无}；默认 ${g_boot_default}）"
	fi
	echo "  - STRATEGY=auto|partition|update（默认 auto：ARM32 默认 partition / ARM64 默认 update）"
	if [ "$g_load_charts_supported" = "1" ]; then
		echo "  - LOAD_CHARTS=<k1,k2>（仅清单 torque = 1 且带载荷表库的车型；可用: ${g_load_charts_keys:-无}；库默认: ${g_load_charts_default:-无}）"
	fi
	echo "  - SKIP_FLASH=1 / SKIP_VERIFY=1 / DRY_RUN=1"
	echo "  - SKIP_SYNC=1（跳过 deploy/lib/sync.sh 制品同步）"
	echo "  - YES=1（非交互确认，--yes）"
	echo "  - SERIAL=<序列号>（多台设备时指定；作为 ANDROID_SERIAL 传给 adb）"
	echo "注意事项:"
	echo "  - ⚠ 破坏性操作：出厂擦除会清除设备上全部产品部署/自启/生产数据（现场配置/标定会被清空），并可选烧录固件；确认后还需额外输入 YES 二次确认"
	echo "  - 保护说明: --yes/YES=1 仅用于确认，不绕过任何校验与保护"
	echo "  - 保护说明: --yes/YES=1 确认、多台设备 SERIAL=<序列号>、boot 变体 FIT 头/分区/md5+sha256 校验、载荷表工况校验（带库的力矩车型）、定制须在该车型清单 customs 里、破坏性操作二次确认（设备身份台账 precheck/postcheck 由主仓 make 部署链负责，发布仓脚本未内置）"
	echo "  - 保护说明: boot 变体 FIT 头/分区表/md5+sha256 校验（BOOT 仅 ARM32 有 boot-variants 的产品支持；ARM64 无 boot-variants.toml，整包 update.img 校验 md5）"
	echo "  - 保护说明: LOAD_CHARTS 工况校验与库 sha256 校验（仅清单 torque = 1 且带载荷表库的车型生效；selected_key=第一项，缺省取库默认）"
	if [ "$g_multi_device" = "1" ]; then
		echo "  - 多台设备必须用 SERIAL=<序列号> 指定目标设备（已选择 SERIAL=$g_serial）"
	elif [ -n "$g_serial" ]; then
		echo "  - 多台设备必须用 SERIAL=<序列号> 指定目标设备（当前单台自动采用 SERIAL=$g_serial）"
	else
		echo "  - 多台设备必须用 SERIAL=<序列号> 指定目标设备"
	fi
	if [ "$g_device_status" = "未检测到 adb 设备" ]; then
		echo "  - 未检测到 adb 设备：计划仍可生成，实际执行时会连接 adb 设备（请先连接设备或检查 adb）"
	fi
	if [ "$g_dry_run" = "1" ]; then
		echo "  - DRY_RUN=1 预演：不实际执行 sync.sh、不改设备；仅打印 factory-deploy.sh --dry-run 计划"
	fi
	if [ "${SKIP_SYNC:-0}" = "1" ]; then
		echo "  - SKIP_SYNC=1：跳过 deploy/lib/sync.sh 同步，确认后直接 sudo 部署"
	fi
	echo "下一步:"
	echo "  - 设备会重启并冷启动验收（脚本等待 pidof $p_crate；失败退出码 4）"
	echo "  - 用 adb devices 确认设备在线；查看设备日志 /data/local/tmp/qt-rust-demo/startup.log"
	echo "  - 预演可执行: make deploy PRODUCT=$p DRY_RUN=1"
	echo "  - 再次部署可执行: make deploy PRODUCT=$p [修饰符]"
	echo "=============================================================="

	# 第 5 步：确认并执行（取消/EOF 退出 0；破坏性额外确认 YES）
	local confirm_ans="" yes_ans=""
	guide_read_line confirm_ans "确认执行? [y/N]: "
	case "${confirm_ans,,}" in
		y|yes) ;;
		*) guide_cancel ;;
	esac
	guide_read_line yes_ans "破坏性操作二次确认，请输入 YES: "
	if [ "${yes_ans,,}" != "yes" ]; then
		guide_cancel
	fi

	local -a deploy_args=("--product" "$p" "--yes")
	if [ -n "$g_custom" ]; then deploy_args+=("--custom" "$g_custom"); fi
	if [ -n "$g_boot" ]; then deploy_args+=("--boot" "$g_boot"); fi
	deploy_args+=("--strategy" "$g_strategy")
	if [ -n "$g_load_charts" ]; then deploy_args+=("--load-charts" "$g_load_charts"); fi
	if [ "$g_skip_flash" = "1" ]; then deploy_args+=("--skip-flash"); fi
	if [ "$g_skip_verify" = "1" ]; then deploy_args+=("--skip-verify"); fi
	if [ "$g_dry_run" = "1" ]; then deploy_args+=("--dry-run"); fi

	if [ "${SKIP_SYNC:-0}" = "1" ]; then
		echo "跳过制品同步 (SKIP_SYNC=1)"
	elif [ "$g_dry_run" = "1" ]; then
		echo "[dry-run] 预演模式不实际执行制品同步: bash \"$REPO_ROOT/deploy/lib/sync.sh\"（正式执行会先同步制品；可显式 SKIP_SYNC=1 跳过）"
	else
		echo "同步制品: bash \"$REPO_ROOT/deploy/lib/sync.sh\""
		local sync_rc=0
		bash "$REPO_ROOT/deploy/lib/sync.sh"
		sync_rc=$?
		if [ "$sync_rc" -ne 0 ]; then
			echo "制品同步失败 (exit $sync_rc)，已中止，未执行 factory-deploy.sh" >&2
			exit "$sync_rc"
		fi
	fi

	echo "执行: $script_equiv"
	if [ -n "$g_serial" ]; then
		exec sudo env ANDROID_SERIAL="$g_serial" "$REPO_ROOT/deploy/factory-deploy.sh" "${deploy_args[@]}"
	else
		exec sudo "$REPO_ROOT/deploy/factory-deploy.sh" "${deploy_args[@]}"
	fi
}

load_vehicles   # 先读清单: 引导菜单与后面的参数校验都从清单取车型
if [ "$GUIDE" = "1" ] || { [ "$ARGC" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; }; then
	run_guide
fi
if [ -n "$PRODUCT" ] && ! vehicle_known "$PRODUCT"; then
	die "非法产品 '$PRODUCT';可用: $(vehicles_text)"
fi
[ -n "$PRODUCT" ] || [ "$LIST_BOOT" = "1" ] || [ "$LIST_LOAD_CHARTS" = "1" ] || die "必须指定 --product <车型>（可用: $(vehicles_text)）"
if [ -n "$CUSTOM" ]; then
	[ -n "$PRODUCT" ] || die "--custom 需要同时给 --product <车型>" 1
	veh_has_custom "$PRODUCT" "$CUSTOM" || die "车型 $PRODUCT 没有定制 '$CUSTOM'（可选: $(veh_get "$PRODUCT" customs)；见 vehicles.tsv 的 customs 列）" 1
fi
if [ "$LIST_LOAD_CHARTS" = "1" ] || [ "$LOAD_CHARTS_SET" = "1" ]; then
	[ -z "$PRODUCT" ] || load_charts_gate "$PRODUCT"
	[ "$LIST_LOAD_CHARTS" = "1" ] || [ -n "$PRODUCT" ] || die "--load-charts 需要同时给 --product <车型>" 1
fi
if [ "$LIST_LOAD_CHARTS" = "1" ]; then
	if [ -n "$PRODUCT" ]; then
		load_charts_py list "$(load_charts_lib "$PRODUCT")" || exit 1
	else
		# 不带 --product: 逐个带载荷表库的力矩车型列出
		lc_n=0
		for p in "${VEH_IDS[@]}"; do
			load_charts_enabled "$p" && load_charts_has_lib "$p" || continue
			command -v python3 >/dev/null 2>&1 || die "需要 python3 (解析载荷表库)" 1
			echo "== $p ($(veh_get "$p" model)) =="
			load_charts_py list "$(load_charts_lib "$p")" || exit 1
			lc_n=$((lc_n + 1))
		done
		[ "$lc_n" -gt 0 ] || die "发布仓没有带载荷表库的力矩车型（清单 torque = 1 且有 products/<车型>-<架构>/load-charts/）" 1
	fi
	exit 0
fi

run() {
	if [ "$DRY_RUN" = "1" ]; then echo "  [dry-run] $*"; else "$@"; fi
}
run_sh() {
	if [ "$DRY_RUN" = "1" ]; then echo "  [dry-run] adb shell $*"; else adb shell "$@" </dev/null; fi
}
# push_config_tree <本地 config 目录>: 逐文件推到 $DEVICE_DIR/config/<相对路径>（出厂集与定制共用；禁止目录级 rm -rf，见 ADR-013）
push_config_tree() {
	local src="$1" f="" rel="" n=0
	[ -d "$src" ] || die "缺少配置目录: $src" 3
	while IFS= read -r f; do
		rel="${f#"$src"/}"
		run_sh "mkdir -p $DEVICE_DIR/config/$(dirname "$rel")"
		run_sh "rm -f $DEVICE_DIR/config/$rel"
		run adb push "$f" "$DEVICE_DIR/config/$rel"
		n=$((n + 1))
	done < <(find "$src" -type f | sort)
	[ "$n" -gt 0 ] || die "配置目录为空: $src" 3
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
		vehicle_known "$PRODUCT" || die "非法产品 '$PRODUCT';可用: $(vehicles_text)" 1
		boards=("$(veh_get "$PRODUCT" board)")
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

[ -n "$PRODUCT" ] || die "必须指定 --product <车型>（可用: $(vehicles_text)）"
arch="$(veh_get "$PRODUCT" arch)"; board="$(veh_get "$PRODUCT" board)"; crate="$(veh_get "$PRODUCT" crate)"
dest="$REPO_ROOT/products/$PRODUCT-$arch"
art="$ARTIFACTS/products/$PRODUCT-$arch"
# 清单前缀可能是文件前缀 (lorry_crane) 也可能是带下划线的表前缀 (lorry_crane_), 载荷表文件名用不带下划线的
LOAD_CHARTS_PREFIX="$(veh_get "$PRODUCT" prefix)"; LOAD_CHARTS_PREFIX="${LOAD_CHARTS_PREFIX%_}"
custom_dir=""; custom_skip=""   # custom_skip 非空 = 所选定制即出厂集默认, 没有要盖的文件
if [ -n "$CUSTOM" ]; then
	custom_dir="$REPO_ROOT/custom/$PRODUCT/$CUSTOM"
	if [ ! -d "$custom_dir" ] && [ "$CUSTOM" = "$(veh_get "$PRODUCT" default_custom)" ]; then
		custom_skip=1
	elif [ ! -d "$custom_dir" ]; then
		die "缺少定制目录: $custom_dir（清单里有 '$CUSTOM' 但主仓快照没出这个目录：与出厂集默认逐字节一致的定制不出目录，默认定制不带 --custom 即可；否则是快照不全）" 3
	fi
fi

echo "=================================================================="
echo " 出厂部署: $PRODUCT ($arch / $board)"
echo " 设备目录: $DEVICE_DIR"
[ "$DRY_RUN" = "1" ] && echo " *** DRY-RUN 模式，不改动任何东西 ***"
echo "=================================================================="

# ---- 载荷表工况选择与生成 (清单 torque = 1 且带载荷表库的车型; 在任何设备写操作之前) ----
LOAD_CHARTS_TMP=""
LOAD_CHARTS_KEYS=()
LOAD_CHARTS_SELECTED_KEY=""
LAUNCH_TMP=""   # LOAD_CHARTS_PREFIX 不在这里置空: 解析出车型时已按清单 prefix 求得
cleanup_tmp() {   # 载荷表生成目录与渲染出的 kiosk-launch 临时文件
	[ -z "$LOAD_CHARTS_TMP" ] || [ ! -d "$LOAD_CHARTS_TMP" ] || rm -rf -- "$LOAD_CHARTS_TMP"
	[ -z "$LAUNCH_TMP" ] || [ ! -f "$LAUNCH_TMP" ] || rm -f -- "$LAUNCH_TMP"
}
trap cleanup_tmp EXIT
if load_charts_enabled "$PRODUCT" && load_charts_has_lib "$PRODUCT"; then
	LOAD_CHARTS_LIB="$(load_charts_lib "$PRODUCT")"
	command -v python3 >/dev/null 2>&1 || die "需要 python3 (解析/生成 $PRODUCT 载荷表库)" 1
	lc_out=""
	if [ "$LOAD_CHARTS_SET" = "1" ]; then
		lc_out="$(load_charts_py resolve "$LOAD_CHARTS_LIB" raw "$LOAD_CHARTS_RAW")" || exit 1
	elif [ -t 0 ] && [ "$YES" != "1" ]; then
		load_charts_py list "$LOAD_CHARTS_LIB" || exit 1
		while :; do
			printf '请选择工况编号或代号 (逗号分隔; 直接回车=清单默认): '
			if ! IFS= read -r lc_input; then
				echo
				die "读取载荷表选择失败 (EOF)" 1
			fi
			if [ -z "${lc_input//[[:space:]]/}" ]; then
				lc_out="$(load_charts_py resolve "$LOAD_CHARTS_LIB" default)" || exit 1
				break
			fi
			if lc_out="$(load_charts_py resolve "$LOAD_CHARTS_LIB" tokens "$lc_input")"; then
				break
			fi
			warn "输入非法，请重新输入"
		done
	else
		lc_out="$(load_charts_py resolve "$LOAD_CHARTS_LIB" default)" || exit 1
	fi
	[ -n "$lc_out" ] || die "载荷表选择为空" 1
	while IFS= read -r _lc_key; do
		[ -n "$_lc_key" ] && LOAD_CHARTS_KEYS+=("$_lc_key")
	done <<<"$lc_out"
	[ "${#LOAD_CHARTS_KEYS[@]}" -gt 0 ] || die "载荷表选择为空" 1
	LOAD_CHARTS_SELECTED_KEY="${LOAD_CHARTS_KEYS[0]}"
	LOAD_CHARTS_TMP="$(mktemp -d "${TMPDIR:-/tmp}/${PRODUCT}-load-charts.XXXXXX")" || die "无法创建载荷表临时目录" 1
	load_charts_py generate "$LOAD_CHARTS_LIB" "$LOAD_CHARTS_TMP" "$PRODUCT" "$LOAD_CHARTS_PREFIX" "$PRODUCT $(veh_get "$PRODUCT" model)" "${LOAD_CHARTS_KEYS[@]}" || die "生成载荷表 TOML 失败" 1
	echo "载荷表工况: ${LOAD_CHARTS_KEYS[*]}"
	echo "selected_key = \"$LOAD_CHARTS_SELECTED_KEY\""
	echo "生成文件: $LOAD_CHARTS_TMP/${LOAD_CHARTS_PREFIX}_load_charts.toml"
	echo "生成文件: $LOAD_CHARTS_TMP/${LOAD_CHARTS_PREFIX}_working_condition.toml"
elif load_charts_enabled "$PRODUCT"; then
	warn "车型 $PRODUCT 是力矩车型，但发布仓没有载荷表库 $(load_charts_lib "$PRODUCT")/：出厂部署不生成载荷表，须手工拷贝"
fi

# ---- 出厂三样的本地文件先校验齐 (缺哪样都停在烧录/擦除设备之前) ----
[ -d "$art/runtime" ] || die "缺少程序 $art/runtime — 先跑 ./deploy/lib/sync.sh" 3
[ -d "$dest/config" ] || die "缺少出厂集 $dest/config — 先在主仓跑 make release-stage PRODUCT=$PRODUCT" 3

# ---- 1 校验制品 ----
step "[1/9] 校验制品 (sha256)"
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
step "[2/9] 产品 $PRODUCT / 板型 $board / 架构 $arch"
[ -f "$REPO_ROOT/flash/$board/manifest.toml" ] || die "缺少固件清单 flash/$board/manifest.toml" 1
ok "固件清单: flash/$board/manifest.toml"

# ---- 3 烧录 ----
step "[3/9] 校验 md5 + 烧录固件"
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
step "[4/9] 出厂擦除 (purge-data)"
if [ "$arch" = "arm32" ]; then data_dir="$DATA_DIR_arm32"; else data_dir="$DATA_DIR_arm64"; fi
run_sh "killall $crate 2>/dev/null || true"
run_sh "rm -rf $DEVICE_DIR/config $DEVICE_DIR/lib $DEVICE_DIR/plugins $DEVICE_DIR/qml_modules $DEVICE_DIR/fonts"
run_sh "rm -rf $data_dir"
run_sh "mkdir -p $DEVICE_DIR $data_dir"
ok "已清空设备部署目录与数据目录"

# ---- 5 推程序 ----
step "[5/9] 推程序 (运行时 + 可执行 + 最小 USB 包)"
run_sh "mkdir -p $DEVICE_DIR/lib $DEVICE_DIR/plugins $DEVICE_DIR/qml_modules $DEVICE_DIR/fonts $DEVICE_DIR/config"
for d in lib plugins qml_modules fonts; do
	[ -d "$art/runtime/$d" ] || continue
	run adb push "$art/runtime/$d/." "$DEVICE_DIR/$d/"
done
run adb push "$art/runtime/$crate" "$DEVICE_DIR/$crate"
run_sh "chmod +x $DEVICE_DIR/$crate"
# 最小 USB 升级包 → 设备侧备份一份（现场可直接拷 U 盘）
if [ -f "$art/usb/upgrade.tar.gz" ]; then
	run adb push "$art/usb/upgrade.tar.gz" "$DEVICE_DIR/upgrade.tar.gz"
	ok "最小 USB 升级包已随包落地 (upgrade.tar.gz)"
fi
ok "程序推送完成"

# ---- 6 推出厂集 ----
step "[6/9] 推出厂集 (products/$PRODUCT-$arch/config/**)"
push_config_tree "$dest/config"
ok "出厂集推送完成"

# ---- 7 盖上定制 ----
step "[7/9] 盖上定制 (custom/$PRODUCT/<定制>/config/**)"
if [ -z "$CUSTOM" ]; then
	ok "未选定制 (--custom): 设备上保持出厂集默认 (清单 default_custom = $(veh_get "$PRODUCT" default_custom))"
elif [ -n "$custom_skip" ]; then
	ok "定制 '$CUSTOM' 即出厂集默认 (清单 default_custom), 快照没出 custom/$PRODUCT/$CUSTOM/, 没有要盖的文件"
else
	custom_rel="custom/$PRODUCT/$CUSTOM"
	if [ -d "$custom_dir/config" ]; then
		push_config_tree "$custom_dir/config"
		ok "$custom_rel/config 已盖上出厂集"
	else
		warn "$custom_rel 里没有 config/, 设备上保持出厂集"
	fi
fi

# ---- 8 推载荷表 (带库的力矩车型: 所选工况生成的 TOML; 定制盖上之后, 自启之前) ----
if [ -n "$LOAD_CHARTS_TMP" ]; then
	step "[8/9] 推载荷表 ($PRODUCT 所选工况 → 设备配置)"
	lc_charts_local="$LOAD_CHARTS_TMP/${LOAD_CHARTS_PREFIX}_load_charts.toml"
	lc_wc_local="$LOAD_CHARTS_TMP/${LOAD_CHARTS_PREFIX}_working_condition.toml"
	lc_charts_remote="$DEVICE_DIR/config/$PRODUCT/calibration/${LOAD_CHARTS_PREFIX}_load_charts.toml"
	lc_wc_remote="$DEVICE_DIR/config/$PRODUCT/${LOAD_CHARTS_PREFIX}_working_condition.toml"
	echo "  所选工况: ${LOAD_CHARTS_KEYS[*]}"
	echo "  selected_key = \"$LOAD_CHARTS_SELECTED_KEY\""
	echo "  生成文件: $lc_charts_local"
	echo "  生成文件: $lc_wc_local"
	echo "  推送计划:"
	echo "    adb shell mkdir -p $DEVICE_DIR/config/$PRODUCT/calibration"
	echo "    adb shell rm -f $lc_charts_remote"
	echo "    adb push $lc_charts_local $lc_charts_remote"
	echo "    adb shell mkdir -p $DEVICE_DIR/config/$PRODUCT"
	echo "    adb shell rm -f $lc_wc_remote"
	echo "    adb push $lc_wc_local $lc_wc_remote"
	run_sh "mkdir -p $DEVICE_DIR/config/$PRODUCT/calibration"
	run_sh "rm -f $lc_charts_remote"
	run adb push "$lc_charts_local" "$lc_charts_remote"
	run_sh "mkdir -p $DEVICE_DIR/config/$PRODUCT"
	run_sh "rm -f $lc_wc_remote"
	run adb push "$lc_wc_local" "$lc_wc_remote"
	ok "载荷表与工况选择已推送 (selected_key = $LOAD_CHARTS_SELECTED_KEY)"
fi

# ---- 9 自启 + 验收 ----
step "[9/9] 装自启 + 冷启动验收"
if [ "$arch" = "arm32" ]; then
	# 各车型共用一份开机脚本, 产品由安装名决定 (脚本内取 S10qt-app-<车型>); 设备端落盘名不变
	init_src="$SCRIPT_DIR/device/pre_init-S10qt-app"
	[ -f "$init_src" ] || die "缺少 $init_src" 3
	run adb push "$init_src" "/etc/init.d/pre_init/S10qt-app-$PRODUCT"
	run_sh "chmod +x /etc/init.d/pre_init/S10qt-app-$PRODUCT"
	[ -f "$SCRIPT_DIR/device/S98ec200a" ] && {
		run adb push "$SCRIPT_DIR/device/S98ec200a" "/etc/init.d/S98ec200a"
		run_sh "chmod +x /etc/init.d/S98ec200a"
	}
else
	# 设备端 kiosk-launch.sh 是固定名 (S49weston 无参调用), 产品写进文件内容: 模板首行 + PRODUCT=<车型> + 其余原样
	launch="$SCRIPT_DIR/device/kiosk-launch-arm64.sh"
	[ -f "$launch" ] || die "缺少 $launch" 3
	LAUNCH_TMP="$(mktemp "${TMPDIR:-/tmp}/kiosk-launch-$PRODUCT.XXXXXX")" || die "无法创建 kiosk-launch 临时文件" 3
	{ head -n 1 "$launch"; printf 'PRODUCT=%s\n' "$PRODUCT"; tail -n +2 "$launch"; } >"$LAUNCH_TMP"
	run adb push "$LAUNCH_TMP" "$DEVICE_DIR/kiosk-launch.sh"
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
