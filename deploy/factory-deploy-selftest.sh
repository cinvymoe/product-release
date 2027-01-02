#!/bin/bash
# factory-deploy-selftest.sh — deploy/factory-deploy.sh 出厂流程自测（假 adb：不碰设备、不需要真实制品）
#
# 搭一个最小发布仓骨架（vehicles.tsv + deploy/ + flash/ + products/<车型>-<架构>/config + artifacts + custom/<车型>/<定制>），
# 用假 adb 把设备文件系统落在临时目录里，检查：
#   - 产品清单: vehicles.tsv 缺失/非法、--list、非法产品、--custom 不在该车型 customs、仓库自带的 vehicles.tsv
#   - 出厂三步: 推送顺序 程序 → 出厂集 → 定制盖上 → (载荷表) → 自启；设备端文件集与内容
#   - 定制目录: 按车型出 (custom/<车型>/<定制>/)；同名定制别的车型不上设备；默认定制没有目录 = 没有要盖的文件
#   - 载荷表: 力矩车型带载荷表库才生成；带库才能 --load-charts / --list-load-charts
#   - 自启: ARM32 落盘名 /etc/init.d/pre_init/S10qt-app-<车型>；ARM64 把 PRODUCT=<车型> 渲染进 kiosk-launch.sh
#   - 设备脚本: 按安装名取产品、缺 PRODUCT 报错
# 不覆盖: 真实烧录 (upgrade_tool)、真实 adb、制品 sha256 校验（见 deploy/lib/sync-selftest.sh）、
#         Windows 版 deploy/factory-deploy.ps1（只做静态核对）、引导确认后的真实执行（停在 sudo 之前）。
#
# 用法:
#   bash deploy/factory-deploy-selftest.sh                          # 全部用例
#   FD_CASES='list|custom' bash deploy/factory-deploy-selftest.sh   # 只跑名字匹配 (扩展正则) 的用例
#   FD_DUMP=/tmp/x bash deploy/factory-deploy-selftest.sh           # 留存每例输出与 adb 日志
# 对照/调试用环境变量: FD_SCRIPT、FD_DEVICE_DIR（换一份出厂脚本与设备脚本目录）、FD_TSV（换清单夹具）、
#   FD_LIB_<车型>=<目录>（换该车型载荷表库来源）、FD_STDIN（脚本的标准输入，喂引导用）。

set -uo pipefail

SELFTEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_ROOT="$(cd "$SELFTEST_DIR/.." && pwd)"
FD_SCRIPT="${FD_SCRIPT:-$RELEASE_ROOT/deploy/factory-deploy.sh}"
FD_DEVICE_DIR="${FD_DEVICE_DIR:-$RELEASE_ROOT/deploy/device}"
FD_CASES="${FD_CASES:-}"
FD_DUMP="${FD_DUMP:-}"
FD_STDIN="${FD_STDIN:-/dev/null}"

DEVICE_DIR="/data/local/tmp/qt-rust-demo"
# tsv_rows <清单>: 数据行逐行输出, 列间改成单元分隔符 0x1f。制表符属于 IFS 空白, 直接按制表符 read 会吞掉空列
# (model 为空的车型整行错位), 所以 read 用 0x1f 分隔。
tsv_rows() { tail -n +2 "$1" | tr '\t' '\037'; }
TSV_HEADER=$'id\tmodel\tarch\tboard\tcrate\tprefix\ttorque\tcustoms\tdefault_custom'

TMP="$(mktemp -d "${TMPDIR:-/tmp}/factory-deploy-selftest.XXXXXX")" || exit 1
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM
FAKE_BIN="$TMP/bin"

PASS=0 FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ✓ $*"; }
fail() { FAIL=$((FAIL + 1)); echo "  ✗ $*"; }
check() { local desc="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi; }
check_rc() {   # $1=期望 $2=实际 $3=描述
	if [ "$2" = "$1" ]; then pass "$3 (rc=$2)"; else fail "$3 (期望 rc=$1, 实际 rc=$2)"; fi
}
check_rc_nonzero() {   # $1=实际 $2=描述
	if [ "$1" -ne 0 ]; then pass "$2 (rc=$1)"; else fail "$2 (期望非 0, 实际 rc=0)"; fi
}
has() { grep -qF -- "$2" "$1"; }   # has <文件> <子串>
show_out() { sed 's/^/       | /' "$1" | tail -n 12; }   # 失败时带出脚本输出末尾

# ---- 假 adb / 假 sleep ----
mk_fake_tools() {   # $1=bin 目录
	mkdir -p "$1"
	cat >"$1/adb" <<'EOF'
#!/bin/bash
# 假 adb (factory-deploy-selftest 用): 设备文件系统落在 $FAKE_ADB_ROOT, 每次调用记一行到 $FAKE_ADB_LOG。
# shell/push 里的绝对路径只放行出厂部署会碰到的设备路径, 并原样搬到 $FAKE_ADB_ROOT 下执行; 其余路径拒绝 (exit 99)。
: "${FAKE_ADB_ROOT:?}" "${FAKE_ADB_LOG:?}"
ALLOW_RE='^/(data/local/tmp/qt-rust-demo|etc/init\.d|var/lib/qt-rust-demo|userdata/qt-rust-demo|dev/null|sys/kernel/debug/dri)(/|$)'
PATH_RE='(^|[^A-Za-z0-9_./-])(/[A-Za-z0-9_./-]+)'
STUBS='pidof() { [ "${1:-}" = "${FAKE_ADB_APP:-}" ] && { echo 4242; return 0; }; return 1; }; killall() { return 0; }; kill() { return 0; }; sync() { return 0; }'
log() { printf '%s\n' "$*" >>"$FAKE_ADB_LOG"; }
check_paths() {   # stdin=命令文本; 出现非设备路径即拒绝
	local bad=""
	bad="$(grep -oE "$PATH_RE" | sed -E 's/^[^/]//' | grep -Ev "$ALLOW_RE" || true)"
	[ -z "$bad" ] || { echo "fake-adb: 拒绝非设备路径: $bad" >&2; log "REFUSED: $bad"; exit 99; }
}
case "$1" in
devices)
	printf 'List of devices attached\n%s\tdevice\n\n' "${FAKE_ADB_SERIAL:-FAKE0123456789}" ;;
push)
	shift
	[ $# -eq 2 ] || { echo "fake-adb: push 需要 <本地> <远端>" >&2; exit 99; }
	log "push $1 $2"
	printf '%s' "$2" | check_paths
	if [[ "$1" == */. ]]; then
		mkdir -p "$FAKE_ADB_ROOT$2"; cp -a "$1/." "$FAKE_ADB_ROOT$2/"
	else
		mkdir -p "$FAKE_ADB_ROOT$(dirname "$2")"; cp "$1" "$FAKE_ADB_ROOT$2"
	fi ;;
shell)
	shift
	log "shell $*"
	printf '%s' "$*" | check_paths
	bash -c "$STUBS; $(printf '%s' "$*" | sed -E "s#$PATH_RE#\\1${FAKE_ADB_ROOT}\\2#g")" </dev/null ;;
