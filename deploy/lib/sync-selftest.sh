#!/bin/bash
# sync-selftest.sh — deploy/lib/sync.sh HTTP 续传/校验回归自检 (假 nginx + 临时骨架)
#
# 用法:
#   bash deploy/lib/sync-selftest.sh        # 任意 cwd 可跑; 只访问 127.0.0.1, 不碰真实 release/artifacts/
#
# 覆盖: A1 远端变长(本地旧内容续传后校验不过 -> 整份重下 -> EXIT 0)
#       A2 远端变短(本地较大, 416 后整份重下) / A3 本地缺失
#       A4 本地已正确(跳过且 0 请求) / A5 远端真坏(退出码 3, 请求次数有界)
#       A6 --verify 只校验不下载
# 退出码: 0 全部 PASS / 1 任一 FAIL

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SYNC_SRC="$RELEASE_ROOT/deploy/lib/sync.sh"
[ -f "$SYNC_SRC" ] || { echo "找不到 $SYNC_SRC" >&2; exit 1; }

TMP="$(mktemp -d /data/sync-selftest.XXXXXX)"
echo "selftest 临时目录: $TMP (退出时自动删除)"
SERVER_PID=""
cleanup() {
	if [ -n "$SERVER_PID" ]; then
		kill "$SERVER_PID" 2>/dev/null || true
		wait "$SERVER_PID" 2>/dev/null || true
	fi
	if [ -n "$TMP" ] && [ -d "$TMP" ]; then
		rm -rf "$TMP"
	fi
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/deploy/lib" "$TMP/artifacts" "$TMP/server-root"
cp "$SYNC_SRC" "$TMP/deploy/lib/sync.sh"
chmod +x "$TMP/deploy/lib/sync.sh"
SYNC="$TMP/deploy/lib/sync.sh"
MANIFEST="$TMP/artifacts/MANIFEST.sha256"
SERVER_LOG="$TMP/server.log"
: >"$SERVER_LOG"

# ---------------------------------------------------------------- 假制品库 (python3 http.server)
cat >"$TMP/fake_server.py" <<'PYEOF'
#!/usr/bin/env python3
import argparse
import email.utils
import http.server
import os
import posixpath
import threading
import urllib.parse


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "FakeNginx/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _record(self, method, status, rng):
        with self.server.log_lock:
            with open(self.server.log_path, "a", encoding="utf-8") as f:
                f.write("%s %s range=%s status=%d\n" % (method, self.path, rng or "-", status))
                f.flush()

    def _resolve(self):
        parsed = urllib.parse.urlsplit(self.path)
        raw = urllib.parse.unquote(parsed.path)
        prefix = "/product-release/"
        if not raw.startswith(prefix):
            return None
        rel = raw[len(prefix):]
        norm = posixpath.normpath(rel)
        if norm in ("", ".", "..") or norm.startswith("../") or norm.startswith("/"):
            return None
        full = os.path.join(self.server.root, norm)
        if not os.path.isfile(full):
            return None
        return full

    def _serve(self, head_only):
        rng_header = self.headers.get("Range")
        method = "HEAD" if head_only else "GET"
        path = self._resolve()
        if path is None:
            self._record(method, 404, rng_header)
            body = b"not found\n"
            self.send_response(404)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            if not head_only:
                self.wfile.write(body)
            return

        st = os.stat(path)
        size = st.st_size
        etag = '"%x-%x"' % (int(st.st_mtime), size)
        last_mod = email.utils.formatdate(st.st_mtime, usegmt=True)

        status = 200
        start = 0
        end = size - 1
        if rng_header:
            status = 416
            if rng_header.startswith("bytes="):
                spec = rng_header[len("bytes="):].split(",")[0].strip()
                if "-" in spec:
                    a, b = spec.split("-", 1)
                    if a == "":
                        try:
                            n = int(b)
                        except ValueError:
                            n = -1
                        if n > 0:
                            start = max(0, size - n)
                            end = size - 1
                            status = 206
                    else:
                        try:
                            start = int(a)
                            ok = True
                        except ValueError:
                            ok = False
                        if ok:
                            if b != "":
                                try:
                                    end = min(int(b), size - 1)
                                except ValueError:
                                    ok = False
                            else:
                                end = size - 1
                            if ok and start < size and start <= end:
                                status = 206
            if status == 416:
                self._record(method, 416, rng_header)
                self.send_response(416)
                self.send_header("Content-Range", "bytes */%d" % size)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("ETag", etag)
                self.send_header("Last-Modified", last_mod)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return

        length = end - start + 1 if size > 0 else 0
        self._record(method, status, rng_header)
        self.send_response(status)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", etag)
        self.send_header("Last-Modified", last_mod)
        self.send_header("Content-Type", "application/octet-stream")
        if status == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.send_header("Content-Length", str(length))
        self.end_headers()
        if head_only:
            return
        with open(path, "rb") as f:
            f.seek(start)
            remaining = length
            while remaining > 0:
                chunk = f.read(min(65536, remaining))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    break
                remaining -= len(chunk)

    def do_GET(self):
        self._serve(False)

    def do_HEAD(self):
        self._serve(True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--port-file", required=True)
    ap.add_argument("--log", required=True)
    args = ap.parse_args()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    srv.root = args.root
    srv.log_path = args.log
    srv.log_lock = threading.Lock()
    tmp = args.port_file + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(str(srv.server_address[1]))
    os.replace(tmp, args.port_file)
    try:
        srv.serve_forever(poll_interval=0.05)
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
PYEOF

python3 "$TMP/fake_server.py" --root "$TMP/server-root" --port-file "$TMP/port" --log "$SERVER_LOG" \
	>"$TMP/server.out" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 100); do
	[ -s "$TMP/port" ] && break
	sleep 0.05
done
if [ ! -s "$TMP/port" ]; then
	echo "假制品库启动失败:" >&2
	cat "$TMP/server.out" >&2 || true
	exit 1
fi
PORT="$(cat "$TMP/port")"
BASE="http://127.0.0.1:$PORT/product-release"

# ---------------------------------------------------------------- 工具函数
PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "PASS: $1"; }
fail() {
	FAIL=$((FAIL + 1))
	echo "FAIL: $1"
	if [ -n "${2:-}" ]; then
		printf '%s\n' "$2" | sed 's/^/    | /'
	fi
}

