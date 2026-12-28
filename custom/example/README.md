# custom/ — 车型定制（由主仓出厂快照生成）

`custom/<定制>/` 不在发布仓里手写。它由主仓出厂快照（`rust_crane` 的 `scripts/release-stage.sh`）按车型定制生成后带进发布仓。可选哪几套定制、默认用哪一套，登记在发布仓根的 `vehicles.tsv`：`customs` 列是该车型的定制清单（逗号分隔，至少含 `standard`），`default_custom` 是默认定制。定制开关的源头在主仓 `config/vehicles/<车型>/custom/<定制>.toml`。

`custom/example/` 只是版式示例，说明一套定制长什么样；部署脚本不读它。

## 一套定制的形状

```text
custom/<定制>/
├── config/**    # 出厂部署第三步逐文件盖到设备 config/ 下的那几份
└── apn          # 可选：内容写进设备 /etc/ec200a-apn（4G APN）
```

## 怎么用

出厂部署用 `--custom <定制>` / `-Custom <定制>` 选一套。名字必须在该车型 `vehicles.tsv` 的 `customs` 里，否则报错退出、不碰设备；不带时设备上留的是出厂集里按 `default_custom` 拼好的那份。

```bash
sudo ./deploy/factory-deploy.sh --product <车型> --custom <定制>      # Linux
.\deploy\factory-deploy.ps1 -Product <车型> -Custom <定制>            # Windows
```

推的顺序是三步：程序 → 出厂集（`products/<车型>-<架构>/config/**`）→ `custom/<定制>/config/**` 盖上。

## 注意

- 定制目录里只放要盖的那几份（语言、打印机、LoRa、MQTT/4G 开关、报警输出、选装件这类），没给的保持出厂集的值。
- 账号、密码这类设备自治值不进定制（MQTT 凭据留在设备上）。
- 要改定制内容，改主仓 `config/vehicles/<车型>/custom/<定制>.toml` 的开关后重新出厂快照，不要在发布仓里手改。