reboot)
	log reboot ;;
*)
	log "other $*" ;;
esac
EOF
	printf '#!/bin/sh\nexit 0\n' >"$1/sleep"
	chmod +x "$1/adb" "$1/sleep"
}

# ---- 发布仓骨架 ----
write_fixture_tsv() {   # → $TMP/vehicles.tsv
	{
		printf '%s\n' "$TSV_HEADER"
		# 清单里故意放一个老名单之外的车型 (newcrane, ARM32): 开机脚本按安装名取产品, 证明脚本不认死产品名
		printf 'folding\tSZ-F1\tarm32\trk3506\tqt-app-folding\tfolding\t0\tstandard\tstandard\n'
		printf 'truckcrane\tSZ-M100\tarm32\trk3506\tqt-app-truckcrane\ttruck_crane\t1\tstandard,cust-a\tcust-a\n'
		printf 'tripulley\tSZ-TP110\tarm32\trk3506\tqt-app-tripulley\ttripulley\t1\tstandard\tstandard\n'
		printf 'grabber\tGR-1\tarm64\trk3568-s962\tqt-app-grabber\tgrabber\t0\tstandard,cust-a\tstandard\n'
		printf 'newcrane\tNC-9\tarm32\trk3506\tqt-app-newcrane\tnew_crane\t0\tstandard,cust-a\tstandard\n'
	} >"$TMP/vehicles.tsv"
}

# mk_skel <目录>: 按 vehicles.tsv 搭最小发布仓骨架。每个车型: products/<车型>-<架构>/config (出厂集, 4 份)、
# artifacts/products/<车型>-<架构>/{runtime,usb} (程序)、载荷表库 (发布仓该车型带库才复制)；
# 每个<定制>: custom/<车型>/<定制>/config (2 份, 其中 1 份与出厂集同路径)。同主仓快照的规矩, 默认定制与出厂集
# 逐字节一致, 不出目录。
mk_skel() {
	local skel="$1" id model arch board crate prefix torque customs dcustom
	rm -rf "$skel"
	mkdir -p "$skel/deploy/lib" "$skel/deploy/device" "$skel/tmp"
	cp "$FD_SCRIPT" "$skel/deploy/factory-deploy.sh"
	cp -a "$FD_DEVICE_DIR"/. "$skel/deploy/device/"
	cp -a "$RELEASE_ROOT/flash" "$skel/flash"
	cp "$TSV" "$skel/vehicles.tsv"
	while IFS=$'\37' read -r id model arch board crate prefix torque customs dcustom; do
		[ -n "$id" ] || continue
		local pdir="$skel/products/$id-$arch" adir="$skel/artifacts/products/$id-$arch"
		local cdir="" c="" var="" lib_src=""
		mkdir -p "$pdir/config/$id" "$pdir/config/shared/system"
		mkdir -p "$adir/runtime/lib" "$adir/runtime/plugins" "$adir/runtime/qml_modules" "$adir/runtime/fonts" "$adir/usb"
		printf 'source = "factory"\n' >"$pdir/config/$id/${prefix}_pipeline.toml"
		printf 'scale = "1.0"\n' >"$pdir/config/$id/${prefix}_calibration.toml"
		printf 'name = "factory-company"\n' >"$pdir/config/shared/system/company.toml"
		printf 'level = "info"\n' >"$pdir/config/shared/system/logging.toml"
		: >"$adir/runtime/lib/libx.so"; : >"$adir/runtime/plugins/p.so"
		: >"$adir/runtime/qml_modules/qm"; : >"$adir/runtime/fonts/f.ttf"
		printf '#!/bin/sh\necho %s\n' "$crate" >"$adir/runtime/$crate"; chmod +x "$adir/runtime/$crate"
		: >"$adir/usb/upgrade.tar.gz"
		var="FD_LIB_$id"; lib_src="${!var:-}"
		[ -n "$lib_src" ] || lib_src="$RELEASE_ROOT/products/$id-$arch/load-charts"
		if [ -d "$lib_src" ]; then
			mkdir -p "$pdir/load-charts"; cp -a "$lib_src/." "$pdir/load-charts/"
		fi
		local -a cs=()
		IFS=',' read -r -a cs <<<"$customs"
		for c in "${cs[@]}"; do
			[ "$c" = "$dcustom" ] && continue   # 默认定制 = 出厂集本身, 快照不出目录
			cdir="$skel/custom/$id/$c/config"
			mkdir -p "$cdir/shared/system" "$cdir/$id"
			printf 'name = "custom-%s-%s"\n' "$id" "$c" >"$cdir/shared/system/company.toml"
			printf 'custom = "%s"\n' "$c" >"$cdir/$id/${prefix}_mqtt.toml"
		done
	done < <(tsv_rows "$TSV")
}

