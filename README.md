# 产品发布仓 (product-release)

`rust_crane` 的 **git submodule**，对外发布产品用。只包含出厂交付所需的六类内容：

| # | 内容 | 位置 | 是否入 git |
|---|---|---|---|
| 1 | 平台烧录文件 (arm32 + arm64) | `flash/rk3506/` `flash/rk3568-s962/` | 清单入 git，`update.img`/`*.bin`/`image/` 走制品通道 |
| 2 | 烧录工具 (Linux + Windows) | `tools/linux/` `tools/windows/` | ✅ 入 git |
| 3 | 产品文件 | `products/<product>-<arch>/` | 清单/配置入 git，运行时走制品通道 |
| 4 | 产品自定义文件 (公司 / APN / MQTT) | `custom/` | ✅ 模板入 git |
| 5 | Windows 烧录支持 | `deploy/factory-deploy.ps1` | ✅ 入 git |
| 6 | 只支持 factory 部署 | `deploy/factory-deploy.sh` / `.ps1` | ✅ 入 git |

## 交付流程（交付端只做三步）

```bash
git clone <本仓地址> product-release && cd product-release
./deploy/lib/sync.sh                       # 从内网 NAS 拉大文件并校验 sha256
sudo ./deploy/factory-deploy.sh --product loader     # Linux
```

Windows (PowerShell, **管理员**):

```powershell
.\deploy\factory-deploy.ps1 -Product loader
```

## 入口（Makefile / 引导）

```bash
make                                    # 交互终端: 进入部署引导 (选产品 → 补参数 → 设备/序列号 → 本次计划 + 注意事项 → 确认)
make deploy PRODUCT=<产品> [修饰符]      # 先 sync.sh 同步制品，再 sudo ./deploy/factory-deploy.sh --product <产品>
make guide                              # 直接进入部署引导
make help                               # 用法/产品/修饰符/保护说明 (非交互裸 make 同样打印帮助并退出 0)
```

- 7 个产品: `folding` `loader` `grabber` `truckcrane` `reachstacker` `tripulley` `excavator`
- `make deploy` 透传修饰符: `CUSTOM`→`--custom`、`BOOT`→`--boot`、`STRATEGY`→`--strategy`、`LOAD_CHARTS`→`--load-charts`、`SKIP_FLASH=1`→`--skip-flash`、`SKIP_VERIFY=1`→`--skip-verify`、`DRY_RUN=1`→`--dry-run`、`YES=1`→`--yes`；`SERIAL=<序列号>` 作为 `ANDROID_SERIAL` 传给 adb；`SKIP_SYNC=1` 跳过 `deploy/lib/sync.sh`。缺 `PRODUCT` 或产品非法会报错并列出 7 个产品。不重写 `sync.sh` / `factory-deploy.sh` 的部署与保护逻辑。
- `./deploy/factory-deploy.sh --guide` 或在交互终端不带参数直接运行 `./deploy/factory-deploy.sh` 进入同一引导（取消/EOF 退出 0，Ctrl+C 退出 130；破坏性部署额外确认输入 `YES`）；非交互无参仍报错并列出 7 个产品。
- Windows: `.\deploy\factory-deploy.ps1` 不带任何参数且在交互终端运行时进入同样的引导（选 7 产品 → 补参数 → 设备/序列号 → 本次计划 + 注意事项 → 确认）；非交互无参仍报错。

## 产品与自启文件

| 产品 | 架构 / 板型 | crate | 自启文件 (`deploy/device/`) |
|---|---|---|---|
| `folding` | arm32 / rk3506 | `qt-app-folding` | `pre_init-S10qt-app-folding` |
| `loader` | arm32 / rk3506 | `qt-app-loader` | `pre_init-S10qt-app-loader` |
| `truckcrane` | arm32 / rk3506 | `qt-app-truckcrane` | `pre_init-S10qt-app-truckcrane` |
| `tripulley` | arm32 / rk3506 | `qt-app-tripulley` | `pre_init-S10qt-app-tripulley` |
| `grabber` | arm64 / rk3568-s962 | `qt-app-grabber` | `kiosk-launch-grabber.sh` |
| `reachstacker` | arm64 / rk3568-s962 | `qt-app-reachstacker` | `kiosk-launch-reachstacker.sh` |
| `excavator` | arm64 / rk3568-s962 | `qt-app-excavator` | `kiosk-launch-excavator.sh` |

