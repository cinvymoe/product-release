# release/Makefile — 发布仓统一入口（交互引导 / 帮助 / 出厂部署包装）
#
# 说明:
#   - 本 Makefile 只做引导与包装，不改 deploy/lib/sync.sh 与 deploy/factory-deploy.sh 的部署与保护逻辑。
#   - make deploy 会先运行 deploy/lib/sync.sh 同步制品（SKIP_SYNC=1 跳过），再用 sudo 运行 factory-deploy.sh。
#   - 缺少 PRODUCT 或 PRODUCT 非法时会报错退出非 0 并列出 8 个产品。

PRODUCTS := folding loader grabber truckcrane reachstacker tripulley excavator lorrycrane

MAKEFILE_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))

.DEFAULT_GOAL := default
.PHONY: default help guide deploy

# 当前是否选中 default 目标（显式 default 或裸 make）；用于 -n 干跑时打印帮助。
GOAL_SELECTED := $(if $(strip $(MAKECMDGOALS)),$(filter default,$(MAKECMDGOALS)),default)
DRY_RUN_MAKE := $(findstring n,$(firstword -$(MAKEFLAGS)))

# deploy 参数校验（解析期执行，make -n deploy 同样生效）。
ifneq (,$(filter deploy,$(MAKECMDGOALS)))
ifeq ($(strip $(PRODUCT)),)
$(error 缺少 PRODUCT: 请指定 8 个产品之一 (folding loader grabber truckcrane reachstacker tripulley excavator lorrycrane)，例如 make deploy PRODUCT=tripulley)
endif
ifeq ($(filter $(PRODUCT),$(PRODUCTS)),)
$(error 非法 PRODUCT=$(PRODUCT): 可选 8 个产品为 (folding loader grabber truckcrane reachstacker tripulley excavator lorrycrane))
endif
endif

# 修饰符透传 → factory-deploy.sh 参数。
DEPLOY_FLAGS :=
ifneq ($(strip $(CUSTOM)),)
DEPLOY_FLAGS += --custom "$(CUSTOM)"
endif
ifneq ($(strip $(BOOT)),)
DEPLOY_FLAGS += --boot "$(BOOT)"
endif
ifneq ($(strip $(STRATEGY)),)
DEPLOY_FLAGS += --strategy "$(STRATEGY)"
endif
ifneq ($(strip $(LOAD_CHARTS)),)
DEPLOY_FLAGS += --load-charts "$(LOAD_CHARTS)"
endif
ifeq ($(SKIP_FLASH),1)
DEPLOY_FLAGS += --skip-flash
endif
ifeq ($(SKIP_VERIFY),1)
DEPLOY_FLAGS += --skip-verify
endif
ifeq ($(DRY_RUN),1)
DEPLOY_FLAGS += --dry-run
endif
ifeq ($(YES),1)
DEPLOY_FLAGS += --yes
endif

MODS_SUMMARY := $(strip \
  $(if $(strip $(CUSTOM)),CUSTOM=$(CUSTOM)) \
  $(if $(strip $(BOOT)),BOOT=$(BOOT)) \
  $(if $(strip $(STRATEGY)),STRATEGY=$(STRATEGY)) \
  $(if $(strip $(LOAD_CHARTS)),LOAD_CHARTS=$(LOAD_CHARTS)) \
  $(if $(filter 1,$(SKIP_FLASH)),SKIP_FLASH=1) \
  $(if $(filter 1,$(SKIP_VERIFY)),SKIP_VERIFY=1) \
  $(if $(filter 1,$(DRY_RUN)),DRY_RUN=1) \
  $(if $(filter 1,$(SKIP_SYNC)),SKIP_SYNC=1) \
  $(if $(filter 1,$(YES)),YES=1) \
  $(if $(strip $(SERIAL)),SERIAL=$(SERIAL)))

SERIAL_ENV := $(if $(strip $(SERIAL)),env ANDROID_SERIAL="$(SERIAL)" ,)