# run_fd <名> <skel> <参数...>: 设备根清空后跑一次出厂脚本; 输出 → $TMP/<名>.out, adb 日志 → $TMP/<名>.adb.log
# devroot 预置真机一定有的 /etc 与 /dev/null (出厂脚本 shell 命令里的 2>/dev/null 会被假 adb 搬到这里)
run_fd() {
	local name="$1" skel="$2" rc=0
	shift 2
	rm -rf "$skel/devroot"; mkdir -p "$skel/devroot/dev" "$skel/devroot/etc" "$skel/tmp"
	: >"$skel/devroot/dev/null"
	: >"$TMP/$name.adb.log"
	env -u ANDROID_SERIAL PATH="$FAKE_BIN:$PATH" TMPDIR="$skel/tmp" \
		FAKE_ADB_ROOT="$skel/devroot" FAKE_ADB_LOG="$TMP/$name.adb.log" \
		bash "$skel/deploy/factory-deploy.sh" "$@" <"$FD_STDIN" >"$TMP/$name.out" 2>&1
	rc=$?
	if [ -n "$FD_DUMP" ]; then
		mkdir -p "$FD_DUMP"; cp "$TMP/$name.out" "$TMP/$name.adb.log" "$FD_DUMP/"
	fi
	return $rc
}

first_idx() { grep -nE -- "$2" "$1" | head -n 1 | cut -d: -f1; }   # <日志> <正则> → 首条匹配行号
last_idx()  { grep -nE -- "$2" "$1" | tail -n 1 | cut -d: -f1; }   # <日志> <正则> → 末条匹配行号

# push_re <车型> <架构> <类别> → 该类别 adb push 行的正则。
# 类别: prog 程序 / fact 出厂集 / cust:<定制> / lc 载荷表 / usb 最小 USB 包 / auto32|auto64 自启
push_re() {
	case "$3" in
		prog)   printf '^push [^ ]*/artifacts/products/%s-%s/runtime/' "$1" "$2" ;;
		fact)   printf '^push [^ ]*/products/%s-%s/config/[^ ]+ %s/config/' "$1" "$2" "$DEVICE_DIR" ;;
		cust:*) printf '^push [^ ]*/custom/%s/%s/config/[^ ]+ %s/config/' "$1" "${3#cust:}" "$DEVICE_DIR" ;;
		lc)     printf '^push [^ ]*_load_charts\.toml ' ;;
		usb)    printf '^push [^ ]*/usb/upgrade\.tar\.gz ' ;;
		auto32) printf '^push [^ ]+ /etc/init\.d/pre_init/S10qt-app-%s%s' "$1" '$' ;;
		auto64) printf '^push [^ ]+ %s/kiosk-launch\.sh%s' "$DEVICE_DIR" '$' ;;
	esac
}
auto_push_re() { if [ "$2" = arm32 ]; then push_re "$1" "$2" auto32; else push_re "$1" "$2" auto64; fi; }
push_count() { grep -cE -- "$(push_re "$2" "$3" "$4")" "$1" || true; }

# check_push_order <日志> <车型> <架构> <定制或空> <带载荷表库 0|1> → 返回不满足的条数
# 擦除先于一切推送; 出厂三步: 程序 (运行时 + 可执行 + 最小 USB 包) < 出厂集 < 定制 (选了才有) < 载荷表 (带库才推) < 自启
check_push_order() {
	local log="$1" id="$2" arch="$3" custom="$4" has_lib="$5" bad=0
	local are="" purge_first="" p_last="" f_first="" f_last="" c_last="" l_last="" a_first=""
	are="$(auto_push_re "$id" "$arch")"
	purge_first="$(first_idx "$log" '^shell rm -rf /data/local/tmp/qt-rust-demo/config ')"
	p_last="$(last_idx "$log" "$(push_re "$id" "$arch" prog)")"
	f_first="$(first_idx "$log" "$(push_re "$id" "$arch" fact)")"
	f_last="$(last_idx "$log" "$(push_re "$id" "$arch" fact)")"
	a_first="$(first_idx "$log" "$are")"
	if [ -z "$purge_first" ] || [ -n "$p_last" ] && [ "$purge_first" -gt "$p_last" ]; then
		bad=$((bad + 1)); echo "     出厂擦除 (行 $purge_first) 应先于第一条推送"
	fi
	if [ -z "$p_last" ] || [ -z "$f_first" ] || [ "$p_last" -ge "$f_first" ]; then
		bad=$((bad + 1)); echo "     程序 (末行 $p_last) 应全部排在出厂集 (首行 $f_first) 之前"
	fi
	if [ "$(push_count "$log" "$id" "$arch" usb)" -ne 1 ]; then bad=$((bad + 1)); echo "     最小 USB 包应推 1 次"; fi
	if [ -n "$custom" ]; then
		c_last="$(last_idx "$log" "$(push_re "$id" "$arch" "cust:$custom")")"
		if [ -z "$c_last" ] || [ "$c_last" -le "$f_last" ]; then
			bad=$((bad + 1)); echo "     定制 $custom (末行 $c_last) 应排在出厂集 (末行 $f_last) 之后"
		fi
	fi
	if [ "$has_lib" = "1" ]; then
		l_last="$(last_idx "$log" "$(push_re "$id" "$arch" lc)")"
		if [ -z "$l_last" ] || [ "$l_last" -le "${c_last:-$f_last}" ]; then
			bad=$((bad + 1)); echo "     载荷表 (末行 $l_last) 应排在出厂集/定制之后"
		fi
	fi
	if [ -z "$a_first" ] || [ "$a_first" -le "${l_last:-${c_last:-$f_last}}" ]; then
		bad=$((bad + 1)); echo "     自启 (首行 $a_first) 应排在最后"
	elif [ -n "$(sed -n "$a_first,\$p" "$log" | grep -E "^push [^ ]+ $DEVICE_DIR/(config|lib|plugins|qml_modules|fonts)/|^push [^ ]*/runtime/")" ]; then
		# 自启之后还允许推 S98ec200a / S49weston 这类开机配套件, 但配置与程序必须在自启之前推完
		bad=$((bad + 1)); echo "     自启 (行 $a_first) 之后不应再推配置或程序"
	fi
	return $bad
}

