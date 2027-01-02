#!/bin/sh
# ARM64 车型 (qt-app-<产品>) Kiosk 启动脚本模板 - weston kiosk-shell 开机自启入口
# S49weston 启动 weston 后以 nohup 方式调用设备端的 $APP_DIR/kiosk-launch.sh。
#
# 设备端的 kiosk-launch.sh 是固定名 (S49weston 无参、不传环境变量调用)，产品只能写进文件内容:
# deploy/factory-deploy.sh / factory-deploy.ps1 安装时取本文件首行 shebang，插入一行 PRODUCT=<产品>，
# 其余原样，再推到设备端。车型清单在发布仓 vehicles.tsv，这里不列产品名。
# 模板自身可直接 `PRODUCT=<产品> sh kiosk-launch-arm64.sh` 运行 (渲染只发生在安装这一步)。
case "${PRODUCT:-}" in
'' | *[!A-Za-z0-9_-]*)
	echo "kiosk-launch: 缺少或非法 PRODUCT='${PRODUCT:-}' (发布仓 vehicles.tsv 的车型 id)；设备端副本由 deploy/factory-deploy 安装时写入，手工运行用 PRODUCT=<产品> sh ..." >&2
	exit 2
	;;
esac

APP_DIR="/data/local/tmp/qt-rust-demo"
export LD_LIBRARY_PATH="$APP_DIR/lib:/usr/lib"
export QT_PLUGIN_PATH="$APP_DIR/plugins"
export XDG_RUNTIME_DIR=/var/run
export WAYLAND_DISPLAY=wayland-0
export WAYLAND_WAIT=1
export QT_QPA_PLATFORM=wayland
export QML2_IMPORT_PATH="$APP_DIR/qml_modules"
export QT_QUICK_BACKEND=software
export FONTCONFIG_FILE="$APP_DIR/fonts/fonts.conf"
export FONTCONFIG_PATH="$APP_DIR/fonts"
export XDG_CONFIG_HOME=/tmp/qt-app-config
mkdir -p /tmp/qt-app-config
cd "$APP_DIR"
exec "$APP_DIR/qt-app-$PRODUCT" "$@"