define HELP_TEXT
发布仓统一入口 (make)
======================

用法:
  make                                    交互终端: 进入部署引导；非交互/管道: 打印本帮助并退出 0
  make guide                              进入部署引导 (bash deploy/factory-deploy.sh --guide)
  make deploy PRODUCT=<产品> [修饰符]      先同步制品 (deploy/lib/sync.sh)，再 sudo 出厂部署
  make help                               打印本帮助

产品 (8 个):
  folding loader grabber truckcrane reachstacker tripulley excavator lorrycrane

make deploy 说明:
  - 等价于: ./deploy/lib/sync.sh && sudo ./deploy/factory-deploy.sh --product <产品> [参数...]
  - 不绕过任何既有保护: --yes/YES=1 确认、多台设备 SERIAL=<序列号>、boot 变体 FIT 头/分区/md5+sha256 校验、
    truckcrane/lorrycrane LOAD_CHARTS 工况校验、破坏性操作二次确认（设备身份台账 precheck/postcheck 由主仓 make 部署链负责，发布仓脚本未内置）。
  - 缺少 PRODUCT 或 PRODUCT 非法时报错退出非 0 并列出 8 个产品。
  - 透传的修饰符:
      CUSTOM=<名称>         覆盖 company/APN/MQTT 配置 (--custom)
      BOOT=<变体名>          仅 ARM32 支持 boot-variants 的产品 (--boot)
      STRATEGY=auto|partition|update  烧录策略 (--strategy，ARM32 默认 partition / ARM64 默认 update)
      LOAD_CHARTS=<k1,k2>    仅 truckcrane/lorrycrane 载荷表工况 (--load-charts)
      SKIP_FLASH=1           跳过烧录 (--skip-flash)
      SKIP_VERIFY=1          跳过制品校验 (--skip-verify)
      DRY_RUN=1              只打印计划 (--dry-run)
      YES=1                  非交互确认 (--yes)
      SKIP_SYNC=1            跳过 deploy/lib/sync.sh 制品同步
      SERIAL=<序列号>        指定目标设备 (作为 ANDROID_SERIAL 传给 adb)

交互引导:
  - 裸 make (交互终端) / make guide / bash deploy/factory-deploy.sh --guide
    会依次询问: 选产品 → 补部署参数 → 检测目标设备 → 打印本次计划与注意事项 → 确认执行。
  - Windows: deploy\factory-deploy.ps1 不带参数且交互终端时进入同样的引导。
endef

ifneq (,$(filter help,$(MAKECMDGOALS)))
$(info $(HELP_TEXT))
endif

ifneq (,$(and $(DRY_RUN_MAKE),$(GOAL_SELECTED)))
$(info $(HELP_TEXT))
endif

ifeq (,$(and $(DRY_RUN_MAKE),$(GOAL_SELECTED)))
default:
	@if [ -t 0 ] && [ -t 1 ]; then cd "$(MAKEFILE_DIR)" && exec env SKIP_SYNC="$(SKIP_SYNC)" bash deploy/factory-deploy.sh --guide; else exec $(MAKE) --no-print-directory -f "$(MAKEFILE_DIR)/Makefile" help; fi
else
default:
	@:
endif

help:
	@:

guide:
	@cd "$(MAKEFILE_DIR)" && SKIP_SYNC="$(SKIP_SYNC)" bash deploy/factory-deploy.sh --guide

deploy:
	@echo "[make] deploy PRODUCT=$(PRODUCT)$(if $(strip $(MODS_SUMMARY)), $(MODS_SUMMARY))"
ifneq ($(SKIP_SYNC),1)
	@cd "$(MAKEFILE_DIR)" && ./deploy/lib/sync.sh
endif
	@cd "$(MAKEFILE_DIR)" && sudo $(SERIAL_ENV)./deploy/factory-deploy.sh --product $(PRODUCT)$(if $(strip $(DEPLOY_FLAGS)), $(DEPLOY_FLAGS))