# check_device_files <devroot> <skel> <车型> <架构> <定制或空> <带载荷表库 0|1> <清单 prefix> → 设备端 config 文件集 =
# 出厂集 ∪ 定制 (同路径文件取定制值, 其余取出厂值) ∪ 生成的载荷表两份 (带库才有)
check_device_files() {
	local root="$1" skel="$2" id="$3" arch="$4" custom="$5" want="$TMP/want.files" got="$TMP/got.files"
	local fcfg="$skel/products/$id-$arch/config" ccfg="" rel="" src="" has_lib="${6:-0}" prefix="$7"
	[ -n "$custom" ] && ccfg="$skel/custom/$id/$custom/config"
	( cd "$fcfg" && find . -type f | sed 's#^\./##' | sort ) >"$want"
	if [ -n "$ccfg" ]; then
		( cd "$ccfg" && find . -type f | sed 's#^\./##' | sort ) >>"$want"
		sort -u -o "$want" "$want"
	fi
	if [ "$has_lib" = "1" ]; then
		printf '%s/calibration/%s_load_charts.toml\n%s/%s_working_condition.toml\n' "$id" "$prefix" "$id" "$prefix" >>"$want"
		sort -u -o "$want" "$want"
	fi
	( cd "$root$DEVICE_DIR/config" && find . -type f | sed 's#^\./##' | sort ) >"$got"
	if ! diff -u "$want" "$got" >"$TMP/files.diff"; then
		echo "     设备端 config 文件集与 出厂集∪定制 不一致 (- 期望 + 实际):"; sed 's/^/       /' "$TMP/files.diff" | head -n 20
		return 1
	fi
	while IFS= read -r rel; do
		src="$fcfg/$rel"
		if [ -n "$ccfg" ] && [ -f "$ccfg/$rel" ]; then src="$ccfg/$rel"; fi
		[ -f "$src" ] || continue   # 生成的载荷表文件不在这里比内容 (c_torque 单独查)
		if ! cmp -s "$src" "$root$DEVICE_DIR/config/$rel"; then
			echo "     config/$rel 内容应为 $src 的值"; return 1
		fi
	done <"$want"
	[ -x "$root$DEVICE_DIR/$skel_crate" ] || { echo "     设备端程序 $DEVICE_DIR/$skel_crate 应可执行"; return 1; }
	[ -f "$root$DEVICE_DIR/lib/libx.so" ] && [ -f "$root$DEVICE_DIR/upgrade.tar.gz" ] || { echo "     运行时/最小 USB 包未落地"; return 1; }
}

# check_autostart <日志> <devroot> <车型> <架构> <skel> → 自启脚本落盘内容 = 推送源;
# ARM32 = deploy/device/pre_init-S10qt-app 原样; ARM64 = 模板首行 + PRODUCT=<车型> + 其余原样
check_autostart() {
	local log="$1" root="$2" id="$3" arch="$4" skel="$5" dst="" line="" src="" tmpl=""
	if [ "$arch" = arm32 ]; then dst="/etc/init.d/pre_init/S10qt-app-$id"; else dst="$DEVICE_DIR/kiosk-launch.sh"; fi
	line="$(grep -E "^push [^ ]+ $dst\$" "$log" | head -n 1)"
	[ -n "$line" ] || { echo "     没有推送自启脚本到 $dst"; return 1; }
	src="${line#push }"; src="${src%" $dst"}"
	# ARM64 的推送源是出厂脚本渲染出的临时文件 (脚本退出时已清掉), 只能和期望渲染结果比
	if [ -f "$src" ]; then
		cmp -s "$src" "$root$dst" || { echo "     设备端 $dst 与推送源不一致"; return 1; }
	elif [ "$arch" = arm32 ]; then
		echo "     ARM32 推送源 $src 应为发布仓里的固定文件"; return 1
	fi
	if [ "$arch" = arm32 ]; then
		tmpl="$skel/deploy/device/pre_init-S10qt-app"
		[ -f "$tmpl" ] || return 0
		cmp -s "$tmpl" "$root$dst" || { echo "     $dst 应与 deploy/device/pre_init-S10qt-app 逐字节一致"; return 1; }
	else
		tmpl="$skel/deploy/device/kiosk-launch-arm64.sh"
		[ -f "$tmpl" ] || return 0
		{ head -n 1 "$tmpl"; printf 'PRODUCT=%s\n' "$id"; tail -n +2 "$tmpl"; } >"$TMP/kiosk.rendered"
		cmp -s "$TMP/kiosk.rendered" "$root$dst" || { echo "     kiosk-launch.sh 应为模板首行 + PRODUCT=$id + 其余原样"; return 1; }
	fi
}

# deploy_and_check <用例名> <skel> <定制或空> <车型行 id model arch board crate prefix torque customs default_custom>
#   → 跑一次出厂部署并检查推送顺序、设备端文件集与内容、自启; 返回不满足条数
deploy_and_check() {
	local name="$1" skel="$2" custom="$3" rc=0 bad=0 has_lib=0 has_dir=0 eff=""
	shift 3
	local id="$1" arch="$3" crate="$5" dcustom="$9"
	local -a args=(--product "$id" --skip-verify --skip-flash --yes)
	[ -d "$skel/products/$id-$arch/load-charts" ] && has_lib=1
	[ -n "$custom" ] && [ -d "$skel/custom/$id/$custom" ] && has_dir=1
	eff="$custom"; [ "$has_dir" = "1" ] || eff=""   # 没有目录的定制不产生推送
	[ -n "$custom" ] && args+=(--custom "$custom")
	FAKE_ADB_APP="$crate" run_fd "$name" "$skel" "${args[@]}"
	rc=$?
	if [ "$rc" -ne 0 ]; then
		echo "     退出码 $rc"; show_out "$TMP/$name.out"; return 1
	fi
	check_push_order "$TMP/$name.adb.log" "$id" "$arch" "$eff" "$has_lib" && : || bad=$((bad + $?))
	skel_crate="$crate" check_device_files "$skel/devroot" "$skel" "$id" "$arch" "$eff" "$has_lib" "$(tsv_field "$skel/vehicles.tsv" "$id" prefix)" && : || bad=$((bad + 1))
	check_autostart "$TMP/$name.adb.log" "$skel/devroot" "$id" "$arch" "$skel" && : || bad=$((bad + 1))
	if [ -n "$(grep -E "^push [^ ]*/custom/" "$TMP/$name.adb.log" | grep -vE "^push [^ ]*/custom/$id/")" ]; then
		bad=$((bad + 1)); echo "     定制只应推 custom/$id/ 下的文件"
	fi
	if [ "$has_dir" = "0" ] && [ "$custom" = "$dcustom" ] && ! has "$TMP/$name.out" "即出厂集默认"; then
		bad=$((bad + 1)); echo "     默认定制没有目录: 应说明没有要盖的文件"
	fi
	return $bad
}
skel_crate=""
# tsv_field <清单> <车型 id> <列名> → 该车型在该列的值 (awk 按制表符切分, 空列不丢)
tsv_field() {
	local col="" line=""
	col="$(head -n 1 "$1" | tr '\t' '\n' | grep -nxF -- "$3" | cut -d: -f1)"
	[ -n "$col" ] || return 1
	line="$(awk -F'\t' -v id="$2" '$1 == id { print; exit }' "$1")"
	[ -n "$line" ] || return 1
	printf '%s\n' "$line" | awk -F'\t' -v c="$col" '{ print $c }'
}