ARM32 自启推送到 `/etc/init.d/pre_init/S10qt-app-<产品>`；ARM64 自启推送到 `$DEVICE_DIR/kiosk-launch.sh`。

## Boot 变体（开机画面）

RK3506 的 boot 分区镜像有多个变体（不同开机画面），清单 `flash/rk3506/boot-variants.toml` 是唯一源头，`default` 决定不传参数时用哪个。当前三个变体：`boot_emmc`（`boot_emmc.img`，现役默认带屏）、`boot`（`boot.img`，厂家原版）与 `igarreta`（`boot_igarreta.img`，装载机黑底 IGARRETA 画面，主仓 `BOOT_IMG=igarreta`）。

**登记新画面**（主仓 `rust_crane`）：

```bash
make boot-register SRC=<boot.img 路径> NAME=<变体名> DESC='说明' ORIGIN='来历'
```

脚本会校验 FIT 文件头（`d0 0d fe ed`）、boot 分区大小上限、更新 `md5sum.txt` 与 `boot-variants.toml`；同名不同内容需加 `FORCE=1` 才覆盖。

**烧录时选变体**：

```bash
# Linux
./deploy/factory-deploy.sh --product folding --boot boot_emmc   # 变体名或文件名均可
./deploy/factory-deploy.sh --product folding --list-boot        # 列出可用变体
# Windows (管理员)
.\deploy\factory-deploy.ps1 -Product folding -Boot boot_emmc
.\deploy\factory-deploy.ps1 -Product folding -ListBoot
```

不传 `--boot` / `-Boot` 时用清单 `default`。RK3506 缺省按 `parameter.txt` 分区烧录，烧完回读 boot 分区并比对 sha256。整包 `update.img` 装的是厂家原版 boot，**不按变体清单**，仅显式 `--strategy update` / `-FlashStrategy update` 时使用并给出警告；整包模式只允许缺省变体。ARM64 板不支持 boot 变体。

**打 tag 后出包**（主仓 `rust_crane`）：

```bash
make release-tag TAG=vX.Y.Z
```

出包后发布仓的 `products/<product>-<arch>/usb/<product>-<arch>-vX.Y.Z/` 保存该版本 U 盘包。现场升级时把包拷到 U 盘根目录并命名为 `upgrade.tar.gz`（不是放在子目录里）。

**按 tag 同步历史包**：

```bash
./deploy/lib/sync.sh --tag vX.Y.Z          # 只同步该 tag 的历史目录
./deploy/lib/sync.sh --all-tags            # 全量（含全部历史 tag）
./deploy/lib/sync.sh --verify --tag vX.Y.Z # 按同一范围校验
```

缺省 `sync.sh` 只同步 `flash/*` 与各产品当前文件（`products/<product>-<arch>/` 根及 `usb/` 根下的 `upgrade.tar.gz`、`upgrade.sha256`、`manifest.json`），跳过 `usb/` 下的历史 tag 目录。

## 载荷表工况（truckcrane）

载荷表库在 `products/truckcrane-arm32/load-charts/`（`load-charts.toml` + CSV），由主仓 `config/truckcrane/load-charts/` 逐字节同步入 git。库不进 `config/`，普通 `push` / `deploy` 不会推送它，也不会覆盖现场载荷表 `truck_crane_load_charts.toml` 与工况选择 `truck_crane_working_condition.toml`（两者均为设备自治件）。

仅 `truckcrane` 支持载荷表参数；显式给其它产品传 `--load-charts` / `--list-load-charts`（或 `-LoadCharts` / `-ListLoadCharts`）会报错退出。

