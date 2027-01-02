# 产品发布仓 (product-release)

`rust_crane` 的 **git submodule**，对外发布产品用。只包含出厂交付所需的内容：

| # | 内容 | 位置 | 是否入 git |
|---|---|---|---|
| 1 | 平台烧录文件 (arm32 + arm64) | `flash/rk3506/` `flash/rk3568-s962/` | 清单入 git，`update.img`/`*.bin`/`image/` 走制品通道 |
| 2 | 烧录工具 (Linux + Windows) | `tools/linux/` `tools/windows/` | ✅ 入 git |
| 3 | 产品文件 | `products/<车型>-<架构>/` | 清单/出厂集入 git，运行时走制品通道 |
| 4 | 车型定制 (由主仓出厂快照按车型生成) | `custom/` | 示例入 git |
| 5 | Windows 烧录支持 | `deploy/factory-deploy.ps1` | ✅ 入 git |
| 6 | 只支持 factory 部署 | `deploy/factory-deploy.sh` / `.ps1` | ✅ 入 git |
| 7 | 车型清单 (唯一产品来源) | `vehicles.tsv` | ✅ 入 git (主仓出厂快照产出) |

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

出厂部署按三步推：**程序** → **出厂集**（`products/<车型>-<架构>/config/**`）→ **定制盖上**（`custom/<车型>/<定制>/config/**`）。车型、架构、板型、crate 都读发布仓根的 `vehicles.tsv`，不在脚本里写死；要选定制加 `--custom <定制>` / `-Custom <定制>`（须在该车型 `customs` 里，见[车型定制](#车型定制custom)）。

## 入口（Makefile / 引导）

```bash
make                                    # 交互终端: 进入部署引导 (选车型 → 补参数 → 设备/序列号 → 本次计划 + 注意事项 → 确认)
make deploy PRODUCT=<车型> [修饰符]      # 先 sync.sh 同步制品，再 sudo ./deploy/factory-deploy.sh --product <车型>
make guide                              # 直接进入部署引导
make help                               # 用法/车型/修饰符/保护说明 (非交互裸 make 同样打印帮助并退出 0)
```

- 产品清单读发布仓根 `vehicles.tsv`（唯一产品来源，主仓出厂快照产出、每次快照覆盖；仓里带一份，新 clone 就能 `--list` / `make`；列为 `id`、`model`、`arch`、`board`、`crate`、`prefix`、`torque`、`customs`、`default_custom`）。`./deploy/factory-deploy.sh --list` / `-List` 列出车型；新增车型只需快照多一行，脚本与 `Makefile` 不改。
- `make deploy` 透传修饰符: `CUSTOM`→`--custom`、`BOOT`→`--boot`、`STRATEGY`→`--strategy`、`LOAD_CHARTS`→`--load-charts`（清单 `torque = 1` 且带载荷表库的车型）、`SKIP_FLASH=1`→`--skip-flash`、`SKIP_VERIFY=1`→`--skip-verify`、`DRY_RUN=1`→`--dry-run`、`YES=1`→`--yes`；`SERIAL=<序列号>` 作为 `ANDROID_SERIAL` 传给 adb；`SKIP_SYNC=1` 跳过 `deploy/lib/sync.sh`。缺 `PRODUCT`、车型不在清单里、`CUSTOM` 不在该车型 `customs` 里都会报错并列出清单车型。不重写 `sync.sh` / `factory-deploy.sh` 的部署与保护逻辑。
- `./deploy/factory-deploy.sh --guide` 或在交互终端不带参数直接运行 `./deploy/factory-deploy.sh` 进入同一引导（取消/EOF 退出 0，Ctrl+C 退出 130；破坏性部署额外确认输入 `YES`）；非交互无参仍报错并列出清单车型。
- Windows: `.\deploy\factory-deploy.ps1` 不带任何参数且在交互终端运行时进入同样的引导（选车型 → 补参数 → 设备/序列号 → 本次计划 + 注意事项 → 确认）；非交互无参仍报错。

## 产品与自启文件

车型的架构、板型、crate 分别取 `vehicles.tsv` 的 `arch`、`board`、`crate` 列，自启脚本各架构共用一份，设备上的安装名不变：

| 架构 | 发布仓脚本 (`deploy/device/`) | 设备上的安装名 |
|---|---|---|
| arm32 | `pre_init-S10qt-app`（从安装名 `S10qt-app-<车型>` 取车型，可选 `PRODUCT=<车型>` 覆盖） | `/etc/init.d/pre_init/S10qt-app-<车型>` |
| arm64 | `kiosk-launch-arm64.sh`（模板；安装时在 shebang 后插入 `PRODUCT=<车型>`） | `$DEVICE_DIR/kiosk-launch.sh` |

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
同晚多个 tag 时，后一个 tag 的出包等前一个换入正式区后再做，由脚本等待，不用人工重试。

**按 tag 同步历史包**：

```bash
./deploy/lib/sync.sh --tag vX.Y.Z          # 只同步该 tag 的历史目录
./deploy/lib/sync.sh --all-tags            # 全量（含全部历史 tag）
./deploy/lib/sync.sh --verify --tag vX.Y.Z # 按同一范围校验
```

缺省 `sync.sh` 只同步 `flash/*` 与各产品当前文件（`products/<product>-<arch>/` 根及 `usb/` 根下的 `upgrade.tar.gz`、`upgrade.sha256`、`manifest.json`），跳过 `usb/` 下的历史 tag 目录。

## 载荷表工况（力矩车型）

载荷表库按车型放在 `products/<车型>-<架构>/load-charts/`（`load-charts.toml` + CSV），由主仓车型文件夹 `load-charts/` 逐字节同步入 git；当前发布仓预置 `products/truckcrane-arm32/load-charts/`，其余力矩车型随首次正式出包生成。哪些车型是力矩车型由 `vehicles.tsv` 的 `torque` 列决定（`1` 为是），落盘文件名前缀取 `prefix` 列（去掉尾部 `_`）。库不进 `config/`，普通 `push` / `deploy` 不会推送它，也不会覆盖现场载荷表 `<prefix>_load_charts.toml` 与工况选择 `<prefix>_working_condition.toml`（两者均为设备自治件）。

载荷表参数只对清单 `torque = 1` 且发布仓带载荷表库的车型开放；给其它车型传 `--load-charts` / `--list-load-charts`（或 `-LoadCharts` / `-ListLoadCharts`）会报错退出。力矩车型没有库时出厂部署照常进行并提示「须手工拷贝」。

```bash
# 列出可选工况（只读，不要求 artifacts / 设备 / adb；--product 省略时列出所有带库的力矩车型）
./deploy/factory-deploy.sh --product truckcrane --list-load-charts
./deploy/factory-deploy.sh --product truckcrane --load-charts urv505wk-cnf-standard,sany-spc100-front --dry-run
./deploy/factory-deploy.sh --product truckcrane --load-charts urv505wk-cnf-standard --yes
./deploy/factory-deploy.sh --product lorrycrane --list-load-charts
./deploy/factory-deploy.sh --product lorrycrane --load-charts urv505wk-cnf-standard --dry-run

# Windows (管理员)
.\deploy\factory-deploy.ps1 -Product truckcrane -ListLoadCharts
.\deploy\factory-deploy.ps1 -Product truckcrane -LoadCharts urv505wk-cnf-standard,sany-spc100-front -DryRun
.\deploy\factory-deploy.ps1 -Product truckcrane -LoadCharts urv505wk-cnf-standard -Yes
.\deploy\factory-deploy.ps1 -Product lorrycrane -ListLoadCharts
.\deploy\factory-deploy.ps1 -Product lorrycrane -LoadCharts urv505wk-cnf-standard -DryRun
```

- 未传 `--load-charts` / `-LoadCharts` 时：交互终端且未 `--yes` / `-Yes` 会打印带编号清单并提示输入逗号分隔编号或代号（支持编号、代号、混合；直接回车取清单 `default`；非法或空输入重输；EOF 报错退出）；非交互或带 `--yes` / `-Yes` 时取清单 `default`。
- 显式传参时逗号分隔去空白；空字符串、空元素、未知代号、重复代号、含 `/` `\` `..` 的代号均报错退出并列出可用代号。
- 出厂部署在定制盖上之后、自启之前逐文件推送所选工况生成的两张 TOML：`config/<车型>/calibration/<prefix>_load_charts.toml`（`[[tables]]` 按 key 字典序）与 `config/<车型>/<prefix>_working_condition.toml`，如 `truckcrane` 为 `config/truckcrane/calibration/truck_crane_load_charts.toml` 与 `config/truckcrane/truck_crane_working_condition.toml`（`selected_key` 取用户传入顺序第一项，缺省取清单 `default` 第一项）。`--dry-run` / `-DryRun` 只打印所选工况、`selected_key`、生成文件与推送计划，不调用 adb。
- 清单中 `hook_deducted = false` 表示原表未扣 50 kg 吊钩及索具/附件重量（如 URV505WK-CNF 原图口径），现场须按实际钩重核定；`kind = "sample"` 为开发/台架测试样本，非本机额定能力。

## 目录

```text
product-release/
├── Makefile                      # make 入口 (裸 make 引导 / deploy / guide / help；车型读 vehicles.tsv)
├── vehicles.tsv                  # ⑦ 车型清单 (唯一产品来源，主仓出厂快照产出；仓里带一份，快照时覆盖)
├── flash/                       ① 平台烧录文件（板型目录，镜像走 artifacts/）
│   ├── rk3506/{manifest.toml,parameter.txt,md5sum.txt,boot-variants.toml}  arm32
│   └── rk3568-s962/manifest.toml                            arm64
├── tools/                       ② 烧录工具
│   ├── linux/{upgrade_tool,rkdeveloptool}
│   └── windows/{upgrade_tool_v2.46.zip,RKDevTool-*.zip,DriverAssitant_v5.13.zip}
├── products/<车型>-<架构>/       ③ 产品文件（清单入 git，运行时走 artifacts）
│   ├── manifest.json            # 运行时文件清单 (path + sha256)
│   ├── config/                  # 出厂集（随版本走 + 设备上自己改的初始值，不带现场数据）
│   ├── load-charts/             # 力矩车型的载荷表库 (load-charts.toml + CSV，入 git)
│   └── usb/upgrade.sha256       # 最小 USB 升级包的校验值
├── custom/                      ④ 车型定制（主仓出厂快照按车型生成，入 git）
│   ├── <车型>/<定制>/config/**    # 出厂部署第三步逐文件盖到设备 config/ 下的那几份（只收与出厂集默认有差异的定制）
│   └── example/                 # 版式示例 (部署脚本不读)
├── deploy/                      ⑤⑥ 部署脚本
│   ├── factory-deploy.sh        # Linux
│   ├── factory-deploy.ps1       # Windows
│   ├── factory-deploy-selftest.sh  # 出厂部署自测（假 adb + 临时骨架，不碰设备）
│   ├── lib/sync.sh              # 制品通道同步
│   └── device/                  # 设备侧脚本 (ARM32 pre_init-S10qt-app 共用一份; ARM64 kiosk-launch-arm64.sh 模板)
└── artifacts/                   制品通道（.gitignore 整目录，仅留 MANIFEST.sha256）
```

## 车型定制（custom/）

`custom/<车型>/<定制>/` 由主仓出厂快照按车型定制生成，不手写；`custom/example/` 只是版式示例（见 [custom/example/README.md](custom/example/README.md)）。可选哪几套、默认哪一套登记在 `vehicles.tsv` 的 `customs` / `default_custom` 列。同名定制会被多个车型共用（每个车型都有 `standard`），所以定制目录按车型分，不堆在 `custom/<定制>/`。

部署时带 `--custom <定制>`（Windows `-Custom <定制>`），名字不在该车型 `customs` 里就报错退出、不碰设备。三步里的第三步：把 `custom/<车型>/<定制>/config/` 逐文件盖到设备 `config/` 下。

主仓快照只给「与出厂集默认有差异」的定制出目录（git 存不了空目录），与默认逐字节一致的定制（通常就是 `standard`）没有目录：`--custom` 指到该车型的默认定制而没有目录时按「没有要盖的文件」继续；别的定制缺目录则在擦除设备前报错退出。不带 `--custom` 最省事，此时设备上留的是出厂集里按 `default_custom` 拼好的那份，脚本会打印用的是哪个默认定制。

旧手写 custom 里的 `apn` 这类非配置预填这次不搬：新定制只放功能开关拼出来的配置，出厂部署不再写设备 `/etc/ec200a-apn`。账号、密码这类设备自治值不随主仓快照进定制。

MQTT 凭据：出厂集里的 `products/<车型>-<架构>/config/<产品>/*_mqtt.toml` 带空凭据初值（`username` / `password` / `client_id` 均为空），缺文件时程序首次启动也会生成空默认。普通推送 / 升级包不碰设备上已配的凭据；凭据没配齐不建连。填法两种——在设备的 MQTT 设置卡上填；或交付端把填好的 `*_mqtt.toml` 放进 `custom/<车型>/<定制>/config/<产品>/`，出厂部署时 `--custom` 预填。密码轮换在 MQTT 服务器后台做，换完在设置卡重填（或重新 `--custom` 预填）。真实凭据不要提交进发布仓。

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

**出厂部署回归自检**（假 adb + 临时骨架，不碰真设备、不联网）：读 `vehicles.tsv` 的三步推送顺序与文件集、按车型出的定制目录（同名定制只上本车型那一份；默认定制没有目录就不盖）、载荷表、自启安装名、仓库自带的 `vehicles.tsv` 能被 `--list` 读出，以及缺 `vehicles.tsv`（退出 1）、非法 `--custom`（退出 1）、非默认定制缺目录（退出 3）、冷启动验收失败（退出 4）都按约定退出：

```bash
bash deploy/factory-deploy-selftest.sh
```

## 上传（自动化）

`make release-tag` 只出包到本地发布仓克隆;把产物送到制品库由主仓 `rust_crane` 的 `scripts/release-automation.sh` 的 `upload` 段完成(ADR-046)。`upload` 只传本次 tag 所属产品那一棵树,其他产品与 `flash/` 不动;暂存目录在对外 HTTP 根之外,合 PR 前正式区一个字节不变。

**调用**(配置放 chief run 目录,不进仓库;样例见主仓 `scripts/release-automation.env.example`):

```bash
# 直接调用(或 --config 经环境变量 RELEASE_AUTOMATION_CONFIG 提供)
scripts/release-automation.sh upload --tag vX.Y.Z-<产品> --config <config.env>

# 经 Makefile
make release-automation ACTION=upload TAG=vX.Y.Z-<产品> CONFIG=<config.env>

# 演练:不调用 ssh,上传目标换成本机临时目录(STAGING_ROOT 指向演练目录),同样干跑/复制/校验
make release-automation ACTION=upload TAG=vX.Y.Z-<产品> CONFIG=<config.env> DRILL=1
```

**配置变量**(`scripts/release-automation.env.example`,真实值只放 chief run 目录):

| 变量 | 说明 |
|---|---|
| `REPO_ROOT` | 主仓路径(只读:独立克隆检出 tag,不改主工作区) |
| `RELEASE_REMOTE_URL` / `RELEASE_CLONE_DIR` | 发布仓远端与常驻克隆(带全部制品实体,`build` 当 `OUT`,`upload` 取本产品实体与跟踪树) |
| `WORK_ROOT` / `CACHE_ROOT` | 每 tag 临时工作根(含 `upload/` 上传树)/ 固定编译缓存根(每产品一个子目录) |
| `STATE_FILE` | 已处理清单 TSV(原子写回;可用 `--state` 覆盖) |
| `ARTIFACT_HOST` / `SSH_USER` / `SSH_KEY` | 制品库主机、SSH 账号(留空待填)、私钥文件路径(私钥内容不进配置/日志) |
| `STAGING_ROOT` / `PROD_ROOT` / `TRASH_ROOT` | 主机暂存根(对外目录之外)/ 正式根(HTTP 根)/ 旧目录留底根;三者须同分区 |
| `HEAVY_SLOT` | `heavy-slot.sh` 路径(`build` 限并发用) |
| `GH_REPO_MAIN` / `GH_REPO_RELEASE` | 主仓与发布仓的 `owner/repo`(`open-prs`/`promote` 用) |
| `EVIDENCE_ROOT` | 每 tag 每段证据目录根(`<EVIDENCE_ROOT>/<tag>/upload/`) |

**上传树与暂存路径**:

- 上传树在 `WORK_ROOT/<tag>/upload/` 组装:`products/<产品>-<架构>/...` 来自发布仓 `release/<tag>` 分支的跟踪树(如 `manifest.json`、`config/`、`usb/upgrade.sha256`、`usb/<产品>-<tag>/index.json`)与 `artifacts/MANIFEST.sha256` 列出的该产品全部实体(保持相对路径);不传别的产品或 `flash/`。
- 同时在暂存 tag 根生成 `SHA256SUMS.upload`(`<sha256>  <相对路径>`,只含本产品文件)。
- 目标暂存目录:`$STAGING_ROOT/<tag>/products/<产品>-<架构>/`(真机默认在对外 HTTP 根 `$PROD_ROOT` 之外;正式区只由 `promote` 在 owner 点头合 PR 后换入)。

**真机模式流程**:

1. 校验 `SSH_USER` 非空、`ARTIFACT_HOST` 已配置(以及 `ssh`/`rsync` 可用),用 `ssh -i "$SSH_KEY" -o BatchMode=yes "$SSH_USER@$ARTIFACT_HOST"` 读取正式区 `$PROD_ROOT` 的文件 sha256 快照写入 `prod-before.sha256`(快照为空即失败);`SSH_KEY` 仅作为 `ssh -i` 的私钥路径参数使用,脚本不单独校验它。
2. 核连通,并用 `stat -c %d` 比较 `STAGING_ROOT` 最近存在父目录与 `PROD_ROOT` 的设备号:不同分区或 ssh 失败即停,不传任何文件。
3. 在主机上创建暂存目录。
4. 先 `rsync -a --delete -n -i -e "ssh -i ..."` 干跑,把待传清单写进 `<EVIDENCE_ROOT>/<tag>/upload/dryrun.log`;再真传(`rsync -a --delete -i` over ssh)写 `upload.log`。
5. 传完在主机 `cd '$STAGING_ROOT/<tag>' && sha256sum -c SHA256SUMS.upload`,全过才成功,输出写 `checksum.log`。
6. 再读一次正式区快照写 `prod-after.sha256`(非空)并与 `prod-before.sha256` 比较,必须一致。
7. 成功写状态 `staging_path` 与 `checksum_result=ok`(不改 `status` 为 `done`,`attempts` 保留);失败写 `failed`/原因并不进入后续段。

**演练模式(`--drill`)**:不调用任何 ssh;上传目标为本机目录(`STAGING_ROOT` 指向演练目录),同样做同分区检查、干跑日志、`rsync` 复制(只走 `rsync`,不提供 `cp -a` 兜底)、本地 `sha256sum -c`,并用本机 `PROD_ROOT` 目录做上传前后快照对比(必须非空且一致)。演练与真实状态文件分开,不污染真实状态。演练配置必须使用自己的 `STATE_FILE` 和 `RELEASE_CLONE_DIR`;`--drill` 不会自动切换/隔离状态文件或克隆目录(S2 演练配置即独立状态与克隆)。

**提升时的主机侧校验与失败自动回滚**:`promote` 在把暂存产品目录换入 `$PROD_ROOT` 后,会以 `cd "$PROD_ROOT" && sha256sum -c "$STAGING_ROOT/<tag>/SHA256SUMS.upload"` 在主机上核对上传清单(清单内路径相对 `PROD_ROOT`,形如 `products/<产品>-<架构>/...`);全部通过才继续 `sync.sh --all-tags`/`--verify` 与删除旧目录。清单缺失、`sha256sum -c` 未全过或主机校验命令本身失败时自动回滚:把新树原子挪回 `$STAGING_ROOT/<tag>/products/<产品>-<架构>`,把 `$TRASH_ROOT/<tag>/products/<产品>-<架构>.old-<tag>` 的旧目录原子挪回 `$PROD_ROOT/products/<产品>-<架构>` 原位(首次进发布仓产品无旧目录,正式区该产品目录保持不存在),不删旧目录也不删暂存,核对并记录到 `<EVIDENCE_ROOT>/<tag>/promote/rollback.log`,状态记 `promote-failed: 主机侧校验失败已回滚...` 并以非零退出;修复后重跑 `promote` 从 PR 已合并等已完成进度继续重试.回滚命令自身失败时保留两边精确路径与原因、不继续删任何东西。演练模式用本地模拟目录执行同一检查与回滚。注意 `release/deploy/lib/sync.sh` 不读取 `PROD_ROOT`:它按 `ARTIFACTS_MOUNT` > `ARTIFACTS_URL` > `artifacts/nas.conf` > 默认 HTTP 制品源选择来源,自动化脚本不向它传 `PROD_ROOT=`;配置未设源变量时保持默认 HTTP 源行为。

**跨进程锁与并发**:同一状态文件同一时间只允许一个动作。每个动作在解析参数/加载配置后、任何状态/仓库/主机动作前,对 `STATE_LOCK_FILE`(可选配置,默认 `${STATE_FILE}.lock`,不放仓库)取非阻塞 `flock`;拿不到立即打印 `LOCK_BUSY: 上一轮还在跑（锁文件 <path>）` 并退出 `75`,不写状态、不推、不开 PR、不碰主机;`--help` 等纯帮助不拿锁,动作退出自动释放。prompt 遇退出码 `75`/`LOCK_BUSY` 不重试、不并行,记一行日志并在事项 250 说「上一轮还在跑，本次跳过」。演练配置使用独立 `STATE_FILE` 时自然使用独立锁文件,与真实流程互不阻塞。

**构建克隆与 `artifacts/nas.conf`**:`build` 的常驻发布仓克隆不依赖 `artifacts/nas.conf`;该文件不参与 `release-tag.sh` 的 `artifacts/MANIFEST.sha256` 清单实体重算,真实构建配置没有它时 `sync.sh` 按 `ARTIFACTS_URL` 或默认 HTTP 制品源拉取。清理 ignored 残留或重建前清理 tracked 修改/暂存时,脚本无条件保留 `artifacts/nas.conf`(无论它是否在 HEAD 清单内),不把它当残留删除。`build` 成功捷径从分支提交 `refs/heads/release/<tag>:artifacts/MANIFEST.sha256` 读清单而非当前工作区文件,并逐条核对本产品实体在磁盘存在、大小与 sha256 一致;分支提交、本地附注 tag、当前检出分支/tracked 干净或任一实体缺失/不符时不走捷径,恢复 tracked 工作区后完整重建,不会输出假 `BUILD_OK`。

**同一产品旧 PR 未合/关的限制**:同一产品若上一个 tag 的 PR 还没合/关,新 tag 的发布分支会在 `artifacts/MANIFEST.sha256`、`products/<产品>-<架构>/manifest.json`、`config/`、`usb/upgrade.sha256` 等共享文件上与旧 PR 冲突;自动流程不自动合并或关闭旧 PR,owner 应先合或关旧 PR 再处理新 tag。同一晚同一产品出现两个新 tag 时,`discover` 只处理 semver 最高的那个,其余记 `superseded`。

**证据**:`<EVIDENCE_ROOT>/<tag>/upload/` 下保留 `dryrun.log`、`upload.log`、`checksum.log`、`SHA256SUMS.upload` 与正式区前后快照 `prod-before.sha256`/`prod-after.sha256`;干跑清单与真传清单一致、`sha256sum -c` 全过、快照非空且前后一致才算通过。`promote` 另有 `<EVIDENCE_ROOT>/<tag>/promote/host-checksum.log` 记录主机侧校验输出,校验失败回滚时另有 `rollback.log` 记录正式区/暂存/旧目录路径、回滚步骤与核对结果。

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
make release-stage ALL=1                   # 全部车型（同时产出 vehicles.tsv 与各车型 custom/）
make release-stage PRODUCT=loader DRY_RUN=1
```

## 版本

`VERSION` 文件由构建端从主仓 `Cargo.toml` 同步；`products/*/manifest.json` 的 `version` 与之一致。