# ---- 用例 ----
c_list() {
	local skel="$TMP/skel-list" want="" got=""
	mk_skel "$skel"
	run_fd list "$skel" --list
	check_rc 0 $? "--list 退出码"
	want="$(tail -n +2 "$TSV" | cut -f1 | tr '\n' ' ')"; want="${want% }"
	got="$(tr '\n' ' ' <"$TMP/list.out")"; got="${got% }"
	if [ "$got" = "$want" ]; then pass "--list 输出 = vehicles.tsv 的 id 列 (按行序): $got"; else fail "--list 输出应为 '$want', 实际 '$got'"; fi
	run_fd help "$skel" --help
	check_rc 0 $? "--help 退出码"
	has "$TMP/help.out" "vehicles.tsv" && pass "--help 提到产品来源 vehicles.tsv" || fail "--help 未提到 vehicles.tsv"
}

c_tsv_missing() {
	local skel="$TMP/skel-tsv-missing"
	mk_skel "$skel"
	rm "$skel/vehicles.tsv"
	run_fd tsv-missing-list "$skel" --list
	check_rc 1 $? "缺 vehicles.tsv: --list 退出 1"
	has "$TMP/tsv-missing-list.out" "缺少产品清单" && has "$TMP/tsv-missing-list.out" "vehicles.tsv" && pass "缺 vehicles.tsv: 报错「缺少产品清单」并指出清单路径" || { fail "缺 vehicles.tsv: 报错应指出清单路径"; show_out "$TMP/tsv-missing-list.out"; }
	run_fd tsv-missing-run "$skel" --product folding --dry-run --skip-verify --skip-flash --yes
	check_rc_nonzero $? "缺 vehicles.tsv: --dry-run 退出非 0"
	run_fd tsv-missing-help "$skel" --help
	check_rc 0 $? "缺 vehicles.tsv: --help 仍可看用法"
	check "缺 vehicles.tsv: 不碰设备" test '!' -s "$TMP/tsv-missing-run.adb.log"
}

c_tsv_invalid() {
	local skel="$TMP/skel-tsv-invalid" hdr="$TSV_HEADER" item="" label="" content="" rc=0 bad=0
	local row=$'folding\tSZ-F1\tarm32\trk3506\tqt-app-folding\tfolding\t0\tstandard\tstandard'
	local -a bad_tsv=(
		"表头不符|${hdr/model/型号}"
		"列数不足|${row%$'\tstandard'}"
		"架构非法|${row/arm32/armv7}"
		"力矩标志非 0/1|${row/$'\t0\tstandard\t'/$'\t2\tstandard\t'}"
		"定制清单缺 standard|${row/$'\tstandard\tstandard'/$'\tcust-a\tcust-a'}"
		"默认定制不在定制清单|${row/$'\tstandard\tstandard'/$'\tstandard,cust-a\tcust-b'}"
		"车型 id 重复|${hdr}"$'\n'"${row}"$'\n'"${row}"
		"车型 id 含空格|${row/folding/fold ing}"
		"只有表头没有车型|${hdr}"
	)
	mk_skel "$skel"
	for item in "${bad_tsv[@]}"; do
		label="${item%%|*}"; content="${item#*|}"
		printf '%s\n' "$content" >"$skel/vehicles.tsv"
		run_fd tsv-invalid "$skel" --list
		rc=$?
		if [ "$rc" -eq 0 ] || has "$TMP/tsv-invalid.out" "unbound variable"; then
			fail "清单非法 ($label): 应明确报错退出非 0 (rc=$rc)"; show_out "$TMP/tsv-invalid.out"; bad=$((bad + 1))
		else
			pass "清单非法 ($label): --list 报错退出非 0"
		fi
	done
	[ "$bad" -eq 0 ]
}

c_bad_product() {
	local skel="$TMP/skel-bad-product"
	mk_skel "$skel"
	run_fd bad-product "$skel" --product nosuch --dry-run --skip-verify --skip-flash --yes
	check_rc 1 $? "非法产品: 退出码 1"
	if has "$TMP/bad-product.out" "nosuch" && has "$TMP/bad-product.out" "newcrane"; then pass "非法产品: 报错点名该产品并列出清单里的车型"; else fail "非法产品: 报错应点名产品并列出可用车型"; fi
	check "非法产品: 不碰设备" test '!' -s "$TMP/bad-product.adb.log"
	run_fd bad-product-lb "$skel" --product nosuch --list-boot
	check_rc_nonzero $? "非法产品 --list-boot: 退出非 0"
}

c_bad_custom() {
	local skel="$TMP/skel-bad-custom"
	mk_skel "$skel"
	run_fd bad-custom-1 "$skel" --product folding --custom cust-a --dry-run --skip-verify --skip-flash --yes
	check_rc 1 $? "--custom 不在该车型 customs: 退出码 1"
	if has "$TMP/bad-custom-1.out" "cust-a" && has "$TMP/bad-custom-1.out" "standard"; then pass "--custom 非法: 报错列出该车型的定制清单"; else fail "--custom 非法: 报错应列出该车型的定制清单"; fi
	run_fd bad-custom-2 "$skel" --product truckcrane --custom nosuch --skip-verify --skip-flash --yes
	check_rc 1 $? "--custom 不存在 (非干跑): 退出码 1"
	check "--custom 非法: 不碰设备" test '!' -s "$TMP/bad-custom-2.adb.log"
}