```bash
# 列出可选工况（只读，不要求 artifacts / 设备 / adb；--product 省略时默认 truckcrane）
./deploy/factory-deploy.sh --product truckcrane --list-load-charts
./deploy/factory-deploy.sh --product truckcrane --load-charts urv505wk-cnf-standard,sany-spc100-front --dry-run
./deploy/factory-deploy.sh --product truckcrane --load-charts urv505wk-cnf-standard --yes

# Windows (管理员)
.\deploy\factory-deploy.ps1 -Product truckcrane -ListLoadCharts
.\deploy\factory-deploy.ps1 -Product truckcrane -LoadCharts urv505wk-cnf-standard,sany-spc100-front -DryRun
.\deploy\factory-deploy.ps1 -Product truckcrane -LoadCharts urv505wk-cnf-standard -Yes
```

- 未传 `--load-charts` / `-LoadCharts` 时：交互终端且未 `--yes` / `-Yes` 会打印带编号清单并提示输入逗号分隔编号或代号（支持编号、代号、混合；直接回车取清单 `default`；非法或空输入重输；EOF 报错退出）；非交互或带 `--yes` / `-Yes` 时取清单 `default`。
- 显式传参时逗号分隔去空白；空字符串、空元素、未知代号、重复代号、含 `/` `\` `..` 的代号均报错退出并列出可用代号。
- 出厂部署在 `custom` 覆盖之后、自启之前逐文件推送所选工况生成的两张 TOML：`config/truckcrane/calibration/truck_crane_load_charts.toml`（`[[tables]]` 按 key 字典序）与 `config/truckcrane/truck_crane_working_condition.toml`（`selected_key` 取用户传入顺序第一项，缺省取清单 `default` 第一项）。`--dry-run` / `-DryRun` 只打印所选工况、`selected_key`、生成文件与推送计划，不调用 adb。
- 清单中 `hook_deducted = false` 表示原表未扣 50 kg 吊钩及索具/附件重量（如 URV505WK-CNF 原图口径），现场须按实际钩重核定；`kind = "sample"` 为开发/台架测试样本，非本机额定能力。

## 目录

```
product-release/
├── Makefile                      # make 入口 (裸 make 引导 / deploy / guide / help)
├── flash/                       ① 平台烧录文件（板型目录，镜像走 artifacts/）
│   ├── rk3506/{manifest.toml,parameter.txt,md5sum.txt,boot-variants.toml}  arm32
│   └── rk3568-s962/manifest.toml                            arm64
├── tools/                       ② 烧录工具
│   ├── linux/{upgrade_tool,rkdeveloptool}
│   └── windows/{upgrade_tool_v2.46.zip,RKDevTool-*.zip,DriverAssitant_v5.13.zip}
├── products/<product>-<arch>/   ③ 产品文件（清单入 git，运行时走 artifacts）
│   ├── manifest.json            # 运行时文件清单 (path + sha256)
│   ├── config/                  # 出厂配置快照（不含设备自治件）
│   ├── load-charts/             # truckcrane 载荷表库 (load-charts.toml + CSV，入 git)
│   └── usb/upgrade.sha256       # 最小 USB 升级包的校验值
├── custom/                      ④ 产品自定义（公司 / APN / MQTT 模板）
├── deploy/                      ⑤⑥ 部署脚本
│   ├── factory-deploy.sh        # Linux
│   ├── factory-deploy.ps1       # Windows
│   ├── lib/sync.sh              # 制品通道同步
│   └── device/                  # 设备侧 init 脚本模板 (7 产品自启映射见上)
└── artifacts/                   制品通道（.gitignore 整目录，仅留 MANIFEST.sha256）
```

## 产品自定义（公司 / APN / MQTT）

`custom/example/` 是模板，按客户复制一份：

```bash
cp -r custom/example custom/acme
# 改 custom/acme/config/shared/system/company.toml 的 company_id
# 改 custom/acme/config/<product>/<product>_mqtt.toml 的凭据
# 改 custom/acme/apn 的内容
```

部署时带 `--custom acme`（Windows `-Custom acme`），脚本会：

1. 把 `custom/acme/config/` 逐文件覆盖到设备 `config/` 下
2. 把 `custom/acme/apn` 写进设备 `/etc/ec200a-apn`

| 文件 | 作用 | 出厂默认 |
|---|---|---|
| `config/shared/system/company.toml` | 公司标识（`comnav` / `seezol`） | 见 `products/*/config/shared/system/` |
| `config/<product>/*mqtt*.toml` | MQTT 服务器与凭据 | `sz001`（owner 2026-11-17 确认沿用） |
| `apn` | 4G APN | `mobile` |

`custom/<代号>/` 已加入 `.gitignore`（只有 `example/` 入 git），真实凭据不会进仓。

## 制品通道（内网 NAS）

`artifacts/` 下的大文件不入 git，由 `deploy/lib/sync.sh` / `sync.ps1` 按 `artifacts/MANIFEST.sha256` 拉取并校验。配置来源三选一：

1. 环境变量 `ARTIFACTS_URL`（`http://192.168.110.96:8080/product-release` / `//192.168.110.96/product-release` / `file:///mnt/nas/...`）
2. 环境变量 `ARTIFACTS_MOUNT`（已挂载的本地路径）
3. 仓库内 `artifacts/nas.conf`（交付端自行填写，不覆盖）

**默认制品通道 = `192.168.110.96`**。两个脚本都内置了默认值 —— **什么都不配也能直接 sync**（脚本会打印 `使用默认制品通道: …`），只有要换地址时才需要上面三种配置之一。同一份目录对外有两种协议：

| 协议 | 地址 | 说明 |
| --- | --- | --- |
| **HTTP（默认）** | `http://192.168.110.96:8080/product-release` | 只读、匿名，无需任何客户端配置 |
| SMB（可选） | `\\192.168.110.96\product-release` | 只读匿名共享，Linux 走 `smbclient -N` |

**为什么默认走 HTTP**：Windows 10 1709+ / Windows 11 默认 `AllowInsecureGuestAuth = 0`，客户端会直接拒绝匿名 SMB 来宾访问，报「你不能访问此共享文件夹，因为你组织的安全策略阻止未经身份验证的来宾访问」（0x80070569）。这是**客户端策略**，服务端怎么配都绕不过去（实测服务端日志里连一个 session 都没有）。HTTP 没有这层限制。

共享根就是 `artifacts/` 的内容 —— `flash/` 与 `products/` 直接位于共享根下，**不是**仓库根。

**HTTP 同步行为**：远端制品库文件更新后，已同步过的机器跑一次 `sync.sh` 就对。已有本地文件先按断点续传拉到 `<文件>.part` 临时文件并校验 sha256；校验不过（例如远端已换新，旧前缀 + 新尾部拼出来对不上）会自动删临时文件、不带 `-C -` 整份重下一次再校验，通过后原子改名到位；仍不过则退出码 3（`下载后 sha256 校验失败`），最多重下一次，不无限重试。`--verify` 仍只校验不下载。

**同步回归自检**（单条命令，临时骨架 + `127.0.0.1` 假制品服务，不联网、不碰真 `artifacts/`）：

```bash
bash deploy/lib/sync-selftest.sh
```

## 编码约定（Windows 脚本）

`deploy/factory-deploy.ps1` 与 `deploy/lib/sync.ps1` **必须保存为 UTF-8 with BOM**。

原因：Windows PowerShell 5.1 对无 BOM 的文件按系统 ANSI 代码页（中文机器上是 GBK）解码。
一旦 BOM 丢了，所有中文串会变成 `缂哄皯鍒跺搧鐩綍` 这种乱码，其中某些字节还会变成引号,
把字符串提前截断 → 整份脚本 `ParserError`，报的却是 `缺少右"}"`、`"||"不是有效语句分隔符`
这类完全不相干的错误（2026-11-26 实发）。PowerShell 7 无 BOM 也能读，所以这个坑只在 5.1 上出现。

改脚本时别用会丢 BOM 的编辑器/脚本（例如 `python open(w, encoding='utf-8')` 会丢）。

## 构建端

发布内容由主仓 `rust_crane` 的 `scripts/release-stage.sh` 生成：

```bash
make release-stage PRODUCT=loader          # 单产品
make release-stage ALL=1                   # 全部 7 产品
make release-stage PRODUCT=loader DRY_RUN=1
```

## 版本

`VERSION` 文件由构建端从主仓 `Cargo.toml` 同步；`products/*/manifest.json` 的 `version` 与之一致。
