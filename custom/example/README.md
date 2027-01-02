# custom/ — 车型定制（由主仓出厂快照生成）

`custom/<车型>/<定制>/` 不在发布仓里手写。它由主仓出厂快照（`rust_crane` 的 `scripts/release-stage.sh`）按车型定制生成后带进发布仓。可选哪几套定制、默认用哪一套，登记在发布仓根的 `vehicles.tsv`：`customs` 列是该车型的定制清单（逗号分隔，至少含 `standard`），`default_custom` 是默认定制。定制开关的源头在主仓 `config/vehicles/<车型>/custom/<定制>.toml`。

同名定制会被多个车型共用（每个车型都有 `standard`），所以定制目录按车型分：`custom/<车型>/<定制>/`，不堆在 `custom/<定制>/`。

`custom/example/` 只留这份说明（版式见下），不再放示例文件；部署脚本不读它。

## 一套定制的形状

```text
custom/<车型>/<定制>/
└── config/**    # 出厂部署第三步逐文件盖到设备 config/ 下的那几份
```

## 怎么用

出厂部署用 `--custom <定制>` / `-Custom <定制>` 选一套。名字必须在该车型 `vehicles.tsv` 的 `customs` 里，否则报错退出、不碰设备；不带时设备上留的是出厂集里按 `default_custom` 拼好的那份。

```bash
sudo ./deploy/factory-deploy.sh --product <车型> --custom <定制>      # Linux
.\deploy\factory-deploy.ps1 -Product <车型> -Custom <定制>            # Windows
```

推的顺序是三步：程序 → 出厂集（`products/<车型>-<架构>/config/**`）→ `custom/<车型>/<定制>/config/**` 盖上。

主仓快照对与出厂集逐字节一致的定制不出目录（git 存不了空目录），所以通常就是 `standard` 的默认定制没有目录：`--custom` 指到该车型的 `default_custom` 而没有目录时，按「没有要盖的文件」继续，照常部署；其余缺目录仍在擦除设备之前报错退出。不带 `--custom` 最省事。

MQTT 凭据默认留在设备上（在系统参数页的 MQTT 设置卡填）。出厂集里的 `products/<车型>-<架构>/config/<产品>/*_mqtt.toml` 带空凭据初值，缺文件时程序首次启动也会生成空默认；凭据没配齐不建连。普通推送 / 升级包不碰设备已配的凭据。需要出厂预填时，交付端在 `custom/<车型>/<定制>/config/<产品>/` 下自行放一份填好的 `*_mqtt.toml`，经 `--custom` 盖上；密码轮换在 MQTT 服务器后台做，换完在设备设置卡重填（或重新 `--custom` 预填）。真实凭据不要提交进发布仓。

## 注意

- 定制目录里只放要盖的那几份（语言、打印机、LoRa、MQTT/4G 开关、报警输出、选装件这类功能开关拼出来的配置），没给的保持出厂集的值。
- 旧的 `apn` / 公司 / MQTT 预填不再由 custom 目录承载：新定制只放功能开关拼出来的配置，出厂部署不再写设备 `/etc/ec200a-apn`（APN 留在设备上）。
- 账号、密码这类设备自治值不随主仓快照进定制（MQTT 凭据默认留在设备上；需出厂预填时由交付端在定制目录自行放填好的 `*_mqtt.toml`，真实凭据不要提交进发布仓）。
- 要改定制内容，改主仓 `config/vehicles/<车型>/custom/<定制>.toml` 的开关后重新出厂快照，不要在发布仓里手改。