c_custom_dir_missing() {
	local skel="$TMP/skel-custom-dir-missing"
	mk_skel "$skel"
	rm -rf "$skel/custom/truckcrane/standard"   # 非默认定制: 清单里有, 快照没出目录
	run_fd custom-dir-missing "$skel" --product truckcrane --custom standard --skip-verify --skip-flash --yes
	check_rc 3 $? "选了非默认定制但缺 custom/<车型>/<定制> 目录: 退出码 3 (部署失败)"
	has "$TMP/custom-dir-missing.out" "custom/truckcrane/standard" && pass "缺定制目录: 报错指出目录" || fail "缺定制目录: 报错未指出目录"
	check "缺定制目录: 先失败, 未擦除也未推送设备" test '!' -s "$TMP/custom-dir-missing.adb.log"
}

# 主仓快照对与出厂集默认逐字节一致的定制不出目录 (git 存不了空目录): 默认定制没有目录 = 没有要盖的文件, 照常部署
c_custom_default_nodir() {
	local skel="$TMP/skel-custom-default-nodir"
	mk_skel "$skel"
	[ -d "$skel/custom/truckcrane/cust-a" ] && { fail "夹具里 truckcrane 的默认定制 cust-a 不应出目录 (与出厂集一致)"; return; }
	FAKE_ADB_APP=qt-app-truckcrane run_fd default-nodir "$skel" --product truckcrane --custom cust-a --skip-verify --skip-flash --yes
	check_rc 0 $? "默认定制没有目录 (truckcrane --custom cust-a): 出厂部署照常退出 0"
	has "$TMP/default-nodir.out" "即出厂集默认" && pass "默认定制没有目录: 说明没有要盖的文件" || { fail "默认定制没有目录: 未说明没有要盖的文件"; show_out "$TMP/default-nodir.out"; }
	check "默认定制没有目录: 不推任何定制文件" test -z "$(grep -E '^push [^ ]*/custom/' "$TMP/default-nodir.adb.log")"
}

# 定制目录按车型出: grabber / newcrane / truckcrane 都有同名定制, 部署 grabber 时只能上 custom/grabber/ 里那一份
c_custom_per_vehicle() {
	local skel="$TMP/skel-custom-per-vehicle" f="" cfg="$DEVICE_DIR/config" other=""
	mk_skel "$skel"
	[ -d "$skel/custom/grabber/cust-a" ] && [ -d "$skel/custom/newcrane/cust-a" ] && [ -d "$skel/custom/truckcrane/standard" ] || { fail "夹具应给多个车型出同名定制目录"; return; }
	if deploy_and_check per-vehicle "$skel" cust-a grabber GR-1 arm64 rk3568-s962 qt-app-grabber grabber 0 standard,cust-a standard; then
		pass "grabber --custom cust-a: 同名定制只上 custom/grabber/cust-a/ 的文件, 出厂集之后盖上"
	else
		fail "grabber --custom cust-a: 按车型定制目录的出厂部署检查不过"
	fi
	f="$skel/devroot$cfg/grabber/grabber_mqtt.toml"
	if [ -f "$f" ] && has "$f" 'custom = "cust-a"'; then pass "设备端本车型定制文件带定制值"; else fail "设备端 grabber/grabber_mqtt.toml 应为定制值"; fi
	other="$(cd "$skel/devroot$cfg" && find . -type f \( -name 'new_crane_mqtt.toml' -o -name 'truck_crane_mqtt.toml' -o -name 'folding_mqtt.toml' \) | sed 's#^\./##')"
	[ -z "$other" ] && pass "设备端没有别的车型的同名定制文件" || fail "别的车型的定制文件上了设备: $other"
}

# 仓库自带的 vehicles.tsv (主仓工具生成, 出厂快照时覆盖): 真脚本 --list 能读, 与清单行序一致, 制品目录都在清单里
c_repo_tsv() {
	local tsv="$RELEASE_ROOT/vehicles.tsv" want="" got="" d="" bad="" nf=""
	[ "$FD_SCRIPT" = "$RELEASE_ROOT/deploy/factory-deploy.sh" ] || return 0   # 换脚本对照时不查仓库清单
	[ -f "$tsv" ] || { fail "发布仓根应带一份 vehicles.tsv: $tsv"; return; }
	got="$(cd "$RELEASE_ROOT" && bash "$FD_SCRIPT" --list 2>"$TMP/repo-tsv.err")"
	check_rc 0 $? "仓库自带的 vehicles.tsv: 真脚本 --list 退出码" || show_out "$TMP/repo-tsv.err"
	want="$(tail -n +2 "$tsv" | cut -f1 | tr '\n' ' ')"; want="${want% }"
	got="$(tr '\n' ' ' <<<"$got")"; got="${got% }"
	[ "$got" = "$want" ] && pass "--list = vehicles.tsv 的 id 列 ($got)" || fail "--list 应为 '$want', 实际 '$got'"
	for d in "$RELEASE_ROOT"/products/*/; do
		d="${d%/}"; d="${d##*/}"
		tail -n +2 "$tsv" | awk -F'\t' '{ print $1 "-" $3 }' | grep -qxF -- "$d" || bad="$bad $d"
	done
	[ -z "$bad" ] && pass "发布仓 products/ 下的车型都在清单里" || fail "发布仓有制品目录但清单缺车型:$bad"
	# 行格式: 只有 LF, 每行 9 列
	nf="$(awk -F'\t' '{ print NF }' "$tsv" | sort -u | tr '\n' ' ')"
	if ! grep -q "$(printf '\r')" "$tsv" && [ "$nf" = "9 " ]; then pass "vehicles.tsv 无 CR、每行 9 列"; else fail "vehicles.tsv 应无 CR 且每行 9 列 (列数: $nf)"; fi
}

# shared-*: 新旧脚本都应满足的行为 (等价性对照用 FD_SCRIPT / FD_DEVICE_DIR 换脚本)
c_shared_push() {
	local skel="$TMP/skel-push" id model arch board crate prefix torque customs dcustom c=""
	local -a cs=()
	mk_skel "$skel"
	while IFS=$'\37' read -r id model arch board crate prefix torque customs dcustom; do
		[ -n "$id" ] || continue
		if deploy_and_check "push-$id" "$skel" "" "$id" "$model" "$arch" "$board" "$crate" "$prefix" "$torque" "$customs" "$dcustom"; then
			pass "$id 不带定制: 擦除 → 程序 → 出厂集 → (载荷表) → 自启, 设备端文件集 = 出厂集"
		else
			fail "$id 不带定制的出厂部署检查不过"
		fi
		IFS=',' read -r -a cs <<<"$customs"
		for c in "${cs[@]}"; do
			if deploy_and_check "push-$id-$c" "$skel" "$c" "$id" "$model" "$arch" "$board" "$crate" "$prefix" "$torque" "$customs" "$dcustom"; then
				pass "$id --custom $c: 定制在出厂集之后盖上 (默认定制没有目录则不盖), 同路径文件带定制值, 只推 custom/$id/ 下的文件"
			else
				fail "$id --custom $c 的出厂部署检查不过"
			fi
		done
	done < <(tsv_rows "$TSV")
}

