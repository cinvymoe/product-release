# release/Makefile — 发布仓统一入口（交互引导 / 帮助 / 出厂部署包装）
#
# 说明:
#   - 本 Makefile 只做引导与包装，不改 deploy/lib/sync.sh 与 deploy/factory-deploy.sh 的部署与保护逻辑。
#   - make deploy 会先运行 deploy/lib/sync.sh 同步制品（SKIP_SYNC=1 跳过），再用 sudo 运行 factory-deploy.sh。
#   - 产品名单只读发布仓根的 vehicles.tsv（主仓出厂快照产出），不在这里写死。
#   - 缺少 PRODUCT、PRODUCT 不在清单、CUSTOM 不在该车型 customs 里时，解析期报错退出非 0。

MAKEFILE_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))

# 车型清单（发布仓唯一产品来源，制表符分隔，带表头）:
#   id  model  arch  board  crate  prefix  torque  customs  default_custom
# 清单缺失或没有车型行时 PRODUCTS 为空: deploy 在解析期报错，help 照常打印并提示缺清单。
VEHICLES_TSV := $(MAKEFILE_DIR)/vehicles.tsv
PRODUCTS := $(shell awk -F'\t' 'NR > 1 && $$1 ~ /^[A-Za-z0-9_-]+$$/ { print $$1 }' "$(VEHICLES_TSV)" 2>/dev/null)

.DEFAULT_GOAL := default
.PHONY: default help guide deploy

# 当前是否选中 default 目标（显式 default 或裸 make）；用于 -n 干跑时打印帮助。
GOAL_SELECTED := $(if $(strip $(MAKECMDGOALS)),$(filter default,$(MAKECMDGOALS)),default)
DRY_RUN_MAKE := $(findstring n,$(firstword -$(MAKEFLAGS)))

# deploy 参数校验（解析期执行，make -n deploy 同样生效）。车型与定制都对照 vehicles.tsv。
ifneq (,$(filter deploy,$(MAKECMDGOALS)))
PRODUCTS_TEXT := $(if $(strip $(PRODUCTS)),$(strip $(PRODUCTS)),（vehicles.tsv 缺失或没有车型行）)
ifeq ($(strip $(PRODUCTS)),)
$(error 找不到车型清单 $(VEHICLES_TSV)（或清单里没有车型行）: 发布仓需要主仓出厂快照产出的 vehicles.tsv)
endif
ifeq ($(strip $(PRODUCT)),)
$(error 缺少 PRODUCT: 请指定 vehicles.tsv 里的车型之一 ($(PRODUCTS_TEXT))，例如 make deploy PRODUCT=<车型>)
endif
ifeq ($(filter $(PRODUCT),$(PRODUCTS)),)
$(error 非法 PRODUCT=$(PRODUCT): 可选车型见 $(VEHICLES_TSV) ($(PRODUCTS_TEXT)))
endif
ifneq ($(strip $(CUSTOM)),)
# 定制按表头找 customs 列，逐项对照所选车型那一行。
CUSTOM_OK := $(shell awk -F'\t' -v p='$(PRODUCT)' -v c='$(CUSTOM)' 'NR == 1 { for (i = 1; i <= NF; i++) if ($$i == "customs") cc = i; next } NR > 1 && cc && $$1 == p { n = split($$cc, a, ","); for (i = 1; i <= n; i++) if (a[i] == c) ok = 1 } END { print (ok ? 1 : 0) }' "$(VEHICLES_TSV)" 2>/dev/null)
ifeq ($(CUSTOM_OK),0)
$(error 非法 CUSTOM=$(CUSTOM): 不在车型 $(PRODUCT) 的定制清单 customs 里，可选值见 $(VEHICLES_TSV))
endif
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
  make deploy PRODUCT=<车型> [修饰符]      先同步制品 (deploy/lib/sync.sh)，再 sudo 出厂部署
  make help                               打印本帮助

车型 (读 vehicles.tsv，当前 $(words $(PRODUCTS)) 个):
  $(if $(strip $(PRODUCTS)),$(strip $(PRODUCTS)),（缺 $(VEHICLES_TSV) 或清单没有车型行）)

make deploy 说明:
  - 等价于: ./deploy/lib/sync.sh && sudo ./deploy/factory-deploy.sh --product <车型> [参数...]
  - 出厂部署三步: 程序 → 出厂集 (products/<车型>-<架构>/config/**) → 定制盖上 (custom/<车型>/<定制>/config/**)
  - 不绕过任何既有保护: --yes/YES=1 确认、多台设备 SERIAL=<序列号>、boot 变体 FIT 头/分区/md5+sha256 校验、
    力矩车型 LOAD_CHARTS 工况校验、破坏性操作二次确认（设备身份台账 precheck/postcheck 由主仓 make 部署链负责，发布仓脚本未内置）。
  - 缺少 PRODUCT、PRODUCT 不在 vehicles.tsv、CUSTOM 不在该车型 customs 里时，报错退出非 0。
  - 透传的修饰符:
      CUSTOM=<定制>          选该车型的定制 (--custom；须在 vehicles.tsv 该车型 customs 里；盖上 custom/<车型>/<定制>/config/**)
      BOOT=<变体名>          仅 ARM32 支持 boot-variants 的车型 (--boot)
      STRATEGY=auto|partition|update  烧录策略 (--strategy，ARM32 默认 partition / ARM64 默认 update)
      LOAD_CHARTS=<k1,k2>    载荷表工况 (--load-charts；仅清单 torque = 1 且带载荷表库的车型)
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