make_blob() {   # $1=path $2=size $3=fill char $4=prefix
	local path="$1" size="$2" ch="$3" prefix="${4:-}" need
	mkdir -p "$(dirname "$path")"
	printf '%s' "$prefix" >"$path"
	need=$((size - ${#prefix}))
	if [ "$need" -gt 0 ]; then
		head -c "$need" /dev/zero | tr '\0' "$ch" >>"$path"
	fi
}

sha_of() { sha256sum "$1" | awk '{print $1}'; }

manifest_line() {   # $1=相对路径 (server-root 下已有文件)
	printf '%s  %s' "$(sha_of "$TMP/server-root/$1")" "$1"
}

write_manifest() {
	: >"$MANIFEST"
	local line
	for line in "$@"; do printf '%s\n' "$line" >>"$MANIFEST"; done
}

run_sync() {
	OUT="$(env -u ARTIFACTS_MOUNT ARTIFACTS_URL="$BASE" bash "$SYNC" "$@" 2>&1)"
	RC=$?
}

request_count() {   # $1=url path (含 /product-release 前缀)
	local p="$1"
	[ -f "$SERVER_LOG" ] || { echo 0; return 0; }
	awk -v p="$p" '$2 == p { c++ } END { print c + 0 }' "$SERVER_LOG"
}

# ---------------------------------------------------------------- A1 远端变长 (旧脚本应红)
echo "--- A1 远端变长: 本地旧内容短, 远端新内容更长"
make_blob "$TMP/artifacts/flash/rk3506/image/a1.img" 24 'L' 'OLD-A1-'
make_blob "$TMP/server-root/flash/rk3506/image/a1.img" 48 'R' 'NEW-A1-REMOTE-'
make_blob "$TMP/server-root/products/demo/a1-product.tar.gz" 64 'P' 'PROD-'
write_manifest "$(manifest_line flash/rk3506/image/a1.img)" "$(manifest_line products/demo/a1-product.tar.gz)"
A1_WANT="$(sha_of "$TMP/server-root/flash/rk3506/image/a1.img")"
run_sync --only flash
A1_OK=1
A1_WHY=""
[ "$RC" -eq 0 ] || { A1_OK=0; A1_WHY="$A1_WHY rc=$RC(期望0)"; }
A1_GOT="$(sha_of "$TMP/artifacts/flash/rk3506/image/a1.img" 2>/dev/null || echo MISSING)"
[ "$A1_GOT" = "$A1_WANT" ] || { A1_OK=0; A1_WHY="$A1_WHY sha=$A1_GOT(期望$A1_WANT)"; }
grep -q '已同步并校验' <<<"$OUT" || { A1_OK=0; A1_WHY="$A1_WHY 输出缺「已同步并校验」"; }
[ ! -e "$TMP/artifacts/products/demo/a1-product.tar.gz" ] || { A1_OK=0; A1_WHY="$A1_WHY --only flash 却下载了 products/"; }
if [ "$A1_OK" -eq 1 ]; then pass "A1 远端变长续传失败后整份重下并校验 (rc=$RC; 输出: $(grep '已同步并校验' <<<"$OUT" | sed 's/^[[:space:]]*//' | tail -n 1))"; else fail "A1 远端变长:${A1_WHY}" "$OUT"; fi

# ---------------------------------------------------------------- A2 远端变短 (本地较大 -> 416)
echo "--- A2 远端变短: 本地旧文件比远端大"
make_blob "$TMP/artifacts/flash/rk3506/image/a2.img" 64 'O' 'OLD-A2-LONG-'
make_blob "$TMP/server-root/flash/rk3506/image/a2.img" 16 'S' 'NEW-SHORT-'
write_manifest "$(manifest_line flash/rk3506/image/a2.img)"
A2_WANT="$(sha_of "$TMP/server-root/flash/rk3506/image/a2.img")"
run_sync --only flash
A2_OK=1
A2_WHY=""
[ "$RC" -eq 0 ] || { A2_OK=0; A2_WHY="$A2_WHY rc=$RC(期望0)"; }
A2_GOT="$(sha_of "$TMP/artifacts/flash/rk3506/image/a2.img" 2>/dev/null || echo MISSING)"
[ "$A2_GOT" = "$A2_WANT" ] || { A2_OK=0; A2_WHY="$A2_WHY sha=$A2_GOT(期望$A2_WANT)"; }
grep -q '已同步并校验' <<<"$OUT" || { A2_OK=0; A2_WHY="$A2_WHY 输出缺「已同步并校验」"; }
if [ "$A2_OK" -eq 1 ]; then pass "A2 远端变短经 416 回退整份重下 (rc=$RC; 输出: $(grep '已同步并校验' <<<"$OUT" | sed 's/^[[:space:]]*//' | tail -n 1))"; else fail "A2 远端变短:${A2_WHY}" "$OUT"; fi

# ---------------------------------------------------------------- A3 本地缺失
echo "--- A3 本地缺失"
make_blob "$TMP/server-root/flash/rk3506/image/a3.img" 32 'T' 'NEW-A3-'
write_manifest "$(manifest_line flash/rk3506/image/a3.img)"
A3_WANT="$(sha_of "$TMP/server-root/flash/rk3506/image/a3.img")"
run_sync --only flash
A3_OK=1
A3_WHY=""
[ "$RC" -eq 0 ] || { A3_OK=0; A3_WHY="$A3_WHY rc=$RC(期望0)"; }
A3_GOT="$(sha_of "$TMP/artifacts/flash/rk3506/image/a3.img" 2>/dev/null || echo MISSING)"
[ "$A3_GOT" = "$A3_WANT" ] || { A3_OK=0; A3_WHY="$A3_WHY sha=$A3_GOT(期望$A3_WANT)"; }
grep -q '已同步并校验' <<<"$OUT" || { A3_OK=0; A3_WHY="$A3_WHY 输出缺「已同步并校验」"; }
if [ "$A3_OK" -eq 1 ]; then pass "A3 本地缺失整份下载 (rc=$RC; 输出: $(grep '已同步并校验' <<<"$OUT" | sed 's/^[[:space:]]*//' | tail -n 1))"; else fail "A3 本地缺失:${A3_WHY}" "$OUT"; fi

# ---------------------------------------------------------------- A4 本地已正确 (不重下) + A6 --verify 正确态
echo "--- A4 本地已正确: 不重下"
make_blob "$TMP/server-root/flash/rk3506/image/a4.img" 40 'U' 'GOOD-A4-'
mkdir -p "$TMP/artifacts/flash/rk3506/image"
cp "$TMP/server-root/flash/rk3506/image/a4.img" "$TMP/artifacts/flash/rk3506/image/a4.img"
write_manifest "$(manifest_line flash/rk3506/image/a4.img)"
A4_PATH="/product-release/flash/rk3506/image/a4.img"
A4_BEFORE="$(request_count "$A4_PATH")"
run_sync --only flash
A4_AFTER="$(request_count "$A4_PATH")"
A4_OK=1
A4_WHY=""
[ "$RC" -eq 0 ] || { A4_OK=0; A4_WHY="$A4_WHY rc=$RC(期望0)"; }
grep -q '已是最新' <<<"$OUT" || { A4_OK=0; A4_WHY="$A4_WHY 输出缺「已是最新」"; }
A4_DELTA=$((A4_AFTER - A4_BEFORE))
[ "$A4_DELTA" -eq 0 ] || { A4_OK=0; A4_WHY="$A4_WHY 该文件新增请求=$A4_DELTA(期望0)"; }
if [ "$A4_OK" -eq 1 ]; then pass "A4 本地已正确跳过且 0 请求 (rc=$RC; 输出: $(grep '已是最新' <<<"$OUT" | sed 's/^[[:space:]]*//' | tail -n 1))"; else fail "A4 本地已正确:${A4_WHY}" "$OUT"; fi

echo "--- A6a --verify 正确态: 只校验不下载"
run_sync --only flash --verify
A6A_AFTER="$(request_count "$A4_PATH")"
A6A_OK=1
A6A_WHY=""
[ "$RC" -eq 0 ] || { A6A_OK=0; A6A_WHY="$A6A_WHY rc=$RC(期望0)"; }
grep -q '校验通过' <<<"$OUT" || { A6A_OK=0; A6A_WHY="$A6A_WHY 输出缺「校验通过」"; }
A6A_DELTA=$((A6A_AFTER - A4_AFTER))
[ "$A6A_DELTA" -eq 0 ] || { A6A_OK=0; A6A_WHY="$A6A_WHY 新增请求=$A6A_DELTA(期望0)"; }
if [ "$A6A_OK" -eq 1 ]; then pass "A6a --verify 正确态 EXIT 0 且 0 请求 (输出: $(grep '校验通过' <<<"$OUT" | sed 's/^[[:space:]]*//' | tail -n 1))"; else fail "A6a --verify 正确态:${A6A_WHY}" "$OUT"; fi

# ---------------------------------------------------------------- A5 远端内容真坏 (有界重试, EXIT 3)
echo "--- A5 远端内容与清单不符 (真坏)"
make_blob "$TMP/server-root/flash/rk3506/image/a5.img" 40 'X' 'CORRUPT-A5-'
A5_WANT="$(printf '%s' 'expected-good-a5-content' | sha256sum | awk '{print $1}')"
write_manifest "$A5_WANT  flash/rk3506/image/a5.img"
A5_PATH="/product-release/flash/rk3506/image/a5.img"
A5_BEFORE="$(request_count "$A5_PATH")"
run_sync --only flash
A5_AFTER="$(request_count "$A5_PATH")"
A5_REQS=$((A5_AFTER - A5_BEFORE))
A5_OK=1
A5_WHY=""
[ "$RC" -eq 3 ] || { A5_OK=0; A5_WHY="$A5_WHY rc=$RC(期望3)"; }
grep -q '校验失败' <<<"$OUT" || { A5_OK=0; A5_WHY="$A5_WHY 输出缺「校验失败」"; }
if [ "$A5_REQS" -lt 1 ] || [ "$A5_REQS" -gt 3 ]; then A5_OK=0; A5_WHY="$A5_WHY 该文件请求次数=$A5_REQS(期望1..3有界)"; fi
[ ! -e "$TMP/artifacts/flash/rk3506/image/a5.img.part" ] || { A5_OK=0; A5_WHY="$A5_WHY 残留 .part 临时文件"; }
[ ! -e "$TMP/artifacts/flash/rk3506/image/a5.img" ] || { A5_OK=0; A5_WHY="$A5_WHY 坏文件留在正式路径"; }
if [ "$A5_OK" -eq 1 ]; then pass "A5 真坏退出码 3、有界请求 (rc=$RC, 请求=$A5_REQS; 输出: $(grep '校验失败' <<<"$OUT" | tail -n 1 | sed 's/^[[:space:]]*//'))"; else fail "A5 真坏:${A5_WHY}" "$OUT"; fi

# ---------------------------------------------------------------- A6b --verify 缺失态
echo "--- A6b --verify 缺失态: 非 0 且无 GET"
write_manifest "$A5_WANT  flash/rk3506/image/a6-missing.img"
A6B_PATH="/product-release/flash/rk3506/image/a6-missing.img"
A6B_BEFORE="$(request_count "$A6B_PATH")"
run_sync --only flash --verify
A6B_AFTER="$(request_count "$A6B_PATH")"
A6B_OK=1
A6B_WHY=""
[ "$RC" -ne 0 ] || { A6B_OK=0; A6B_WHY="$A6B_WHY rc=$RC(期望非0)"; }
grep -q '缺失' <<<"$OUT" || { A6B_OK=0; A6B_WHY="$A6B_WHY 输出缺「缺失」"; }
A6B_DELTA=$((A6B_AFTER - A6B_BEFORE))
[ "$A6B_DELTA" -eq 0 ] || { A6B_OK=0; A6B_WHY="$A6B_WHY 新增请求=$A6B_DELTA(期望0)"; }
if [ "$A6B_OK" -eq 1 ]; then pass "A6b --verify 缺失态 EXIT=$RC 且 0 请求 (输出: $(grep '缺失' <<<"$OUT" | sed 's/^[[:space:]]*//' | tail -n 1))"; else fail "A6b --verify 缺失态:${A6B_WHY}" "$OUT"; fi

echo ""
echo "汇总: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