c_shared_dry_run() {
	local skel="$TMP/skel-dry-run" id model arch board crate prefix torque customs dcustom bad=0
	mk_skel "$skel"
	while IFS=$'\37' read -r id model arch board crate prefix torque customs dcustom; do
		[ -n "$id" ] || continue
		run_fd "dry-$id" "$skel" --product "$id" --dry-run --skip-verify --skip-flash --yes
		if [ $? -eq 0 ] && [ ! -s "$TMP/dry-$id.adb.log" ]; then
			pass "$id --dry-run: 退出 0 且没有任何设备操作"
		else
			fail "$id --dry-run 应退出 0 且不碰设备"; show_out "$TMP/dry-$id.out"; bad=$((bad + 1))
		fi
	done < <(tsv_rows "$TSV")
	[ "$bad" -eq 0 ]
}

c_torque() {
	local skel="$TMP/skel-torque" lib_keys="" key=""
	mk_skel "$skel"
	# 力矩车型 + 发布仓带载荷表库 (truckcrane): 生成并以清单 prefix 推送
	lib_keys="$(grep -E '^\[charts\.' "$skel/products/truckcrane-arm32/load-charts/load-charts.toml" | sed -E 's/^\[charts\.([^]]+)\].*/\1/' | paste -sd' ' -)"
	[ -n "$lib_keys" ] || { fail "夹具缺 products/truckcrane-arm32/load-charts 库"; return; }
	key="${lib_keys%% *}"
	run_fd torque-list "$skel" --product truckcrane --list-load-charts
	check_rc 0 $? "带库力矩车型 --list-load-charts 退出码"
	has "$TMP/torque-list.out" "$key" && pass "--list-load-charts 列出库里的工况 ($key)" || fail "--list-load-charts 未列出库里的工况"
	run_fd torque-all "$skel" --list-load-charts
	check_rc 0 $? "不带 --product 的 --list-load-charts 退出码"
	has "$TMP/torque-all.out" "truckcrane" && pass "不带 --product: 逐个带库力矩车型列出" || fail "不带 --product 的 --list-load-charts 未列出车型"
	FAKE_ADB_APP=qt-app-truckcrane run_fd torque-gen "$skel" --product truckcrane --load-charts "$key" --skip-verify --skip-flash --yes
	check_rc 0 $? "--load-charts $key 出厂部署退出码"
	root="$skel/devroot" key="$key" bash -c '[ -f "$root/data/local/tmp/qt-rust-demo/config/truckcrane/calibration/truck_crane_load_charts.toml" ] && grep -q "key = \"$key\"" "$root/data/local/tmp/qt-rust-demo/config/truckcrane/calibration/truck_crane_load_charts.toml" && grep -q "selected_key = \"$key\"" "$root/data/local/tmp/qt-rust-demo/config/truckcrane/truck_crane_working_condition.toml"' \
		&& pass "载荷表按清单 prefix 落到 config/truckcrane/calibration/ 与 config/truckcrane/, selected_key = $key" \
		|| fail "载荷表/工况文件未按 prefix 落盘或 selected_key 不对"
	check_push_order "$TMP/torque-gen.adb.log" truckcrane arm32 "" 1 && pass "载荷表推送排在出厂集之后、自启之前" || fail "载荷表推送顺序不对"
	# 力矩车型但发布仓不带库 (tripulley): 出厂照常, 提示手工拷贝; 显式要载荷表则报错
	FAKE_ADB_APP=qt-app-tripulley run_fd torque-nolib "$skel" --product tripulley --skip-verify --skip-flash --yes
	check_rc 0 $? "力矩车型不带库: 出厂部署照常退出 0"
	has "$TMP/torque-nolib.out" "products/tripulley-arm32/load-charts" && pass "力矩车型不带库: 提示载荷表库路径 (需手工拷贝)" || fail "力矩车型不带库: 未提示载荷表库路径"
	run_fd torque-nolib-set "$skel" --product tripulley --load-charts "$key" --dry-run --skip-verify --skip-flash --yes
	check_rc_nonzero $? "力矩车型不带库: --load-charts 报错"
	run_fd torque-nolib-list "$skel" --product tripulley --list-load-charts
	check_rc_nonzero $? "力矩车型不带库: --list-load-charts 报错"
	# 非力矩车型: 载荷表参数一律拒绝
	run_fd torque-off "$skel" --product folding --load-charts "$key" --dry-run --skip-verify --skip-flash --yes
	check_rc_nonzero $? "非力矩车型: --load-charts 报错"
	run_fd torque-off-list "$skel" --product folding --list-load-charts
	check_rc_nonzero $? "非力矩车型: --list-load-charts 报错"
	# 开关只认清单: 把力矩标志换到别的车型, 行为跟着标志走
	sed -E 's/^(tripulley\t.*)\t1\t/\1\t0\t/; s/^(newcrane\t.*)\t0\t/\1\t1\t/' "$skel/vehicles.tsv" >"$skel/vehicles.tsv.new"
	mv "$skel/vehicles.tsv.new" "$skel/vehicles.tsv"
	run_fd torque-flag-off "$skel" --product tripulley --load-charts "$key" --dry-run --skip-verify --skip-flash --yes
	check_rc_nonzero $? "清单把 tripulley 改成 0: --load-charts 报错"
	run_fd torque-flag-on "$skel" --product newcrane --list-load-charts
	check_rc_nonzero $? "清单把 newcrane 改成 1 (无库): --list-load-charts 报错"
}

c_acceptance() {
	local skel="$TMP/skel-acceptance"
	mk_skel "$skel"
	FAKE_ADB_APP="" run_fd acceptance "$skel" --product folding --skip-verify --skip-flash --yes
	check_rc 4 $? "冷启动 60s 内未见进程: 退出码 4 (验收失败)"
	has "$TMP/acceptance.adb.log" "reboot" && pass "验收前已重启设备" || fail "验收前未重启设备"
}

c_list_boot() {
	local skel="$TMP/skel-list-boot"
	mk_skel "$skel"
	run_fd list-boot-folding "$skel" --product folding --list-boot
	check_rc 0 $? "带 boot-variants 的板型 --list-boot 退出码"
	has "$TMP/list-boot-folding.out" "rk3506" && pass "--list-boot 按清单 board 列变体" || fail "--list-boot 未按清单 board 列变体"
	run_fd list-boot-grabber "$skel" --product grabber --list-boot
	check_rc_nonzero $? "无 boot-variants 的板型 --list-boot 退出非 0"
	run_fd list-boot-all "$skel" --list-boot
	check_rc 0 $? "不带 --product 的 --list-boot 退出码"
}

c_device_scripts() {
	local skel="$TMP/skel-device-scripts" init="" rc=0
	mk_skel "$skel"
	FAKE_ADB_APP=qt-app-newcrane run_fd devscripts "$skel" --product newcrane --skip-verify --skip-flash --yes
	check_rc 0 $? "清单外新车型 newcrane 出厂部署退出码"
	# 共用开机脚本: 产品只看安装名
	init="$skel/devroot/etc/init.d/pre_init/S10qt-app-newcrane"
	[ -f "$init" ] || { fail "自启应落盘 /etc/init.d/pre_init/S10qt-app-newcrane"; return; }
	pass "自启落盘名不变: /etc/init.d/pre_init/S10qt-app-newcrane"
	sh "$init" status >"$TMP/init-status.out" 2>&1; rc=$?
	if [ "$rc" -ne 0 ] && has "$TMP/init-status.out" "qt-app-newcrane is not running"; then pass "开机脚本按安装名取到产品 newcrane"; else fail "开机脚本没按安装名取到产品"; show_out "$TMP/init-status.out"; fi
	sh "$skel/deploy/device/pre_init-S10qt-app" status >"$TMP/init-noprod.out" 2>&1; rc=$?
	if [ "$rc" -eq 1 ] && has "$TMP/init-noprod.out" "cannot derive product"; then pass "开机脚本取不到产品 (直接跑模板): 报错退出 1"; else fail "开机脚本取不到产品时应报错退出 1"; show_out "$TMP/init-noprod.out"; fi
	PRODUCT=abc sh "$skel/deploy/device/pre_init-S10qt-app" status >"$TMP/init-env.out" 2>&1; rc=$?
	if [ "$rc" -ne 0 ] && has "$TMP/init-env.out" "qt-app-abc is not running"; then pass "开机脚本 PRODUCT=<产品> 可显式指定"; else fail "开机脚本 PRODUCT=<产品> 未生效"; show_out "$TMP/init-env.out"; fi
	# ARM64 启动脚本: 设备端 kiosk-launch.sh 是固定名, 产品渲染在第 2 行 (shared-push 的 grabber 已核对落盘内容);
	# 模板自身缺 PRODUCT 直接报错, 不执行任何动作
	sh "$skel/deploy/device/kiosk-launch-arm64.sh" >"$TMP/kiosk-noprod.out" 2>&1; rc=$?
	if [ "$rc" -eq 2 ] && has "$TMP/kiosk-noprod.out" "PRODUCT"; then pass "kiosk 模板缺 PRODUCT: 报错退出 2"; else fail "kiosk 模板缺 PRODUCT 应报错退出 2"; show_out "$TMP/kiosk-noprod.out"; fi
}

c_guide() {
	local skel="$TMP/skel-guide"
	mk_skel "$skel"
	# 引导只走到取消: 选第 1 个车型 → 输一个不在该车型 customs 里的定制 (应重问) → EOF 取消, 退出 0
	printf '1\ncust-a\n' >"$TMP/guide.stdin"
	FD_STDIN="$TMP/guide.stdin" run_fd guide "$skel" --guide
	check_rc 0 $? "引导取消: 退出码 0"
	local id=""
	for id in $(tail -n +2 "$TSV" | cut -f1); do
		has "$TMP/guide.out" "$id" || { fail "引导菜单未列出清单车型 $id"; return; }
	done
	pass "引导菜单列出 vehicles.tsv 全部车型"
	has "$TMP/guide.out" "standard" && pass "引导对不在车型 customs 里的定制重问并给出可选值" || fail "引导未校验定制"
	check "引导取消: 不碰设备" test '!' -s "$TMP/guide.adb.log"
}

CASES=(
	"list:c_list"
	"tsv-missing:c_tsv_missing"
	"tsv-invalid:c_tsv_invalid"
	"bad-product:c_bad_product"
	"bad-custom:c_bad_custom"
	"custom-dir-missing:c_custom_dir_missing"
	"custom-default-nodir:c_custom_default_nodir"
	"custom-per-vehicle:c_custom_per_vehicle"
	"repo-tsv:c_repo_tsv"
	"shared-push:c_shared_push"
	"shared-dry-run:c_shared_dry_run"
	"torque:c_torque"
	"acceptance:c_acceptance"
	"list-boot:c_list_boot"
	"device-scripts:c_device_scripts"
	"guide:c_guide"
)

main() {
	local entry="" name="" fn=""
	echo "factory-deploy 自测"
	echo "  出厂脚本: $FD_SCRIPT"
	echo "  设备脚本: $FD_DEVICE_DIR"
	mk_fake_tools "$FAKE_BIN"
	write_fixture_tsv
	TSV="${FD_TSV:-$TMP/vehicles.tsv}"
	for entry in "${CASES[@]}"; do
		name="${entry%%:*}"; fn="${entry#*:}"
		if [ -n "$FD_CASES" ] && ! [[ "$name" =~ $FD_CASES ]]; then continue; fi
		echo; echo "== $name =="
		"$fn"
	done
	echo; echo "汇总: PASS=$PASS FAIL=$FAIL"
	[ "$FAIL" -eq 0 ]
}
TSV=""

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main
fi
