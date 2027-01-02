#Requires -Version 5.1
<#
.SYNOPSIS
    factory-deploy.ps1 — Windows 出厂部署（只支持 factory 流程）

.DESCRIPTION
    九步流程（与交付流程图一致；车型只读发布仓根 vehicles.tsv，那是唯一产品来源）：
      1 校验制品 (sha256)
      2 选车型 + 板型
      3 校验 md5 + 烧录固件（默认按 manifest.toml 的 [flash] strategy）
      4 出厂擦除
      5 推程序（运行时 + 可执行 + 最小 USB 包）
      6 推出厂集（products/<车型>-<架构>/config/**）
      7 盖上定制（custom/<车型>/<定制>/config/**；-Custom 须在该车型清单 customs 里）
      8 推载荷表（仅清单 torque = 1 且带载荷表库的车型）
      9 装自启 + 冷启动验收
         - ARM32 会先禁用出厂固件的 pre_init/S10lv_demo（它抢 DRM master 和 CMA，
           导致 Qt app 起得来但屏幕停在 LVGL demo/开机 logo），再装 S10qt-app-*
         - shell 脚本推送时统一转 LF（CRLF 会导致 shebang 失效）
         - 冷启动后除 pidof 外，还校验 DRM master 确实归本程序

    烧录全自动：
      - 启动时检查 Rockchip USB 驱动，缺 rockusb/android_winusb 时用 pnputil 静默预装
      - adb 缺失时自动解压 tools\windows\platform-tools.zip（优先随包版本，最后才用 PATH）
      - upgrade_tool.exe 缺失时自动解压 tools\windows\upgrade_tool_v2.46.zip
      - ARM32 不再交互询问，自动轮询 upgrade_tool LD 等待 maskrom
      - 烧录后自动等待 adb 设备上线，无需手动干预
      - strategy=partition 时按 parameter.txt 的 CMDLINE 顺序逐分区写：
        di -p parameter.txt，di -uboot/-misc/-boot/-recovery/-rootfs/-oem/-userdata。
        未定义缩写的分区用 `-<分区名>`（Rockchip Linux/GPT 标准用法），
        boot 优先用 manifest [flash] boot（如 boot_emmc.img）。
      - strategy=update 时走整包 `uf update.img`。
      - ARM64 仍为 `adb reboot loader` + 整包 `uf`。

    交互引导：
      - 不带任何参数且在交互终端运行时进入引导（选产品 → 补部署参数 → 目标设备/序列号 →
        本次计划 + 注意事项 → 确认；破坏性额外确认 YES；取消/EOF 退出 0 不执行）
      - 非交互/无参仍报错；显式带参数但缺 -Product 仍报错

.PARAMETER Product
    车型 id (发布仓根 vehicles.tsv 的 id 列; 如 folding / truckcrane / lorrycrane; 清单是唯一产品来源)

.PARAMETER Custom
    车型定制名 (可选; 须在 vehicles.tsv 该车型 customs 列里; 盖上 custom\<车型>\<定制>\config\**)

.PARAMETER SkipFlash
    跳过烧录（设备已烧好固件时用）

.PARAMETER FlashStrategy
    auto(默认) | partition | update
    auto 读取 flash\<board>\manifest.toml 的 [flash] strategy，缺省按架构推断
    (arm32 -> partition, arm64 -> update)。
    partition 按 parameter.txt 的分区名逐个 di（含 -rootfs/-oem/-userdata）。
    di 被拒/失败直接报错，不自动回退整包；需要整包请显式 -FlashStrategy update。

.PARAMETER Boot
    boot 变体名或镜像文件名（如 boot_emmc / boot_emmc.img），仅 ARM32 partition 生效。
    含 / \ .. 或路径一律拒绝；未登记 md5、md5/sha256 不符、不存在均报错。
    不传 = flash\<board>\boot-variants.toml 的 default。
    整包模式只允许缺省 boot 变体（整包 update.img 装的是厂家原版 boot）。

.PARAMETER ListBoot
    列出板型的 boot 变体清单（不烧录，可只带 -Product 或单独使用）

.PARAMETER LoadCharts
    仅力矩车型（vehicles.tsv torque = 1）且发布仓带载荷表库的车型: 要生成的载荷表工况代号（逗号分隔，如
    urv505wk-cnf-standard,sany-spc100-front）。显式传入时校验空/未知/重复/路径穿越并报错；
    生成 <prefix>_load_charts.toml（[[tables]] 按 key 字典序）与
    <prefix>_working_condition.toml（selected_key = 传入顺序第一项）；prefix 取清单 prefix 列。
    不传时交互终端且未 -Yes 弹编号菜单（回车=清单 default），非交互或 -Yes 取 default。

.PARAMETER ListLoadCharts
    只读列出载荷表库可选工况（不要求设备/制品/adb），退出 0；不带 -Product 时列出所有带载荷表库的力矩车型

.PARAMETER FlashWaitSec
    自动等待板子进入 maskrom/loader 的超时（秒，默认 180）

.PARAMETER BootWaitSec
    烧录后自动等待 adb 设备上线的超时（秒，默认 180）

.PARAMETER AutoSync
    制品缺失时自动执行 deploy\lib\sync.ps1 从制品通道拉取

.PARAMETER SkipDriver
    跳过 Rockchip USB 驱动检查（默认会检测 rockusb.inf / android_winusb.inf，
    缺失时解压 DriverAssitant_v5.13.zip 并用 pnputil 静默预装）

.PARAMETER DryRun
    只打印计划，不改动任何东西

.EXAMPLE
    .\deploy\factory-deploy.ps1 -Product loader

.EXAMPLE
    .\deploy\factory-deploy.ps1 -Product loader -AutoSync

.EXAMPLE
    .\deploy\factory-deploy.ps1 -Product reachstacker -Custom acme -DryRun

.EXAMPLE
    .\deploy\factory-deploy.ps1 -Product truckcrane -ListLoadCharts

.EXAMPLE
    .\deploy\factory-deploy.ps1 -Product truckcrane -LoadCharts urv505wk-cnf-standard,sany-spc100-front -DryRun -Yes

.EXAMPLE
    .\deploy\factory-deploy.ps1 -Product lorrycrane -LoadCharts urv505wk-cnf-standard -DryRun -Yes

.NOTES
    需要：管理员 PowerShell。adb 与 upgrade_tool 都优先用 tools\windows 下的随包工具，
    缺失时自动解压 platform-tools.zip / upgrade_tool_v2.46.zip；adb 才回退系统 PATH。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$Product,

    [string]$Custom = '',
    [switch]$SkipFlash,
    [switch]$SkipVerify,
    [switch]$DryRun,
    [switch]$Yes,
    [switch]$List,

    [string]$FlashStrategy = 'auto',
    [string]$Boot = '',
    [switch]$ListBoot,
    [string]$LoadCharts = '',
    [switch]$ListLoadCharts,
    [int]$FlashWaitSec = 180,
    [int]$BootWaitSec = 180,
    [switch]$AutoSync,
    [switch]$SkipDriver
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot   = Split-Path -Parent $ScriptDir
$Artifacts  = Join-Path $RepoRoot 'artifacts'
$DeviceDir  = '/data/local/tmp/qt-rust-demo'

# ---- 车型清单 (vehicles.tsv: 发布仓唯一产品来源, 制表符分隔, 带表头) ----
#   id  model  arch  board  crate  prefix  torque  customs  default_custom
# 定制目录按车型出: custom\<车型>\<定制>\config\** (同名定制会被多个车型共用, 不能都堆在按定制名分的同一个目录里)。
# 新定制只放功能开关; 旧手写 custom 里的 apn 这类非配置预填不搬, 本脚本不写 /etc/ec200a-apn。
# 主仓快照对与出厂集默认逐字节一致的定制不出目录 (git 存不了空目录): 默认定制没有目录 = 没有要盖的文件, 其余缺目录报错退出。
$VehiclesTsv = Join-Path $RepoRoot 'vehicles.tsv'
$VehiclesExpect = @('id', 'model', 'arch', 'board', 'crate', 'prefix', 'torque', 'customs', 'default_custom')

function Read-VehiclesTsv {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "找不到车型清单: $Path (发布仓需要主仓出厂快照产出的 vehicles.tsv)" }
    $rows = @(Import-Csv -LiteralPath $Path -Delimiter "`t" -Encoding UTF8)
    if ($rows.Count -eq 0) { throw "车型清单为空: $Path" }
    $header = @($rows[0].PSObject.Properties.Name)
    if (($header -join ',') -ne ($VehiclesExpect -join ',')) {
        throw "产品清单表头不符: $Path（应为制表符分隔的 $($VehiclesExpect -join ' ')）"
    }
    $map = [ordered]@{}
    foreach ($r in $rows) {
        $id = ("$($r.id)").Trim()
        if (-not $id -or $id -notmatch '^[A-Za-z0-9_-]+$') { throw "产品清单车型 id 非法: '$id' ($Path)" }
        if ($map.Contains($id)) { throw "产品清单车型重复: $id ($Path)" }
        $arch = ("$($r.arch)").Trim()
        if ($arch -ne 'arm32' -and $arch -ne 'arm64') { throw "产品清单车型 $id 的 arch 非法: '$arch' (应为 arm32|arm64)" }
        $torque = ("$($r.torque)").Trim()
        if ($torque -ne '0' -and $torque -ne '1') { throw "产品清单车型 $id 的 torque 非法: '$torque' (应为 0|1)" }
        $customs = @(("$($r.customs)").Trim() -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not ($customs -contains 'standard')) { throw "产品清单车型 $id 的 customs 至少应含 standard: '$($r.customs)'" }
        $defCustom = ("$($r.default_custom)").Trim()
        if (-not ($customs -contains $defCustom)) { throw "产品清单车型 $id 的 default_custom '$defCustom' 不在 customs 里" }
        $board = ("$($r.board)").Trim()
        $crate = ("$($r.crate)").Trim()
        $prefix = ("$($r.prefix)").Trim()
        if (-not $board -or -not $crate -or -not $prefix) { throw "产品清单车型 $id 缺 board/crate/prefix" }
        $map[$id] = @{
            Id = $id; Model = ("$($r.model)").Trim(); Arch = $arch; Board = $board; Crate = $crate
            Prefix = $prefix; Torque = ($torque -eq '1'); Customs = $customs; DefaultCustom = $defCustom
        }
    }
    return $map
}

$Vehicles = Read-VehiclesTsv -Path $VehiclesTsv
$VehicleIds = @($Vehicles.Keys)

function Test-LoadChartsVehicle {
    param([string]$VehicleId)
    if (-not $Vehicles.Contains($VehicleId)) { return $false }
    if (-not $Vehicles[$VehicleId].Torque) { return $false }
    $lib = Join-Path $RepoRoot ("products\" + $VehicleId + "-" + $Vehicles[$VehicleId].Arch + "\load-charts")
    return (Test-Path -LiteralPath (Join-Path $lib 'load-charts.toml') -PathType Leaf)
}

if ($List) {
    $VehicleIds | ForEach-Object { $_ }
    exit 0
}

$noArgInteractive = $false
if ($PSBoundParameters.Count -eq 0) {
    try {
        $noArgInteractive = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected
    } catch {
        $noArgInteractive = $false
    }
}

if (-not $Product -and -not $ListBoot -and -not $ListLoadCharts -and -not $noArgInteractive) { throw "必须指定 -Product <车型>（读 vehicles.tsv: $($VehicleIds -join ' | ')）" }
if ($Product -and -not $Vehicles.Contains($Product)) { throw "非法车型 '$Product'；可用见 vehicles.tsv: $($VehicleIds -join ' ')" }
if ($FlashStrategy -ne 'auto' -and $FlashStrategy -ne 'partition' -and $FlashStrategy -ne 'update') {
    throw "非法 -FlashStrategy '$FlashStrategy'（只能是 auto | partition | update）"
}
if ($Product -and $Custom -and -not ($Vehicles[$Product].Customs -contains $Custom)) {
    throw "非法 -Custom '$Custom'：不在车型 $Product 的定制清单 customs 里（可选: $($Vehicles[$Product].Customs -join ', ')）"
}

$loadChartsExplicit = $PSBoundParameters.ContainsKey('LoadCharts')
if (($loadChartsExplicit -or $ListLoadCharts) -and $Product) {
    if (-not $Vehicles[$Product].Torque) {
        throw "-LoadCharts / -ListLoadCharts 仅支持力矩车型（vehicles.tsv torque = 1），当前 -Product $Product"
    }
    if ($loadChartsExplicit -and -not (Test-LoadChartsVehicle $Product)) {
        throw "车型 $Product 没有载荷表库: products\$Product-$($Vehicles[$Product].Arch)\load-charts\load-charts.toml"
    }
}
$script:LoadChartsDir = if ($Product) { Join-Path $RepoRoot ("products\" + $Product + "-" + $Vehicles[$Product].Arch + "\load-charts") } else { '' }
# ---- boot 变体清单解析（与主仓 firmware/<board>/boot-variants.toml 同 schema）----
function Get-TomlTopValue {
    param([string]$Path, [string]$Key)
    if (-not (Test-Path -Path $Path)) { return '' }
    $cur = ''
    foreach ($line in Get-Content -Path $Path) {
        if ($line -match '^\s*\[([^\]]+)\]\s*$') { $cur = $Matches[1].Trim(); continue }
        if ($cur -ne '') { continue }
        if ($line -match ('^\s*' + [regex]::Escape($Key) + '\s*=\s*"(.*)"\s*$')) { return $Matches[1] }
        if ($line -match ('^\s*' + [regex]::Escape($Key) + "\s*=\s*'(.*)'\s*$")) { return $Matches[1] }
    }
    return ''
}

function Get-TomlSectionMap {
    param([string]$Path, [string]$Section)
    $map = @{}
    if (-not (Test-Path -Path $Path)) { return $map }
    $cur = ''
    foreach ($line in Get-Content -Path $Path) {
        if ($line -match '^\s*\[([^\]]+)\]\s*$') { $cur = $Matches[1].Trim(); continue }
        if ($cur -ne $Section) { continue }
        if ($line -match '^\s*([A-Za-z0-9_]+)\s*=\s*"(.*)"\s*$') { $map[$Matches[1]] = $Matches[2] }
        elseif ($line -match "^\s*([A-Za-z0-9_]+)\s*=\s*'(.*)'\s*$") { $map[$Matches[1]] = $Matches[2] }
    }
    return $map
}

function Get-BootVariantNames {
    param([string]$Path)
    $names = @()
    if (-not (Test-Path -Path $Path)) { return $names }
    foreach ($line in Get-Content -Path $Path) {
        if ($line -match '^\s*\[\s*variants\.([A-Za-z0-9_]+)\s*\]\s*$') { $names += $Matches[1] }
    }
    return $names
}

function Get-BootVariant {
    param([string]$Path, [string]$Name)
    if (-not (Test-Path -Path $Path)) { return $null }
    $map = Get-TomlSectionMap -Path $Path -Section "variants.$Name"
    if ($map.Count -eq 0) { return $null }
    return $map
}

function Find-BootVariantByFile {
    param([string]$Path, [string]$File)
    foreach ($n in @(Get-BootVariantNames -Path $Path)) {
        $v = Get-BootVariant -Path $Path -Name $n
        if ($v -and $v['file'] -eq $File) { return $n }
    }
    return ''
}

function Get-BootVariantsAvailable {
    param([string]$Path)
    if (-not (Test-Path -Path $Path)) { return '无 boot-variants.toml' }
    $items = @()
    foreach ($n in @(Get-BootVariantNames -Path $Path)) {
        $v = Get-BootVariant -Path $Path -Name $n
        $items += "$n ($($v['file']))"
    }
    if ($items.Count -eq 0) { return '无' }
    return ($items -join ', ')
}

# ---- truckcrane 载荷表库解析 / 校验 / 选择 / 生成 (纯 PowerShell 原生实现, 无第三方依赖) ----
function Test-LoadChartNumberToken {
    param([string]$Token)
    return ($Token -match '^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$')
}

function Read-LoadChartCsv {
    param([string]$Path, [string]$Key)
    $lines = @(Get-Content -LiteralPath $Path -Encoding UTF8)
    $radii = @()
    $rows = @()
    $haveHeader = $false
    $lineno = 0
    foreach ($rawLine in $lines) {
        $lineno++
        $line = $rawLine.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $cells = @($line -split ',' | ForEach-Object { $_.Trim() })
        if (-not $haveHeader) {
            if ($cells[0] -ne 'L/R(m)') { throw "CSV $Key 第 $lineno 行表头首列应为 L/R(m)，实际 '$($cells[0])'" }
            if ($cells.Count -lt 2) { throw "CSV $Key 表头缺少幅度列" }
            $prev = $null
            for ($i = 1; $i -lt $cells.Count; $i++) {
                $tok = $cells[$i]
                if ($tok -eq '') { throw "CSV $Key 表头第 $($i + 1) 列幅度为空" }
                if (-not (Test-LoadChartNumberToken -Token $tok)) { throw "CSV $Key 表头幅度不是数字: '$tok'" }
                $v = [double]::Parse($tok, [Globalization.CultureInfo]::InvariantCulture)
                if ($v -le 0) { throw "CSV $Key 表头幅度必须 > 0: $tok" }
                if ($null -ne $prev -and $v -le $prev) { throw "CSV $Key 表头半径必须严格递增: $($radii[$radii.Count - 1]) -> $tok" }
                $prev = $v
                $radii += $tok
            }
            $haveHeader = $true
            continue
        }
        if ($cells[0] -eq '') { throw "CSV $Key 第 $lineno 行臂长为空" }
        $boomTok = $cells[0]
        if (-not (Test-LoadChartNumberToken -Token $boomTok)) { throw "CSV $Key 第 $lineno 行臂长不是数字: '$boomTok'" }
        $boom = [double]::Parse($boomTok, [Globalization.CultureInfo]::InvariantCulture)
        if ($boom -le 0) { throw "CSV $Key 第 $lineno 行臂长必须 > 0: $boomTok" }
        if ($rows.Count -gt 0 -and $boom -le $rows[$rows.Count - 1].Boom) {
            throw "CSV $Key 臂长必须严格递增: 第 $lineno 行 $boomTok <= 上一行 $($rows[$rows.Count - 1].BoomToken)"
        }
        if (($cells.Count - 1) -gt $radii.Count) {
            throw "CSV $Key 第 $lineno 行列数 ($($cells.Count)) 超过表头列数 ($($radii.Count + 1))"
        }
        $points = @()
        for ($i = 1; $i -lt $cells.Count; $i++) {
            $tok = $cells[$i]
            if ($tok -eq '') { continue }
            if (-not (Test-LoadChartNumberToken -Token $tok)) { throw "CSV $Key 第 $lineno 行载荷不是数字: '$tok'" }
            $load = [double]::Parse($tok, [Globalization.CultureInfo]::InvariantCulture)
            if ($load -le 0) { throw "CSV $Key 第 $lineno 行载荷必须 > 0: $tok" }
            $points += @{ Radius = $radii[$i - 1]; Load = $tok }
        }
        if ($points.Count -lt 2) { throw "CSV $Key 第 $lineno 行有效载荷点 < 2 ($($points.Count))" }
        $rows += @{ Boom = $boom; BoomToken = $boomTok; Points = $points }
    }
    if (-not $haveHeader) { throw "CSV $Key 没有表头行" }
    if ($rows.Count -lt 2) { throw "CSV $Key 数据行 < 2 ($($rows.Count))" }
    return $rows
}

function Read-LoadChartManifest {
    param([string]$LibDir)
    if (-not (Test-Path -LiteralPath $LibDir -PathType Container)) { throw "缺少载荷表库目录: $LibDir" }
    $manifestPath = Join-Path $LibDir 'load-charts.toml'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw "缺少载荷表库清单: $manifestPath" }
    $defaults = @()
    $order = @()
    $sections = @{}
    $cur = ''
    $curMap = $null
    foreach ($rawLine in @(Get-Content -LiteralPath $manifestPath -Encoding UTF8)) {
        $line = $rawLine.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        if ($line -match '^\[\s*charts\.([^\]]+?)\s*\]$') {
            $name = $Matches[1].Trim()
            if ($sections.ContainsKey($name)) { throw "载荷表库清单存在重复节: [charts.$name]" }
            $cur = $name
            $curMap = @{}
            $sections[$name] = $curMap
            $order += $name
            continue
        }
        if ($line -match '^\[\s*([^\]]+?)\s*\]$') {
            throw "解析 $manifestPath 失败: 不支持的节 [$($Matches[1])]"
        }
        if ($cur) {
            if ($line -match '^([A-Za-z0-9_]+)\s*=\s*"(.*)"\s*$') {
                $curMap[$Matches[1]] = @{ Kind = 'string'; Value = $Matches[2] }
            } elseif ($line -match '^([A-Za-z0-9_]+)\s*=\s*(true|false)\s*$') {
                $curMap[$Matches[1]] = @{ Kind = 'bool'; Value = ($Matches[2] -eq 'true') }
            } else {
                throw "解析 $manifestPath 失败: 无法识别行: $line"
            }
        } else {
            if ($line -match '^default\s*=\s*\[(.*)\]\s*$') {
                $inner = $Matches[1]
                foreach ($m in [regex]::Matches($inner, '"([^"]*)"')) { $defaults += $m.Groups[1].Value }
                $rest = [regex]::Replace($inner, '"[^"]*"', '') -replace ',', ''
                if ($rest.Trim()) { throw "解析 $manifestPath 失败: default 数组格式非法" }
            } elseif ($line -match '^([A-Za-z0-9_]+)\s*=') {
                throw "解析 $manifestPath 失败: 未知顶层字段 $($Matches[1])"
            } else {
                throw "解析 $manifestPath 失败: 无法识别行: $line"
            }
        }
    }
    if ($defaults.Count -eq 0) { throw "载荷表库清单缺少非空 default 列表: $manifestPath" }
    if ($order.Count -eq 0) { throw "载荷表库清单缺少 [charts.<key>] 条目: $manifestPath" }
    $result = @{
        Dir = $LibDir
        Manifest = $manifestPath
        Default = @()
        Order = @()
        Charts = @{}
    }
    $required = @('key', 'file', 'model', 'name_zh', 'name_en', 'unit', 'hook_deducted', 'hook_note', 'origin', 'sha256', 'kind')
    $stringFields = @('key', 'file', 'model', 'name_zh', 'name_en', 'unit', 'hook_note', 'origin', 'sha256', 'kind')
    foreach ($sectionKey in $order) {
        $map = $sections[$sectionKey]
        foreach ($f in $required) {
            if (-not $map.ContainsKey($f)) { throw "[charts.$sectionKey] 缺少字段: $f" }
        }
        $c = @{}
        foreach ($f in $stringFields) {
            if ($map[$f].Kind -ne 'string' -or -not $map[$f].Value.Trim()) {
                throw "[charts.$sectionKey] 字段 $f 必须是非空字符串"
            }
            $c[$f] = $map[$f].Value
        }
        if ($map['hook_deducted'].Kind -ne 'bool') {
            throw "[charts.$sectionKey] 字段 hook_deducted 必须是布尔值 true/false"
        }
        $c['hook_deducted'] = [bool]$map['hook_deducted'].Value
        $key = $c['key']
        if ($key -ne $sectionKey) { throw "[charts.$sectionKey] key='$key' 与节名不一致" }
        if ($key -in @('', '.', '..') -or $key -match '[\\/,]' -or $key -match '\.\.' -or $key -match '\s') {
            throw "[charts.$sectionKey] 非法 key: '$key'"
        }
        $fileName = $c['file']
        if ($fileName -in @('', '.', '..') -or $fileName -match '[\\/]' -or $fileName -match '\.\.') {
            throw "[charts.$key] 非法 file: '$fileName'"
        }
        $csvPath = Join-Path $LibDir $fileName
        if (-not (Test-Path -LiteralPath $csvPath -PathType Leaf)) { throw "[charts.$key] CSV 不存在: $fileName" }
        $sha = $c['sha256']
        if ($sha -notmatch '^[0-9a-fA-F]{64}$') { throw "[charts.$key] sha256 格式非法: '$sha'" }
        $got = (Get-FileHash -LiteralPath $csvPath -Algorithm SHA256).Hash.ToLower()
        if ($got -ne $sha.ToLower()) { throw "[charts.$key] CSV sha256 不匹配: 期望 $($sha.ToLower()) 实际 $got" }
        if ($c['unit'] -ne 't') { throw "[charts.$key] unit 必须为 t，实际 '$($c['unit'])'" }
        $c['rows'] = @(Read-LoadChartCsv -Path $csvPath -Key $key)
        $c['csv_path'] = $csvPath
        $result.Charts[$key] = $c
        $result.Order += $key
    }
    $seen = @{}
    foreach ($d in $defaults) {
        if (-not $result.Charts.ContainsKey($d)) {
            throw "default 包含未知代号: '$d'；可用代号: $((Get-LoadChartAvailableText -Lib $result))"
        }
        if ($seen.ContainsKey($d)) { throw "default 存在重复代号: '$d'" }
        $seen[$d] = $true
        $result.Default += $d
    }
    return $result
}

function Get-LoadChartAvailableText {
    param($Lib)
    $items = @()
    foreach ($k in $Lib.Order) {
        $c = $Lib.Charts[$k]
        $items += "$k ($($c['name_zh']) / $($c['name_en']))"
    }
    return ($items -join ', ')
}

function Get-LoadChartOriginSummary {
    param([string]$Text, [int]$Limit = 72)
    $s = ($Text -replace '\s+', ' ').Trim()
    if ($s.Length -le $Limit) { return $s }
    return $s.Substring(0, $Limit - 1) + '…'
}

function Show-LoadChartList {
    param($Lib)
    Write-Host "载荷表库: $($Lib.Dir) (default: $($Lib.Default -join ', '))"
    for ($i = 0; $i -lt $Lib.Order.Count; $i++) {
        $key = $Lib.Order[$i]
        $c = $Lib.Charts[$key]
        $tags = @()
        if ($Lib.Default -contains $key) { $tags += '默认' } else { $tags += '非默认' }
        if ($c['kind'] -eq 'sample') { $tags += '测试样本' } else { $tags += $c['kind'] }
        if ($c['hook_deducted']) { $tags += '已扣吊钩重' } else { $tags += '未扣吊钩重' }
        Write-Host "  $($i + 1). $key  [$($tags -join '] [')]  $($c['model'])  $($c['name_zh']) / $($c['name_en'])"
        Write-Host "     hook_note: $($c['hook_note'])"
        Write-Host "     origin: $(Get-LoadChartOriginSummary -Text ($c['origin']))"
    }
}

function Show-TruckcraneLoadCharts {
    param([string]$LibDir)
    $lib = Read-LoadChartManifest -LibDir $LibDir
    Show-LoadChartList -Lib $lib
}

function Resolve-LoadChartKeys {
    param($Lib, [string]$Raw, [switch]$AllowTokens)
    $avail = Get-LoadChartAvailableText -Lib $Lib
    if ($null -eq $Raw -or $Raw.Trim() -eq '') {
        throw "载荷表选择为空；可用代号: $avail；用法: -LoadCharts <k1,k2>（逗号分隔，不带空项）"
    }
    $tokens = @($Raw -split ',' | ForEach-Object { $_.Trim() })
    $keys = @()
    $seen = @{}
    foreach ($tok in $tokens) {
        if ($tok -eq '') {
            throw "载荷表选择含空元素: '$Raw'；可用代号: $avail；用法: -LoadCharts <k1,k2>（逗号分隔，不带空项）"
        }
        if ($tok -match '[\\/]' -or $tok -match '\.\.') {
            throw "非法载荷表代号 '$tok'（不接受 /、\、..）；可用代号: $avail"
        }
        if ($AllowTokens -and $tok -match '^[0-9]+$') {
            $idx = [int]$tok
            if ($idx -lt 1 -or $idx -gt $Lib.Order.Count) {
                throw "编号超出范围: $tok (可选 1-$($Lib.Order.Count) 或代号)；可用代号: $avail"
            }
            $key = $Lib.Order[$idx - 1]
        } else {
            if (-not $Lib.Charts.ContainsKey($tok)) { throw "未知载荷表代号 '$tok'；可用代号: $avail" }
            $key = $tok
        }
        if ($seen.ContainsKey($key)) { throw "重复载荷表代号 '$key'；每个工况只能选一次；可用代号: $avail" }
        $seen[$key] = $true
        $keys += $key
    }
    return $keys
}

function Read-LoadChartSelection {
    param($Lib, [string]$Raw, [switch]$Explicit, [switch]$Yes)
    if ($Explicit) {
        return @(Resolve-LoadChartKeys -Lib $Lib -Raw $Raw)
    }
    $interactive = $false
    if (-not $Yes) {
        try { $interactive = -not [Console]::IsInputRedirected } catch { $interactive = $false }
    }
    if (-not $interactive) {
        return @($Lib.Default)
    }
    Show-LoadChartList -Lib $Lib
    while ($true) {
        Write-Host -NoNewline '请选择工况编号或代号 (逗号分隔; 直接回车=清单默认): '
        $inputLine = [Console]::In.ReadLine()
        if ($null -eq $inputLine) {
            Write-Host ''
            throw '读取载荷表选择失败 (EOF)'
        }
        if ($inputLine.Trim() -eq '') {
            return @($Lib.Default)
        }
        try {
            return @(Resolve-LoadChartKeys -Lib $Lib -Raw $inputLine -AllowTokens)
        } catch {
            Write-Warn2 "输入非法: $($_.Exception.Message)"
        }
    }
}

function ConvertTo-LoadChartTomlString {
    param([string]$Text)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if ($code -eq 92) { [void]$sb.Append('\\') }
        elseif ($code -eq 34) { [void]$sb.Append('\"') }
        elseif ($code -eq 10) { [void]$sb.Append('\n') }
        elseif ($code -eq 13) { [void]$sb.Append('\r') }
        elseif ($code -eq 9) { [void]$sb.Append('\t') }
        elseif ($code -lt 32 -or $code -eq 127) { [void]$sb.Append(('\u{0:X4}' -f $code)) }
        else { [void]$sb.Append($ch) }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function New-LoadChartTomlFiles {
    param($Lib, [string[]]$Keys, [string]$OutDir, [string]$Product)
    foreach ($k in $Keys) {
        if (-not $Lib.Charts.ContainsKey($k)) { throw "内部错误: 未知载荷表代号 '$k'" }
    }
    if ($Keys.Count -eq 0) { throw '内部错误: 载荷表选择为空' }
    if (-not $Vehicles.Contains($Product)) { throw "内部错误: 未知产品 '$Product'" }
    # prefix 取清单 prefix 列 (去尾部下划线); 标题用 车型 + model
    $prefix = $Vehicles[$Product].Prefix.TrimEnd('_')
    $craneLabel = ("$Product $($Vehicles[$Product].Model)").Trim()
    $selectedKey = $Keys[0]
    $sortedKeys = @()
    foreach ($k in $Keys) { $sortedKeys += $k }
    for ($i = 0; $i -lt $sortedKeys.Count; $i++) {
        for ($j = $i + 1; $j -lt $sortedKeys.Count; $j++) {
            if ([string]::CompareOrdinal($sortedKeys[$j], $sortedKeys[$i]) -lt 0) {
                $tmp = $sortedKeys[$i]
                $sortedKeys[$i] = $sortedKeys[$j]
                $sortedKeys[$j] = $tmp
            }
        }
    }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("# ${craneLabel}载荷表 (臂长 × 幅度 → 额定载荷)")
    $lines.Add('#')
    $lines.Add("# 本文件由发布仓 deploy/factory-deploy.ps1 按所选工况生成 (载荷表库: products\$Product-$($Vehicles[$Product].Arch)\load-charts/)。")
    $lines.Add("# 所选工况(用户顺序): $($Keys -join ','); selected_key = $(ConvertTo-LoadChartTomlString -Text $selectedKey) (见 ${prefix}_working_condition.toml)。")
    $lines.Add('# 数值来源: 载荷表库 CSV (unit = t, 原表数值原样换算, 保留精确幅度; 各表 hook_note 见载荷表库清单)。')
    $hookWarning = $false
    foreach ($k in $Keys) {
        if (-not $Lib.Charts[$k]['hook_deducted']) { $hookWarning = $true }
    }
    if ($hookWarning) {
        $lines.Add('# 未扣吊钩重提示: hook_deducted = false 的表原表未扣 50 kg 吊钩及索具/附件重量, 现场须按实际钩重核定。')
    }
    $lines.Add('#')
    $lines.Add('# 结构: schema_version = 2; [[tables]] 数量任意 (至少一张), 每项 key 在集合内唯一,')
    $lines.Add('# name_zh/name_en 为只读显示名; 每行一条 [[tables.rows]],')
    $lines.Add('# loads = [[幅度 m, 载荷 t], ...] (行内幅度严格递增, 每行 ≥2 点)。')
    $lines.Add('')
    $lines.Add('schema_version = 2')
    foreach ($k in $sortedKeys) {
        $c = $Lib.Charts[$k]
        $lines.Add('')
        $lines.Add('[[tables]]')
        $lines.Add("key = $(ConvertTo-LoadChartTomlString -Text ($c['key']))")
        $lines.Add("name_zh = $(ConvertTo-LoadChartTomlString -Text ($c['name_zh']))")
        $lines.Add("name_en = $(ConvertTo-LoadChartTomlString -Text ($c['name_en']))")
        foreach ($row in $c['rows']) {
            $lines.Add('')
            $lines.Add('[[tables.rows]]')
            $lines.Add("boom_length_m = $($row.BoomToken)")
            $loadParts = @()
            foreach ($pt in $row.Points) { $loadParts += "[$($pt.Radius), $($pt.Load)]" }
            $lines.Add("loads = [$($loadParts -join ', ')]")
        }
    }
    if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $OutDir -Force)
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $chartsPath = Join-Path $OutDir "${prefix}_load_charts.toml"
    $wcPath = Join-Path $OutDir "${prefix}_working_condition.toml"
    [IO.File]::WriteAllText($chartsPath, (($lines -join "`n") + "`n"), $utf8NoBom)
    $wcLines = @(
        '# 选中载荷表配置 (设备自治: push/升级不覆盖)',
        "# selected_key = 当前选中的载荷表 key, 须存在于 ${prefix}_load_charts.toml",
        '# 支持任意表 key; 旧版 condition = full/half/none 读取时自动迁移为对应表 key',
        '# 键缺失/取值非法/指向已删除表 → 启动回退第一张有效表并原子写回',
        ('selected_key = ' + (ConvertTo-LoadChartTomlString -Text $selectedKey))
    )
    [IO.File]::WriteAllText($wcPath, (($wcLines -join "`n") + "`n"), $utf8NoBom)
    return @{ ChartsPath = $chartsPath; WorkingConditionPath = $wcPath; SelectedKey = $selectedKey; SelectedKeys = @($Keys) }
}

if ($ListLoadCharts) {
    if ($Product) {
        Show-TruckcraneLoadCharts -LibDir $script:LoadChartsDir
    } else {
        $anyLc = $false
        foreach ($vid in $VehicleIds) {
            if (-not (Test-LoadChartsVehicle $vid)) { continue }
            $anyLc = $true
            Write-Host "== $vid ($($Vehicles[$vid].Model)) =="
            Show-TruckcraneLoadCharts -LibDir (Join-Path $RepoRoot ("products\" + $vid + "-" + $Vehicles[$vid].Arch + "\load-charts"))
        }
        if (-not $anyLc) { throw '没有带载荷表库的力矩车型（vehicles.tsv 里 torque = 1 且 products\<车型>-<架构>\load-charts\load-charts.toml 存在）' }
    }
    exit 0
}

if ($ListBoot) {
    $boardsToList = @()
    if ($Product) { $boardsToList += $Vehicles[$Product].Board }
    else {
        Get-ChildItem -Path (Join-Path $RepoRoot 'flash') -Directory | ForEach-Object {
            if (Test-Path (Join-Path $_.FullName 'boot-variants.toml')) { $boardsToList += $_.Name }
        }
    }
    foreach ($b in $boardsToList) {
        $vf = Join-Path $RepoRoot "flash\$b\boot-variants.toml"
        if (-not (Test-Path $vf)) { throw "flash\$b 没有 boot-variants.toml" }
        $dn = Get-TomlTopValue -Path $vf -Key 'default'
        Write-Host "板型 $b boot 变体 (default: $dn):"
        foreach ($n in @(Get-BootVariantNames -Path $vf)) {
            $v = Get-BootVariant -Path $vf -Name $n
            $mark = if ($n -eq $dn) { ' [default]' } else { '' }
            Write-Host "  $n  $($v['file'])$mark  $($v['description'])"
        }
    }
    exit 0
}

# ---- 无参交互引导（PowerShell 5.1；只读检测/读配置；确认后赋给原部署流程参数，不复制部署逻辑）----
function Read-GuideLine {
    param([string]$Prompt)
    [Console]::Write($Prompt)
    $line = [Console]::ReadLine()
    if ($null -eq $line) {
        Write-Host ''
        Write-Host '已取消，未执行任何操作'
        exit 0
    }
    $line = $line.Trim()
    if ($line -eq 'q' -or $line -eq 'Q') {
        Write-Host ''
        Write-Host '已取消，未执行任何操作'
        exit 0
    }
    return $line
}

function Ask-GuideYesNo {
    param([string]$Prompt)
    $ans = Read-GuideLine -Prompt $Prompt
    return ($ans -match '^(?i:y|yes)$')
}

function Show-InteractiveGuide {
    Write-Host '==================== 发布仓部署引导 (factory-deploy) ===================='
    Write-Host "产品清单: $VehiclesTsv"
    Write-Host "请选择车型（输入编号 1-$($VehicleIds.Count) 或车型名；输入 q 取消）:"
    $guideProducts = @($VehicleIds)
    for ($gi = 0; $gi -lt $guideProducts.Count; $gi++) {
        $gp = $guideProducts[$gi]
        $gpInfo = $Vehicles[$gp]
        Write-Host ("  {0}) {1,-12} ({2} / {3}, crate {4})" -f ($gi + 1), $gp, $gpInfo.Arch, $gpInfo.Board, $gpInfo.Crate)
    }
    $gProduct = ''
    while (-not $gProduct) {
        $choice = Read-GuideLine -Prompt "请选择车型 [1-$($guideProducts.Count) 或车型名]: "
        if ($choice -match '^[0-9]+$') {
            $n = [int]$choice
            if ($n -ge 1 -and $n -le $guideProducts.Count) { $gProduct = $guideProducts[$n - 1]; break }
        }
        if ($guideProducts -contains $choice) { $gProduct = $choice; break }
        Write-Host ("无效选择，请重新输入编号 1-{0} 或车型名（{1}）。" -f $guideProducts.Count, ($guideProducts -join ' '))
    }
    $gInfo = $Vehicles[$gProduct]
    $gArch = $gInfo.Arch
    $gBoard = $gInfo.Board
    $gCrate = $gInfo.Crate
    Write-Host ''
    Write-Host "产品: $gProduct ($gArch / $gBoard / $gCrate)"

    Write-Host ''
    Write-Host '---- 补部署参数（直接回车用默认；输入 q 取消）----'
    $gCustom = ''
    $gCustomValid = @($gInfo.Customs)
    $gCustomDefault = $gInfo.DefaultCustom
    while ($true) {
        $gCustom = Read-GuideLine -Prompt ("CUSTOM（可选，该车型定制之一: {0}，对应 custom\{2}\<定制>；空=不盖定制，出厂集已是默认定制 {1}）: " -f ($gCustomValid -join ', '), $gCustomDefault, $gProduct)
        if (-not $gCustom) { break }
        if ($gCustomValid -contains $gCustom) { break }
        Write-Host ("无效 CUSTOM='{0}'：不在车型 {1} 的 customs 里（可选: {2}）。" -f $gCustom, $gProduct, ($gCustomValid -join ', '))
    }

    $gBoot = ''
    $gBootSupported = $false
    $gBootDefault = ''
    $gBootAvailable = ''
    $bootVf = Join-Path $RepoRoot "flash\$gBoard\boot-variants.toml"
    if ($gArch -eq 'arm32' -and (Test-Path -Path $bootVf)) {
        $gBootSupported = $true
        $gBootDefault = Get-TomlTopValue -Path $bootVf -Key 'default'
        $names = @(Get-BootVariantNames -Path $bootVf)
        $gBootAvailable = $names -join ', '
        Write-Host "可用 boot 变体 (板型 $gBoard，等价 -ListBoot):"
        foreach ($vn in $names) {
            $v = Get-BootVariant -Path $bootVf -Name $vn
            $mark = if ($vn -eq $gBootDefault) { ' [default]' } else { '' }
            Write-Host "  $vn  $($v['file'])$mark  $($v['description'])"
        }
        $bootDefaultLabel = if ($gBootDefault) { $gBootDefault } else { '无' }
        $gBoot = Read-GuideLine -Prompt ("BOOT（可选，变体名或文件名；直接回车=清单 default {0}）: " -f $bootDefaultLabel)
    }

    $gStrategy = 'auto'
    while ($true) {
        $sIn = Read-GuideLine -Prompt 'STRATEGY [auto|partition|update，回车默认 auto（ARM32 默认 partition，ARM64 默认 update）]: '
        if (-not $sIn) { $gStrategy = 'auto'; break }
        if ($sIn -eq 'auto' -or $sIn -eq 'partition' -or $sIn -eq 'update') { $gStrategy = $sIn; break }
        Write-Host "无效 STRATEGY='$sIn'，请输入 auto、partition 或 update（直接回车用默认 auto）。"
    }

    $gLoadCharts = ''
    $gLoadChartsSupported = $false
    $gLoadChartsDefault = ''
    $gLoadChartsKeys = ''
    if ($gInfo.Torque -and (Test-LoadChartsVehicle $gProduct)) {
        $gLoadChartsSupported = $true
        $lcDir = Join-Path $RepoRoot ("products\$gProduct-$($gInfo.Arch)\load-charts")
        $lcFile = Join-Path $lcDir 'load-charts.toml'
        if (Test-Path -Path $lcFile) {
            $lcLines = @(Get-Content -Path $lcFile)
            $lcKeys = @()
            foreach ($ll in $lcLines) {
                if ($ll -match '^\[charts\.([^\]]+)\]') { $lcKeys += $Matches[1] }
            }
            $gLoadChartsKeys = $lcKeys -join ','
            foreach ($ll in $lcLines) {
                if ($ll -match '^\s*default\s*=\s*\[') {
                    $defParts = @()
                    foreach ($m in [regex]::Matches($ll, '"([^"]+)"')) { $defParts += $m.Groups[1].Value }
                    $gLoadChartsDefault = $defParts -join ','
                    break
                }
            }
        }
        Write-Host '可用载荷表工况 (等价 -ListLoadCharts):'
        Show-TruckcraneLoadCharts -LibDir $lcDir
        $lcKeysLabel = if ($gLoadChartsKeys) { $gLoadChartsKeys } else { '无' }
        $lcDefaultLabel = if ($gLoadChartsDefault) { $gLoadChartsDefault } else { '无' }
        $gLoadCharts = Read-GuideLine -Prompt ("LOAD_CHARTS（可选，逗号分隔代号；可用: {0}；库默认: {1}；空=库默认）: " -f $lcKeysLabel, $lcDefaultLabel)
    } elseif ($gInfo.Torque) {
        Write-Host "车型 $gProduct 是力矩车型，但发布仓没有载荷表库 (products\$gProduct-$($gInfo.Arch)\load-charts)：出厂部署不生成载荷表，须手工拷贝。"
    }

    $gSkipFlash = Ask-GuideYesNo -Prompt 'SKIP_FLASH=1? [y/N]（跳过烧录固件；默认 N）: '
    $gSkipVerify = Ask-GuideYesNo -Prompt 'SKIP_VERIFY=1? [y/N]（跳过制品校验；默认 N）: '
    $gDryRun = Ask-GuideYesNo -Prompt 'DRY_RUN=1? [y/N]（只打印计划不改设备；默认 N）: '

    Write-Host ''
    $gSerial = ''
    $gMultiDevice = $false
    $gDeviceStatus = ''
    $gDevices = @()
    $adbOk = $false
    $adbOut = @()
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $adbCmd = Get-Command adb -ErrorAction SilentlyContinue
        if ($adbCmd) {
            $adbOut = @(& adb devices 2>&1 | ForEach-Object { "$_" })
            if ($LASTEXITCODE -eq 0) { $adbOk = $true }
        }
    } catch {
        $adbOk = $false
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($adbOk) {
        foreach ($dl in $adbOut) {
            $dline = "$dl".Trim()
            if (-not $dline) { continue }
            if ($dline -like 'List of devices attached*') { continue }
            if ($dline.StartsWith('*')) { continue }
            $parts = @($dline -split '\s+')
            if ($parts.Count -ge 2 -and $parts[1] -eq 'device' -and $parts[0]) { $gDevices += $parts[0] }
        }
    }
    if ($gDevices.Count -eq 0) {
        Write-Host '未检测到 adb 设备'
        $gDeviceStatus = '未检测到 adb 设备'
    } elseif ($gDevices.Count -eq 1) {
        $gSerial = $gDevices[0]
        Write-Host "检测到 1 台 adb 设备: $gSerial（自动采用 SERIAL=$gSerial）"
        $gDeviceStatus = "SERIAL=$gSerial"
    } else {
        $gMultiDevice = $true
        Write-Host '检测到多台 adb 设备，请选择目标设备（输入编号或序列号；多台设备必须用 SERIAL=<序列号> 指定）:'
        for ($di = 0; $di -lt $gDevices.Count; $di++) {
            Write-Host ("  {0}) {1}" -f ($di + 1), $gDevices[$di])
        }
        while (-not $gSerial) {
            $dc = Read-GuideLine -Prompt '请选择目标设备（编号或序列号；输入 q 取消）: '
            if ($dc -match '^[0-9]+$') {
                $dn = [int]$dc
                if ($dn -ge 1 -and $dn -le $gDevices.Count) { $gSerial = $gDevices[$dn - 1]; break }
            }
            if ($gDevices -contains $dc) { $gSerial = $dc; break }
            Write-Host '无效选择，请重新输入编号或完整序列号（输入 q 取消）。'
        }
        $gDeviceStatus = "SERIAL=$gSerial"
    }

    $makeEquiv = "make deploy PRODUCT=$gProduct"
    $scriptEquiv = if ($gSerial) { "sudo env ANDROID_SERIAL=$gSerial ./deploy/factory-deploy.sh --product $gProduct" } else { "sudo ./deploy/factory-deploy.sh --product $gProduct" }
    $psEquiv = ".\deploy\factory-deploy.ps1 -Product $gProduct"
    if ($gCustom) { $makeEquiv += " CUSTOM=$gCustom"; $scriptEquiv += " --custom $gCustom"; $psEquiv += " -Custom $gCustom" }
    if ($gBootSupported -and $gBoot) { $makeEquiv += " BOOT=$gBoot"; $scriptEquiv += " --boot $gBoot"; $psEquiv += " -Boot $gBoot" }
    $makeEquiv += " STRATEGY=$gStrategy"
    $scriptEquiv += " --strategy $gStrategy"
    $psEquiv += " -FlashStrategy $gStrategy"
    if ($gLoadChartsSupported -and $gLoadCharts) { $makeEquiv += " LOAD_CHARTS=$gLoadCharts"; $scriptEquiv += " --load-charts $gLoadCharts"; $psEquiv += " -LoadCharts $gLoadCharts" }
    if ($gSkipFlash) { $makeEquiv += " SKIP_FLASH=1"; $scriptEquiv += " --skip-flash"; $psEquiv += " -SkipFlash" }
    if ($gSkipVerify) { $makeEquiv += " SKIP_VERIFY=1"; $scriptEquiv += " --skip-verify"; $psEquiv += " -SkipVerify" }
    if ($gDryRun) { $makeEquiv += " DRY_RUN=1"; $scriptEquiv += " --dry-run"; $psEquiv += " -DryRun" }
    if ($gSerial) { $makeEquiv += " SERIAL=$gSerial" }
    $makeEquiv += " YES=1"
    $scriptEquiv += " --yes"
    $psEquiv += " -Yes"

    Write-Host ''
    Write-Host '==================== 本次计划 + 注意事项 ===================='
    Write-Host "产品: $gProduct"
    Write-Host "架构/板型/crate: $gArch / $gBoard / $gCrate"
    Write-Host '部署动作: 出厂部署 (factory-deploy): 校验制品 → 可选烧录固件 → 出厂擦除 → 推程序 → 推出厂集 → 盖上定制 → 推载荷表(带库的力矩车型) → 装自启 + 冷启动验收'
    Write-Host '执行流程: 普通部署会先做制品校验（-AutoSync 可自动同步）；确认后按原流程执行 factory-deploy.ps1'
    Write-Host "等价命令 (PowerShell): $psEquiv"
    Write-Host "等价命令 (make): $makeEquiv"
    Write-Host "等价命令 (脚本): $scriptEquiv"
    Write-Host "目标设备: $gDeviceStatus"
    if ($gSerial) {
        Write-Host "序列号 (SERIAL→ANDROID_SERIAL): $gSerial"
    } else {
        Write-Host '序列号 (SERIAL→ANDROID_SERIAL): 未指定（未检测到 adb 设备；确认执行时再连接 adb 设备）'
    }
    Write-Host '参数当前值与默认值:'
    if ($gCustom) { Write-Host "  - Custom: $gCustom（默认: 空=不盖定制；指定时用 custom\$gProduct\$gCustom\config\** 盖上出厂集）" } else { Write-Host "  - Custom: （空；出厂集已是默认定制 $gCustomDefault）（默认: 空=不盖定制；指定时用 custom\$gProduct\<定制>\config\** 盖上出厂集）" }
    if ($gBootSupported) {
        if ($gBoot) { Write-Host "  - Boot: $gBoot（默认: flash\$gBoard\boot-variants.toml 的 default=$gBootDefault；空=默认；仅 ARM32 有 boot-variants 的产品）" } else { Write-Host "  - Boot: （空，使用清单 default $gBootDefault）（默认: flash\$gBoard\boot-variants.toml 的 default=$gBootDefault；空=默认；仅 ARM32 有 boot-variants 的产品）" }
    } else {
        Write-Host '  - Boot: 不适用（仅 ARM32 有 boot-variants 的产品支持）'
    }
    Write-Host "  - FlashStrategy: $gStrategy（默认 auto：ARM32 默认 partition / ARM64 默认 update）"
    if ($gLoadChartsSupported) {
        if ($gLoadCharts) { Write-Host "  - LoadCharts: $gLoadCharts（默认: 库 default；空=库默认；逗号分隔代号；仅带载荷表库的力矩车型）" } else { Write-Host "  - LoadCharts: （空，使用库默认 $gLoadChartsDefault）（默认: 库 default；空=库默认；逗号分隔代号；仅带载荷表库的力矩车型）" }
    } else {
        Write-Host '  - LoadCharts: 不适用（仅 vehicles.tsv torque = 1 且带载荷表库的力矩车型）'
    }
    $sfLabel = if ($gSkipFlash) { 1 } else { 0 }
    $svLabel = if ($gSkipVerify) { 1 } else { 0 }
    $drLabel = if ($gDryRun) { 1 } else { 0 }
    Write-Host "  - SkipFlash: $sfLabel（默认 N/0=烧录固件；1=跳过烧录）"
    Write-Host "  - SkipVerify: $svLabel（默认 N/0=校验制品 sha256；1=跳过校验）"
    Write-Host "  - DryRun: $drLabel（默认 N/0=真实执行；1=只打印计划不改设备）"
    Write-Host '现场配置/标定: 出厂部署先出厂擦除再推出厂配置，现场配置/标定会被清空'
    if ($gLoadChartsSupported) {
        $lcNow = if ($gLoadCharts) { $gLoadCharts } else { "库默认 $gLoadChartsDefault" }
        Write-Host "  $gProduct 载荷表按 LOAD_CHARTS 选择（当前: $lcNow）；旧工况/载荷表会被擦除并替换为所选库表"
    }
    Write-Host ' 普通 make deploy 不会跳过 deploy/lib/sync.sh 的制品校验（除非显式 SKIP_SYNC=1 或 SKIP_VERIFY=1）'
    Write-Host '可选项（仅该产品支持的）:'
    Write-Host '  - Custom=<定制>（可选，须在该车型清单 customs 里；出厂集之后盖上 custom\<车型>\<定制>\config\**）'
    if ($gBootSupported) { Write-Host "  - Boot=<变体名>（仅 ARM32 有 boot-variants 的产品；可用: $gBootAvailable；默认 $gBootDefault）" }
    Write-Host '  - FlashStrategy=auto|partition|update（默认 auto：ARM32 默认 partition / ARM64 默认 update）'
    if ($gLoadChartsSupported) { Write-Host "  - LoadCharts=<k1,k2>（力矩车型且带载荷表库；可用: $gLoadChartsKeys；库默认: $gLoadChartsDefault）" }
    Write-Host '  - SkipFlash / SkipVerify / DryRun（开关，默认关）'
    Write-Host '  - Yes（非交互确认，等价 --yes / YES=1）'
    Write-Host '  - SERIAL=<序列号>（多台设备时指定；作为 ANDROID_SERIAL 传给 adb）'
    Write-Host '注意事项:'
    Write-Host '  - ⚠ 破坏性操作：出厂擦除会清除设备上全部产品部署/自启/生产数据（现场配置/标定会被清空），并可选烧录固件；确认后还需额外输入 YES 二次确认'
    Write-Host '  - 保护说明: -Yes / YES=1 仅用于确认，不绕过任何校验与保护'
    Write-Host '  - 保护说明: -Yes / YES=1 确认、多台设备 SERIAL=<序列号>、boot 变体 FIT 头/分区/md5+sha256 校验、力矩车型 LOAD_CHARTS 工况校验、定制须在该车型清单 customs 里、非默认定制缺 custom\<车型>\<定制> 目录在擦除设备前就失败、破坏性操作二次确认（设备身份台账 precheck/postcheck 由主仓 make 部署链负责，发布仓脚本未内置）'
    Write-Host '  - 保护说明: boot 变体 FIT 头/分区表/md5+sha256 校验（Boot 仅 ARM32 有 boot-variants 的产品支持；ARM64 无 boot-variants.toml，整包 update.img 校验 md5）'
    Write-Host '  - 保护说明: 力矩车型 LOAD_CHARTS 工况校验与库 sha256 校验（仅清单 torque = 1 且带载荷表库的车型生效；selected_key=第一项，缺省取库默认）'
    if ($gMultiDevice) {
        Write-Host "  - 多台设备必须用 SERIAL=<序列号> 指定目标设备（已选择 SERIAL=$gSerial）"
    } elseif ($gSerial) {
        Write-Host "  - 多台设备必须用 SERIAL=<序列号> 指定目标设备（当前单台自动采用 SERIAL=$gSerial）"
    } else {
        Write-Host '  - 多台设备必须用 SERIAL=<序列号> 指定目标设备'
    }
    if ($gDeviceStatus -eq '未检测到 adb 设备') {
        Write-Host '  - 未检测到 adb 设备：计划仍可生成，实际执行时会连接 adb 设备（请先连接设备或检查 adb）'
    }
    if ($gDryRun) { Write-Host '  - DRY_RUN=1 预演：不改设备；仅打印 factory-deploy.ps1 -DryRun 计划' }
    Write-Host '下一步:'
    Write-Host "  - 设备会重启并冷启动验收（脚本等待 pidof $gCrate；失败会报错）"
    Write-Host '  - 用 adb devices 确认设备在线；查看设备日志 /data/local/tmp/qt-rust-demo/startup.log'
    Write-Host "  - 预演可执行: .\deploy\factory-deploy.ps1 -Product $gProduct -DryRun"
    Write-Host "  - 再次部署可执行: .\deploy\factory-deploy.ps1 -Product $gProduct [参数]"
    Write-Host '=============================================================='

    $confirmAns = Read-GuideLine -Prompt '确认执行? [y/N]: '
    if ($confirmAns -notmatch '^(?i:y|yes)$') {
        Write-Host '已取消，未执行任何操作'
        exit 0
    }
    $yesAns = Read-GuideLine -Prompt '破坏性操作二次确认，请输入 YES: '
    if ($yesAns -notmatch '^(?i:yes)$') {
        Write-Host '已取消，未执行任何操作'
        exit 0
    }
    if ($gSerial) { $env:ANDROID_SERIAL = $gSerial }
    return @{
        Product       = $gProduct
        Custom        = $gCustom
        Boot          = $gBoot
        FlashStrategy = $gStrategy
        LoadCharts    = $gLoadCharts
        SkipFlash     = [bool]$gSkipFlash
        SkipVerify    = [bool]$gSkipVerify
        DryRun        = [bool]$gDryRun
        Yes           = $true
    }
}

if ($noArgInteractive -and -not $Product) {
    $guideResult = Show-InteractiveGuide
    $Product       = $guideResult.Product
    $Custom        = $guideResult.Custom
    $Boot          = $guideResult.Boot
    $FlashStrategy = $guideResult.FlashStrategy
    $LoadCharts    = $guideResult.LoadCharts
    $SkipFlash     = [bool]($guideResult.SkipFlash)
    $SkipVerify    = [bool]($guideResult.SkipVerify)
    $DryRun        = [bool]($guideResult.DryRun)
    $Yes           = [bool]($guideResult.Yes)
    if ($LoadCharts) { $loadChartsExplicit = $true }
}

$veh = $Vehicles[$Product]
$arch  = $veh.Arch
$board = $veh.Board
$crate = $veh.Crate
$prefix = $veh.Prefix
$script:LoadChartsDir = Join-Path $RepoRoot "products\$Product-$arch\load-charts"

$Dest = Join-Path $RepoRoot "products\$Product-$arch"
$Art  = Join-Path $Artifacts "products\$Product-$arch"
$DataDir = if ($arch -eq 'arm32') { '/var/lib/qt-rust-demo' } else { '/userdata/qt-rust-demo' }

# 出厂集与 custom 目录都在任何设备写操作之前检查: 缺了不白擦设备
if (-not (Test-Path -LiteralPath (Join-Path $Dest 'config') -PathType Container)) {
    throw "缺出厂集: $(Join-Path $Dest 'config')（发布仓需要 products\$Product-$arch\config\**，来自主仓出厂快照）"
}
$customDir  = ''
$customSkip = $false   # $true = 所选定制即出厂集默认定制, 快照没出目录, 没有要盖的文件
if ($Custom) {
    $customDir = Join-Path $RepoRoot "custom\$Product\$Custom"
    if (-not (Test-Path -LiteralPath $customDir -PathType Container)) {
        if ($Custom -eq $Vehicles[$Product].DefaultCustom) {
            $customSkip = $true
        } else {
            throw "缺少定制目录: $customDir（清单里有 '$Custom' 但主仓快照没出这个目录：与出厂集默认逐字节一致的定制不出目录，默认定制不带 -Custom 即可；否则是快照不全）"
        }
    }
}

function Write-Step([string]$msg) { Write-Host ""; Write-Host "== $msg ==" -ForegroundColor Yellow }
function Write-Ok([string]$msg)   { Write-Host "  OK $msg" -ForegroundColor Green }
function Write-Warn2([string]$msg){ Write-Host "  !! $msg" -ForegroundColor Yellow }

# 注意: 参数名不能用 $Args —— 那是 PowerShell 的自动变量, 同名会让外部命令收不到参数
# (upgrade_tool 只打印帮助并 exit 0, 脚本却当成"烧录完成"), 故一律叫 $ArgList。
# 原生命令的 stderr 在 $ErrorActionPreference=Stop 下会变成终止错误（adb 无设备时就是），
# 所以统一在这里临时切成 Continue，只按退出码判断成败。
function Invoke-Native {
    param([string]$Exe, [string[]]$ArgList)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @ArgList 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Output = @($out); Code = $code }
}

function Invoke-Cmd {
    param([string]$Exe, [string[]]$ArgList)
    Write-Host "  -> $Exe $($ArgList -join ' ')"
    if ($DryRun) { return '' }
    $r = Invoke-Native -Exe $Exe -ArgList $ArgList
    $r.Output | ForEach-Object { Write-Host "     $_" }
    if ($r.Code -ne 0) { throw "$Exe 失败 (exit $($r.Code))" }
    return ($r.Output -join "`n")
}

function Invoke-Adb {
    param([string[]]$ArgList, [switch]$AllowFail)
    if ($DryRun) { Write-Host "  [dry-run] adb $($ArgList -join ' ')" ; return '' }
    $r = Invoke-Native -Exe $script:AdbExe -ArgList $ArgList
    if ($r.Code -ne 0) {
        if ($AllowFail) { return ($r.Output -join "`n") }
        throw "adb $($ArgList -join ' ') 失败 (exit $($r.Code)): $($r.Output -join ' | ')"
    }
    return ($r.Output -join "`n")
}

# Windows 仓库里的 shell 脚本是 CRLF，直接 push 会让设备上的 "#!.../sh\r" 找不到解释器，
# 报 "cannot execute: required file not found"。这里统一转成 LF(UTF-8 无 BOM) 再推。
function Push-TextFile {
    param([string]$LocalPath, [string]$RemotePath)
    if ($DryRun) { Write-Host "  [dry-run] push(LF) $LocalPath -> $RemotePath"; return }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("push_" + [IO.Path]::GetFileName($LocalPath))
    $text = [IO.File]::ReadAllText($LocalPath) -replace "`r`n", "`n" -replace "`r", "`n"
    [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    try {
        Invoke-Adb @('push', $tmp, $RemotePath) | Out-Null
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ---- manifest.toml 取值（只支持 [section] 下的 key = "value"）----
function Get-TomlValue {
    param([string]$Path, [string]$Section, [string]$Key)
    if (-not (Test-Path -Path $Path)) { return '' }
    $cur = ''
    foreach ($line in Get-Content -Path $Path) {
        if ($line -match '^\s*\[([^\]]+)\]\s*$') { $cur = $Matches[1].Trim(); continue }
        if ($cur -ne $Section) { continue }
        if ($line -match ('^\s*' + [regex]::Escape($Key) + '\s*=\s*"(.*)"\s*$')) { return $Matches[1] }
        if ($line -match ('^\s*' + [regex]::Escape($Key) + "\s*=\s*'(.*)'\s*$")) { return $Matches[1] }
    }
    return ''
}

# ---- 解析 upgrade_tool.exe：缺失时自动解压随包的 zip ----
function Resolve-UpgradeTool {
    param([string]$Root, [switch]$DryRun)
    $toolDir = Join-Path $Root 'tools\windows'
    $exe = Join-Path $toolDir 'upgrade_tool.exe'
    if (Test-Path -Path $exe) { return $exe }
    $found = Get-ChildItem -Path $toolDir -Recurse -Filter 'upgrade_tool.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.FullName }
    $zip = Join-Path $toolDir 'upgrade_tool_v2.46.zip'
    if (-not (Test-Path -Path $zip)) {
        throw "缺少 tools\windows\upgrade_tool.exe（也没有 upgrade_tool_v2.46.zip 可自动解压）"
    }
    if ($DryRun) {
        Write-Host "  [dry-run] 解压 $zip -> $toolDir"
        return (Join-Path $toolDir 'upgrade_tool_v2.46_for_window\upgrade_tool.exe')
    }
    Write-Host "  -> 自动解压 $zip"
    Expand-Archive -Path $zip -DestinationPath $toolDir -Force
    $found = Get-ChildItem -Path $toolDir -Recurse -Filter 'upgrade_tool.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $found) { throw '解压后仍找不到 upgrade_tool.exe' }
    return $found.FullName
}

# ---- 解析 adb：优先用随包 tools\windows 里的 platform-tools，最后才回退 PATH ----
# 这样新机器没装 adb 也能直接跑：platform-tools.zip 缺失时才要求系统 PATH。
function Resolve-Adb {
    param([string]$Root, [switch]$DryRun)
    $toolDir = Join-Path $Root 'tools\windows'
    foreach ($rel in @('adb.exe', 'platform-tools\adb.exe')) {
        $p = Join-Path $toolDir $rel
        if (Test-Path -Path $p) { return $p }
    }
    $found = Get-ChildItem -Path $toolDir -Filter 'adb.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.FullName }

    $zip = Join-Path $toolDir 'platform-tools.zip'
    if (Test-Path -Path $zip) {
        if ($DryRun) {
            Write-Host "  [dry-run] 解压 $zip -> $toolDir"
            return (Join-Path $toolDir 'platform-tools\adb.exe')
        }
        Write-Host "  -> 自动解压 $zip"
        Expand-Archive -Path $zip -DestinationPath $toolDir -Force
        $found = Get-ChildItem -Path $toolDir -Filter 'adb.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $found) { throw '解压 platform-tools.zip 后仍找不到 adb.exe' }
        return $found.FullName
    }

    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "找不到 adb：把 platform-tools.zip 放到 tools\windows\ 下（会自动解压），或安装 platform-tools 并加入 PATH"
}

# ---- Rockchip USB 驱动：检测 rockusb.inf / android_winusb.inf，缺失时用 pnputil 静默预装 ----
# 驱动来自 tools\windows\DriverAssitant_v5.13.zip（Rockchip 官方签名包）。
# pnputil /add-driver 会把驱动放进 DriverStore；设备插入时会自动绑定，无需点 GUI。
function Ensure-RockchipDriver {
    param([string]$Root, [switch]$DryRun)

    $names = (Invoke-Native -Exe 'pnputil.exe' -ArgList @('/enum-drivers')).Output -join "`n"
    $needRock = $names -notmatch '(?i)rockusb\.inf'
    $needAdb  = $names -notmatch '(?i)android_winusb\.inf'
    if (-not $needRock -and -not $needAdb) { Write-Ok 'Rockchip USB 驱动已就绪'; return }

    $missing = @()
    if ($needRock) { $missing += 'rockusb.inf' }
    if ($needAdb)  { $missing += 'android_winusb.inf' }
    $msg = "缺少 Rockchip USB 驱动: $($missing -join ', ')"
    if ($DryRun) { Write-Host "  [dry-run] $msg -> 会解压 DriverAssitant_v5.13.zip 并用 pnputil 预装"; return }

    Write-Warn2 $msg
    $zip = Join-Path $Root 'tools\windows\DriverAssitant_v5.13.zip'
    if (-not (Test-Path -Path $zip)) {
        throw "缺少驱动包 $zip — 无法自动安装 $($missing -join ',')；请手动安装 Rockchip USB 驱动后重试"
    }

    $toolRoot = Join-Path $Root 'tools\windows'
    $dir = Join-Path $toolRoot 'DriverAssitant_v5.13'
    if (-not (Test-Path (Join-Path $dir 'DriverInstall.exe'))) {
        Write-Host "  -> 解压 $zip"
        Expand-Archive -Path $zip -DestinationPath $toolRoot -Force
    }

    $arch = if ([Environment]::Is64BitOperatingSystem) { 'x64' } else { 'x86' }
    $os = 'win10'
    $v = [Environment]::OSVersion.Version
    if ($v.Major -eq 6 -and $v.Minor -eq 1) { $os = 'win7' }
    elseif ($v.Major -eq 6 -and $v.Minor -eq 2) { $os = 'win8' }
    elseif ($v.Major -eq 6 -and $v.Minor -eq 3) { $os = 'win81' }

    $infs = @()
    if ($needRock) {
        $inf = Join-Path $dir "Driver\$arch\$os\rockusb.inf"
        if (-not (Test-Path -Path $inf)) { $inf = Join-Path $dir "Driver\$arch\win10\rockusb.inf" }
        $infs += $inf
    }
    if ($needAdb) { $infs += (Join-Path $dir 'ADBDriver\android_winusb.inf') }

    foreach ($inf in $infs) {
        if (-not (Test-Path -Path $inf)) { throw "驱动 INF 不存在: $inf" }
        Write-Host "  -> pnputil /add-driver `"$inf`" /install"
        $r = Invoke-Native -Exe 'pnputil.exe' -ArgList @('/add-driver', $inf, '/install')
        $r.Output | ForEach-Object { Write-Host "     $_" }
        if ($r.Code -ne 0) { Write-Warn2 "pnputil 返回 $($r.Code)（继续按结果校验）" }
    }

    $names = (Invoke-Native -Exe 'pnputil.exe' -ArgList @('/enum-drivers')).Output -join "`n"
    $still = @()
    if ($names -notmatch '(?i)rockusb\.inf')        { $still += 'rockusb.inf' }
    if ($names -notmatch '(?i)android_winusb\.inf') { $still += 'android_winusb.inf' }
    if ($still.Count -gt 0) {
        throw "驱动预装后仍缺失: $($still -join ', ') — 请手动运行 `"$dir\DriverInstall.exe`" 安装后重试"
    }
    # 让 Windows 重新匹配已连接的设备（maskrom/ADB），避免已插着却仍绑定旧驱动
    Invoke-Native -Exe 'pnputil.exe' -ArgList @('/scan-devices') | Out-Null
    Write-Ok 'Rockchip USB 驱动已就绪'
}

# ---- 自动等待 maskrom / loader 设备 ----
function Wait-Maskrom {
    param([string]$Tool, [int]$TimeoutSec = 180, [switch]$DryRun)
    if ($DryRun) { Write-Host '  [dry-run] 轮询 upgrade_tool LD 等待 maskrom/loader'; return $true }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $hinted = $false
    while ((Get-Date) -lt $deadline) {
        $r = Invoke-Native -Exe $Tool -ArgList @('LD')
        if (($r.Output -join "`n") -match '(?i)(maskrom|loader)') { return $true }
        if (-not $hinted) {
            Write-Host "  等待板子进入 maskrom/loader（自动检测，最多 $TimeoutSec s）…"
            Write-Host '  ARM32: 现在给板子断电重上电，或按住 maskrom 键再上电'
            $hinted = $true
        }
        Start-Sleep -Seconds 3
    }
    return $false
}

# ---- 自动等待 adb 设备上线 ----
function Wait-AdbDevice {
    param([int]$TimeoutSec = 180, [switch]$DryRun)
    if ($DryRun) { Write-Host '  [dry-run] 等待 adb device'; return $true }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $r = Invoke-Native -Exe $script:AdbExe -ArgList @('get-state')
        if (($r.Output -join "`n").Trim() -eq 'device') { return $true }
        Start-Sleep -Seconds 3
    }
    return $false
}

# ---- 调用 upgrade_tool 并校验它真的报成功 ----
function Invoke-Upgrade {
    param([string]$Tool, [string[]]$ArgList, [switch]$AllowFail)
    Write-Host "  -> $(Split-Path -Leaf $Tool) $($ArgList -join ' ')"
    if ($DryRun) { return }
    $r = Invoke-Native -Exe $Tool -ArgList $ArgList
    $out = $r.Output
    $code = $r.Code
    $out | ForEach-Object { Write-Host "     $_" }
    $tail = ($out -join ' ').Trim()
    if ($tail.Length -gt 400) { $tail = $tail.Substring($tail.Length - 400) }
    if ($code -ne 0) {
        if ($AllowFail) { Write-Warn2 "upgrade_tool $($ArgList[0]) 返回 $code（已忽略）"; return }
        throw "upgrade_tool $($ArgList[0]) 失败 (exit $code): $tail"
    }
    if (($out -join "`n") -notmatch '(?i)(ok|success|成功)') {
        if ($AllowFail) { Write-Warn2 "upgrade_tool $($ArgList[0]) 输出里没有 ok（已忽略）"; return }
        throw "upgrade_tool $($ArgList[0]) 没有报告成功: $tail"
    }
}

# ---- 按 image\md5sum.txt 校验分区镜像 ----
function Test-ImageMd5 {
    param([string]$Dir)
    $sums = Join-Path $Dir 'md5sum.txt'
    if (-not (Test-Path -Path $sums)) {
        Write-Warn2 "未找到 $sums，跳过分区镜像 md5 校验"
        return
    }
    foreach ($line in Get-Content -Path $sums) {
        if ($line -notmatch '\S' -or $line -match '^\s*#') { continue }
        $parts = $line -split '\s+', 2
        if ($parts.Count -lt 2) { continue }
        $want = $parts[0].ToLower()
        $name = $parts[1].Trim()
        $f = Join-Path $Dir $name
        if (-not (Test-Path -Path $f)) { throw "缺少分区镜像 $f" }
        $got = (Get-FileHash -Path $f -Algorithm MD5).Hash.ToLower()
        if ($got -ne $want) { throw "分区镜像 md5 不匹配: $name 期望 $want 实际 $got" }
    }
    Write-Ok '分区镜像 md5 校验通过'
}

# ---- 解析 parameter.txt 的分区 (name/size/offset) ----
function Get-ParameterPartitions {
    param([string]$Path)
    $list = @()
    if (-not (Test-Path -Path $Path)) { return $list }
    $cmdline = Get-Content -Path $Path | Where-Object { $_ -match '^CMDLINE:' } | Select-Object -First 1
    if (-not $cmdline) { return $list }
    foreach ($m in [regex]::Matches($cmdline, '([^@,\s:]+)@([^\(,\s]+)\(([A-Za-z0-9_]+)(?::[^)]*)?\)')) {
        $list += @{ Name = $m.Groups[3].Value; Size = $m.Groups[1].Value; Offset = $m.Groups[2].Value }
    }
    return $list
}

# ---- 校验 boot 变体 (存在 / md5sum.txt 登记 / md5 / 清单 md5+sha256) ----
function Test-BootVariant {
    param([string]$ImgDir, [string]$BoardDir, [string]$VariantFile, [string]$Name, [string]$File)
    $path = Join-Path $ImgDir $File
    if (-not (Test-Path -Path $path)) {
        $alt = Join-Path $BoardDir $File
        if (Test-Path -Path $alt) { $path = $alt }
        else { throw "boot 镜像不存在: $File；可用变体: $(Get-BootVariantsAvailable -Path $VariantFile)" }
    }
    $sumsFile = Join-Path $ImgDir 'md5sum.txt'
    if (-not (Test-Path -Path $sumsFile)) { $sumsFile = Join-Path $BoardDir 'md5sum.txt' }
    $want = ''
    if (Test-Path -Path $sumsFile) {
        foreach ($line in Get-Content -Path $sumsFile) {
            if ($line -notmatch '\S' -or $line -match '^\s*#') { continue }
            $parts = $line -split '\s+', 2
            if ($parts.Count -ge 2 -and $parts[1].Trim() -eq $File) { $want = $parts[0].ToLower(); break }
        }
    }
    if (-not $want) {
        throw "boot 镜像未在 md5sum.txt 登记: $File（拒绝烧录未登记镜像）；可用变体: $(Get-BootVariantsAvailable -Path $VariantFile)"
    }
    $got = (Get-FileHash -Path $path -Algorithm MD5).Hash.ToLower()
    if ($got -ne $want) { throw "boot 镜像 md5 不匹配: $File（实际 $got / 期望 $want）" }
    if ($Name) {
        $v = Get-BootVariant -Path $VariantFile -Name $Name
        if (-not $v) { throw "boot 变体清单缺少 [$Name]: $VariantFile" }
        $vm = if ($v.ContainsKey('md5')) { $v['md5'].ToLower() } else { '' }
        $vs = if ($v.ContainsKey('sha256')) { $v['sha256'].ToLower() } else { '' }
        if (-not $vm) { throw "boot 变体清单 [$Name] 缺少 md5 字段: $VariantFile" }
        if (-not $vs) { throw "boot 变体清单 [$Name] 缺少 sha256 字段: $VariantFile" }
        if ($got -ne $vm) { throw "boot 变体清单 md5 不符: $Name ($File) 实际 $got / 期望 $vm" }
        $gotSha = (Get-FileHash -Path $path -Algorithm SHA256).Hash.ToLower()
        if ($gotSha -ne $vs) { throw "boot 变体清单 sha256 不符: $Name ($File) 实际 $gotSha / 期望 $vs" }
    }
    return [pscustomobject]@{ Name = $Name; File = $File; Path = $path }
}

function Resolve-BootSelection {
    param([string]$ImgDir, [string]$BoardDir, [string]$VariantFile, [string]$ManifestBoot, [string]$BootSel)
    if ($BootSel) {
        if ($BootSel -match '[\\/]' -or $BootSel -match '\.\.') {
            throw "非法 -Boot '$BootSel': 只接受变体名或文件名（不接受路径、/、\、..）；可用变体: $(Get-BootVariantsAvailable -Path $VariantFile)"
        }
        if (Test-Path -Path $VariantFile) {
            $v = Get-BootVariant -Path $VariantFile -Name $BootSel
            if ($v) {
                return (Test-BootVariant -ImgDir $ImgDir -BoardDir $BoardDir -VariantFile $VariantFile -Name $BootSel -File $v['file'])
            }
            $name = Find-BootVariantByFile -Path $VariantFile -File $BootSel
            if ($name) {
                $v = Get-BootVariant -Path $VariantFile -Name $name
                return (Test-BootVariant -ImgDir $ImgDir -BoardDir $BoardDir -VariantFile $VariantFile -Name $name -File $v['file'])
            }
            throw "未知 boot 变体 '$BootSel'；可用变体: $(Get-BootVariantsAvailable -Path $VariantFile)"
        }
        return (Test-BootVariant -ImgDir $ImgDir -BoardDir $BoardDir -VariantFile $VariantFile -Name '' -File $BootSel)
    }
    if (Test-Path -Path $VariantFile) {
        $dn = Get-TomlTopValue -Path $VariantFile -Key 'default'
        if (-not $dn) { throw "boot 变体清单缺少 default: $VariantFile" }
        $v = Get-BootVariant -Path $VariantFile -Name $dn
        if (-not $v -or -not $v['file']) { throw "boot 变体清单 default='$dn' 缺少 file 字段: $VariantFile" }
        return (Test-BootVariant -ImgDir $ImgDir -BoardDir $BoardDir -VariantFile $VariantFile -Name $dn -File $v['file'])
    }
    foreach ($c in @($ManifestBoot, 'boot_emmc.img', 'boot.img', 'boot_nand.img')) {
        if (-not $c) { continue }
        if ((Test-Path (Join-Path $ImgDir $c)) -or (Test-Path (Join-Path $BoardDir $c))) {
            return (Test-BootVariant -ImgDir $ImgDir -BoardDir $BoardDir -VariantFile $VariantFile -Name '' -File $c)
        }
    }
    throw "未找到 boot 镜像（候选: $ManifestBoot boot_emmc.img boot.img boot_nand.img）"
}

# ---- 烧完回读 boot 分区并比 sha256 ----
function Readback-BootPartition {
    param([string]$Tool, [string]$ImgPath, [string]$StartSector, [int]$Sectors)
    Write-Host "  -> $(Split-Path -Leaf $Tool) RL $StartSector $Sectors <tmp> (boot 回读校验)"
    if ($DryRun) { return }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("rk-boot-" + [guid]::NewGuid().ToString('N'))
    try {
        $r = Invoke-Native -Exe $Tool -ArgList @('RL', $StartSector, "$Sectors", $tmp)
        $r.Output | ForEach-Object { Write-Host "     $_" }
        if ($r.Code -ne 0) { throw "boot 分区回读失败: upgrade_tool RL $StartSector $Sectors (exit $($r.Code))" }
        if (-not (Test-Path -Path $tmp)) { throw "boot 分区回读失败: RL 未生成回读文件" }
        $want = (Get-FileHash -Path $ImgPath -Algorithm SHA256).Hash.ToLower()
        $got  = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLower()
        if ($got -ne $want) {
            throw "boot 分区回读 sha256 不一致: 实际 $got / 期望 $want (RL $StartSector $Sectors, $(Split-Path -Leaf $ImgPath))"
        }
        Write-Ok "boot 分区回读校验通过: $(Split-Path -Leaf $ImgPath)"
    } finally {
        if (Test-Path -Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
    }
}

Write-Host "=================================================================="
Write-Host " 出厂部署: $Product ($arch / $board)"
Write-Host " 设备目录: $DeviceDir"
if ($DryRun) { Write-Host " *** DRY-RUN 模式，不改动任何东西 ***" }
Write-Host "=================================================================="

$LoadChartsTmp = ''
$LoadChartsKeys = @()
$LoadChartsSelectedKey = ''
try {

# ---- 载荷表工况选择与生成 (仅力矩车型且发布仓带载荷表库; 在任何设备写操作之前) ----
if ($veh.Torque -and (Test-LoadChartsVehicle $Product)) {
    $lcLib = Read-LoadChartManifest -LibDir $script:LoadChartsDir
    $LoadChartsKeys = @(Read-LoadChartSelection -Lib $lcLib -Raw $LoadCharts -Explicit:$loadChartsExplicit -Yes:$Yes)
    if ($LoadChartsKeys.Count -eq 0) { throw '载荷表选择为空' }
    $LoadChartsSelectedKey = $LoadChartsKeys[0]
    $LoadChartsTmp = Join-Path ([IO.Path]::GetTempPath()) ($Product + '-load-charts-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $LoadChartsTmp -Force)
    $lcGenerated = New-LoadChartTomlFiles -Lib $lcLib -Keys $LoadChartsKeys -OutDir $LoadChartsTmp -Product $Product
    Write-Host "载荷表工况: $($LoadChartsKeys -join ' ')"
    Write-Host "selected_key = `"$LoadChartsSelectedKey`""
    Write-Host "生成文件: $($lcGenerated.ChartsPath)"
    Write-Host "生成文件: $($lcGenerated.WorkingConditionPath)"
} elseif ($veh.Torque) {
    Write-Warn2 "车型 $Product 是力矩车型，但发布仓没有载荷表库 (products\$Product-$arch\load-charts)：不生成载荷表，须手工拷贝"
}

# ---- 前置：管理员 + 工具 ----
if (-not $DryRun) {
    $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw "需要管理员权限运行 (Rockchip 驱动与 upgrade_tool 都需要)" }
}

# adb 不再依赖系统 PATH：优先 tools\windows\adb.exe / platform-tools\adb.exe，
# 其次自动解压 tools\windows\platform-tools.zip，最后才回退 PATH。
$script:AdbExe = Resolve-Adb -Root $RepoRoot -DryRun:$DryRun
Write-Host "  adb: $script:AdbExe"

# Rockchip USB 驱动：缺 rockusb.inf（maskrom）或 android_winusb.inf（ADB）时自动 pnputil 预装
if ($SkipDriver) {
    Write-Warn2 '跳过驱动检查 (-SkipDriver)'
} else {
    Ensure-RockchipDriver -Root $RepoRoot -DryRun:$DryRun
}

# ---- 1 校验制品 ----
Write-Step '[1/9] 校验制品 (sha256)'
if ($SkipVerify) {
    Write-Warn2 '跳过校验 (-SkipVerify)'
} else {
    if (-not (Test-Path $Art)) {
        if ($AutoSync) {
            Write-Warn2 "缺少制品目录 $Art — 自动执行 deploy\lib\sync.ps1"
            if ($DryRun) {
                Write-Host '  [dry-run] powershell -File deploy\lib\sync.ps1'
            } else {
                & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $ScriptDir 'lib\sync.ps1')
                if ($LASTEXITCODE -ne 0) { throw 'sync.ps1 失败' }
            }
        } else {
            throw "缺少制品目录 $Art — 先跑 .\deploy\lib\sync.ps1（或加 -AutoSync 自动拉取）"
        }
    }
    $manifest = Join-Path $Artifacts 'MANIFEST.sha256'
    if (-not (Test-Path $manifest)) { throw "缺少制品清单 $manifest — 先跑 .\deploy\lib\sync.ps1" }
    $fail = 0
    Get-Content $manifest | Where-Object { $_ -match '\S' -and $_ -notmatch '^\s*#' } | ForEach-Object {
        $parts = $_ -split '  ', 2
        $want = $parts[0]; $rel = $parts[1]
        $local = Join-Path $Artifacts $rel
        if (-not (Test-Path $local)) { Write-Host "  缺失: $rel"; $script:fail = 1; return }
        $got = (Get-FileHash -Path $local -Algorithm SHA256).Hash.ToLower()
        if ($got -ne $want.ToLower()) { Write-Host "  不匹配: $rel"; $script:fail = 1 }
    }
    if ($fail -ne 0) { throw "制品校验失败 — 重新跑 sync" }
    Write-Ok '制品校验通过'
}

# ---- 2 选产品 + 板型 ----
Write-Step "[2/9] 产品 $Product / 板型 $board / 架构 $arch"
$fwManifest = Join-Path $RepoRoot "flash\$board\manifest.toml"
if (-not (Test-Path $fwManifest)) { throw "缺少固件清单 $fwManifest" }
Write-Ok "固件清单: flash\$board\manifest.toml"

# ---- 3 烧录（按 manifest strategy，全自动） ----
Write-Step '[3/9] 校验 md5 + 烧录固件'
if ($SkipFlash) {
    Write-Warn2 '跳过烧录 (-SkipFlash)'
} else {
    $tool = Resolve-UpgradeTool -Root $RepoRoot -DryRun:$DryRun
    Write-Ok "烧录工具: $tool"

    # 策略: auto -> manifest.toml [flash] strategy -> 按架构推断
    $strategy = $FlashStrategy
    if ($strategy -eq 'auto') {
        $strategy = Get-TomlValue -Path $fwManifest -Section 'flash' -Key 'strategy'
        if (-not $strategy) { $strategy = if ($arch -eq 'arm64') { 'update' } else { 'partition' } }
    }
    Write-Host "  烧录策略: $strategy"

    $imgSub = Get-TomlValue -Path $fwManifest -Section 'image' -Key 'dir'
    if (-not $imgSub) { $imgSub = 'image' }
    $imgDir = Join-Path $Artifacts "flash\$board\$imgSub"
    $loaderName = Get-TomlValue -Path $fwManifest -Section 'flash' -Key 'loader'
    if (-not $loaderName) { $loaderName = 'MiniLoaderAll.bin' }
    $loaderBin = Join-Path $imgDir $loaderName
    $boardDir = Join-Path $RepoRoot "flash\$board"
    $bootVariantsFile = Join-Path $boardDir 'boot-variants.toml'
    $manifestBoot = Get-TomlValue -Path $fwManifest -Section 'flash' -Key 'boot'

    # 缺省单一源头: 有 boot-variants.toml 时以清单 default 为准; manifest [flash].boot 不一致即停
    $defaultName = ''
    $defaultFile = ''
    if (Test-Path -Path $bootVariantsFile) {
        $defaultName = Get-TomlTopValue -Path $bootVariantsFile -Key 'default'
        if (-not $defaultName) { throw "boot 变体清单缺少 default: $bootVariantsFile" }
        $dv = Get-BootVariant -Path $bootVariantsFile -Name $defaultName
        if (-not $dv -or -not $dv['file']) { throw "boot 变体清单 default='$defaultName' 缺少 file 字段: $bootVariantsFile" }
        $defaultFile = $dv['file']
        if ($manifestBoot -and $manifestBoot -ne $defaultName -and $manifestBoot -ne $defaultFile) {
            throw "flash\$board\manifest.toml [flash].boot='$manifestBoot' 与 boot-variants.toml default='$defaultName' ($defaultFile) 不一致；请修改其中一处使其一致"
        }
    }

    if ($arch -eq 'arm64' -and $Boot) { throw "ARM64 板不支持 boot 变体 (-Boot '$Boot')" }

    $img = Join-Path $Artifacts "flash\$board\update.img"

    if ($strategy -eq 'partition') {
        $selectedBoot = Resolve-BootSelection -ImgDir $imgDir -BoardDir $boardDir -VariantFile $bootVariantsFile -ManifestBoot $manifestBoot -BootSel $Boot
        $bootLabel = if ($selectedBoot.Name) { $selectedBoot.Name } else { '(legacy)' }
        Write-Ok "boot 变体: $bootLabel -> $($selectedBoot.File)"
        if (-not $DryRun) { Test-ImageMd5 -Dir $imgDir }

        $paramFile = Join-Path $imgDir 'parameter.txt'
        if (-not (Test-Path -Path $paramFile)) { $paramFile = Join-Path $boardDir 'parameter.txt' }
        $paramParts = @(Get-ParameterPartitions -Path $paramFile)
        if ($paramParts.Count -eq 0) { throw "无法从 $paramFile 解析分区表，不能走 partition 策略" }
        $bootPart = $paramParts | Where-Object { $_.Name -eq 'boot' } | Select-Object -First 1
        if (-not $bootPart) { throw "parameter.txt 缺少 boot 分区: $paramFile" }

        $plan = @()
        foreach ($part in $paramParts) {
            $name = $part.Name
            $flag = if ($name -eq 'parameter') { '-p' } else { "-$name" }
            $file = if ($name -eq 'parameter') { 'parameter.txt' } elseif ($name -eq 'boot') { $selectedBoot.File } else { "$name.img" }
            $path = if ($name -eq 'boot') { $selectedBoot.Path } elseif ($name -eq 'parameter') { $paramFile } else { Join-Path $imgDir $file }
            if (-not (Test-Path -Path $path)) {
                $alt = Join-Path $boardDir $file
                if (Test-Path -Path $alt) { $path = $alt }
                else { throw "缺少分区镜像 $path — 先跑 .\deploy\lib\sync.ps1 --only flash" }
            }
            if ($part.Size -match '^0x[0-9A-Fa-f]+$') {
                $pbytes = [Convert]::ToInt64($part.Size.Substring(2), 16) * 512
                if ($pbytes -gt 0) {
                    $fsize = (Get-Item -Path $path).Length
                    if ($fsize -gt $pbytes) { throw "镜像过大: $file ($fsize 字节) > 分区 $name ($pbytes 字节)" }
                }
            }
            $plan += @{ Name = $name; Flag = $flag; File = $file; Path = $path }
        }
        $bootSecs = [int][math]::Ceiling((Get-Item -Path $selectedBoot.Path).Length / 512)

        if ($DryRun) {
            Write-Host "  -> 分区烧录计划 (parameter.txt: $paramFile)"
            Write-Host "     upgrade_tool db $loaderBin"
            foreach ($item in $plan) { Write-Host "     upgrade_tool di $($item.Flag) $($item.File)" }
            Write-Host "     upgrade_tool RL $($bootPart.Offset) $bootSecs <tmp>  # boot 回读校验 ($($selectedBoot.File))"
            Write-Host "     upgrade_tool rd"
        } else {
            if (-not (Test-Path -Path $loaderBin)) {
                $altLoader = Join-Path $boardDir $loaderName
                if (Test-Path -Path $altLoader) { $loaderBin = $altLoader }
                else { throw "缺少 $loaderBin — 先跑 .\deploy\lib\sync.ps1 --only flash" }
            }
            if (-not (Wait-Maskrom -Tool $tool -TimeoutSec $FlashWaitSec -DryRun:$DryRun)) {
                throw "等待 maskrom 超时（$FlashWaitSec s）— 给板子断电重上电/按住 maskrom 键后重试"
            }
            Invoke-Upgrade -Tool $tool -ArgList @('db', $loaderBin)
            try {
                foreach ($item in $plan) {
                    Invoke-Upgrade -Tool $tool -ArgList @('di', $item.Flag, $item.Path)
                }
            } catch {
                throw "分区烧录失败: $($_.Exception.Message)；不会自动回退整包 update.img，如确需整包请显式加 -FlashStrategy update（整包 update.img 装的是厂家原版 boot，不按变体清单）"
            }
            Readback-BootPartition -Tool $tool -ImgPath $selectedBoot.Path -StartSector $bootPart.Offset -Sectors $bootSecs
            Invoke-Upgrade -Tool $tool -ArgList @('rd') -AllowFail
        }
    } else {
        # 整包只允许缺省 boot 变体; 显式非缺省 -> 报错
        if ($Boot) {
            if ($Boot -match '[\\/]' -or $Boot -match '\.\.') {
                throw "非法 -Boot '$Boot': 只接受变体名或文件名（不接受路径、/、\、..）；可用变体: $(Get-BootVariantsAvailable -Path $bootVariantsFile)"
            }
            if (Test-Path -Path $bootVariantsFile) {
                $vn = $Boot
                if (-not (Get-BootVariant -Path $bootVariantsFile -Name $Boot)) {
                    $vn = Find-BootVariantByFile -Path $bootVariantsFile -File $Boot
                    if (-not $vn) { throw "未知 boot 变体 '$Boot'；可用变体: $(Get-BootVariantsAvailable -Path $bootVariantsFile)" }
                }
                if ($vn -ne $defaultName) {
                    throw "整包模式只允许缺省 boot 变体: -Boot '$Boot' 对应 '$vn'，default='$defaultName'；整包 update.img 装的是厂家原版 boot，不按变体清单；如需按变体清单烧录请用 -FlashStrategy partition"
                }
                $sel = Resolve-BootSelection -ImgDir $imgDir -BoardDir $boardDir -VariantFile $bootVariantsFile -ManifestBoot $manifestBoot -BootSel $Boot
                if ($sel.File -ne $defaultFile) {
                    throw "整包模式只允许缺省 boot 变体: -Boot '$Boot' 解析为 '$($sel.File)'，default='$defaultName' ($defaultFile)"
                }
            } else {
                $legacyDefault = if ($manifestBoot) { $manifestBoot } else { 'boot_emmc.img' }
                $legacyName = [IO.Path]::GetFileNameWithoutExtension($legacyDefault)
                if ($Boot -ne $legacyDefault -and $Boot -ne $legacyName) {
                    throw "整包模式只允许缺省 boot 变体: -Boot '$Boot'，缺省 '$legacyDefault'；整包 update.img 装的是厂家原版 boot，不按变体清单"
                }
            }
        }
        Write-Warn2 '整包 update.img 装的是厂家原版 boot，不按变体清单'

        if (-not (Test-Path -Path $img)) { throw "缺少固件 $img — 先跑 .\deploy\lib\sync.ps1 --only flash" }

        $md5Want = Get-TomlValue -Path $fwManifest -Section 'image' -Key 'md5'
        if ($md5Want) {
            $md5Got = (Get-FileHash -Path $img -Algorithm MD5).Hash.ToLower()
            if ($md5Got -ne $md5Want.ToLower()) { throw "md5 不匹配: 期望 $md5Want 实际 $md5Got" }
            Write-Ok 'md5 校验通过'
        }

        if ($arch -eq 'arm64') {
            Write-Host '  -> adb reboot loader'
            Invoke-Adb @('reboot', 'loader') -AllowFail | Out-Null
            Start-Sleep -Seconds 8
        }
        if (-not (Wait-Maskrom -Tool $tool -TimeoutSec $FlashWaitSec -DryRun:$DryRun)) {
            throw "等待 maskrom/loader 超时（$FlashWaitSec s）— 检查 USB/驱动，或手动让板子进入 maskrom"
        }
        if ($arch -eq 'arm32') {
            if (-not (Test-Path -Path $loaderBin)) { throw "缺少 $loaderBin — 先跑 .\deploy\lib\sync.ps1 --only flash" }
            Invoke-Upgrade -Tool $tool -ArgList @('db', $loaderBin)
        }
        Invoke-Upgrade -Tool $tool -ArgList @('uf', $img)
    }
    Write-Ok '烧录完成'
}

# ---- 4 出厂擦除 ----
Write-Step '[4/9] 出厂擦除 (purge-data)'
# 烧录后板子应已重启进系统; adb 里看不到设备 = 烧录没生效 (还停在 maskrom) 或 USB 掉了。
# 这一关必须在擦除/推送之前过, 否则后面几步会全部"假成功"。
if (-not $DryRun) {
    Write-Host "  等待系统起来 (adb device, 最多 $BootWaitSec s)…"
    if (-not (Wait-AdbDevice -TimeoutSec $BootWaitSec)) {
        throw "adb 看不到设备（等待 $BootWaitSec s 超时）— 板子可能仍停在 maskrom 或未重启: 断电重上电后加 -SkipFlash 重跑"
    }
}
Invoke-Adb @('shell', "killall $crate 2>/dev/null || true")
Invoke-Adb @('shell', "rm -rf $DeviceDir/config $DeviceDir/lib $DeviceDir/plugins $DeviceDir/qml_modules $DeviceDir/fonts")
Invoke-Adb @('shell', "rm -rf $DataDir")
Invoke-Adb @('shell', "mkdir -p $DeviceDir $DataDir")
Write-Ok '已清空设备部署目录与数据目录'

# ---- 5 推程序 ----
Write-Step '[5/9] 推程序 (运行时 + 可执行 + 最小 USB 包)'
$runtime = Join-Path $Art 'runtime'
if (-not (Test-Path $runtime)) { throw "缺少运行时 $runtime — 先跑 sync" }

Invoke-Adb @('shell', "mkdir -p $DeviceDir/lib $DeviceDir/plugins $DeviceDir/qml_modules $DeviceDir/fonts")
foreach ($d in 'lib', 'plugins', 'qml_modules', 'fonts') {
    $src = Join-Path $runtime $d
    if (Test-Path $src) { Invoke-Adb @('push', "$src\.", "$DeviceDir/$d/") }
}
Invoke-Adb @('push', (Join-Path $runtime $crate), "$DeviceDir/$crate")
Invoke-Adb @('shell', "chmod +x $DeviceDir/$crate")

$usbPkg = Join-Path $Art 'usb\upgrade.tar.gz'
if (Test-Path $usbPkg) {
    Invoke-Adb @('push', $usbPkg, "$DeviceDir/upgrade.tar.gz")
    Write-Ok '最小 USB 升级包已随包落地 (upgrade.tar.gz)'
}
Write-Ok '程序推送完成'

# ---- 6 推出厂集 ----
Write-Step "[6/9] 推出厂集 (products/$Product-$arch/config/**)"
$cfgRoot = Join-Path $Dest 'config'
$factoryCount = 0
Get-ChildItem -Path $cfgRoot -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($cfgRoot.Length + 1).Replace('\', '/')
    $dir = ($rel -split '/')[0..(($rel -split '/').Length - 2)] -join '/'
    if ($dir) { Invoke-Adb @('shell', "mkdir -p $DeviceDir/config/$dir") }
    Invoke-Adb @('shell', "rm -f $DeviceDir/config/$rel")
    Invoke-Adb @('push', $_.FullName, "$DeviceDir/config/$rel")
    $factoryCount++
}
if ($factoryCount -eq 0) { throw "出厂集为空: $cfgRoot" }
Write-Ok "出厂集推送完成 ($factoryCount 份)"

# ---- 7 盖上定制 ----
Write-Step "[7/9] 盖上定制 (custom/$Product/<定制>/config/**)"
if (-not $Custom) {
    Write-Warn2 "未指定 -Custom：不盖定制，保持出厂集默认 (清单 default_custom = $($Vehicles[$Product].DefaultCustom))"
} elseif ($customSkip) {
    Write-Ok "定制 '$Custom' 即出厂集默认 (清单 default_custom), 快照没出 custom\$Product\$Custom\, 没有要盖的文件"
} else {
    $ccfg = Join-Path $customDir 'config'
    if (Test-Path -LiteralPath $ccfg -PathType Container) {
        Get-ChildItem -Path $ccfg -Recurse -File | ForEach-Object {
            $rel = $_.FullName.Substring($ccfg.Length + 1).Replace('\', '/')
            $dir = ($rel -split '/')[0..(($rel -split '/').Length - 2)] -join '/'
            if ($dir) { Invoke-Adb @('shell', "mkdir -p $DeviceDir/config/$dir") }
            Invoke-Adb @('shell', "rm -f $DeviceDir/config/$rel")
            Invoke-Adb @('push', $_.FullName, "$DeviceDir/config/$rel")
        }
        Write-Ok "custom\$Product\$Custom\config 已盖上出厂集"
    } else {
        Write-Warn2 "custom\$Product\$Custom 里没有 config\, 设备上保持出厂集"
    }
}

# ---- 8 推载荷表 (带库的力矩车型所选工况生成的 TOML; 定制之后, 自启之前) ----
if ($LoadChartsTmp) {
    $lcPrefix = $prefix.TrimEnd('_')
    Write-Step "[8/9] 推载荷表 ($Product 所选工况 → 设备配置)"
    $lcChartsLocal = Join-Path $LoadChartsTmp "${lcPrefix}_load_charts.toml"
    $lcWcLocal = Join-Path $LoadChartsTmp "${lcPrefix}_working_condition.toml"
    $lcChartsRemote = "$DeviceDir/config/$Product/calibration/${lcPrefix}_load_charts.toml"
    $lcWcRemote = "$DeviceDir/config/$Product/${lcPrefix}_working_condition.toml"
    Write-Host "  所选工况: $($LoadChartsKeys -join ' ')"
    Write-Host "  selected_key = `"$LoadChartsSelectedKey`""
    Write-Host "  生成文件: $lcChartsLocal"
    Write-Host "  生成文件: $lcWcLocal"
    Write-Host '  推送计划:'
    Write-Host "    adb shell mkdir -p $DeviceDir/config/$Product/calibration"
    Write-Host "    adb shell rm -f $lcChartsRemote"
    Write-Host "    adb push $lcChartsLocal $lcChartsRemote"
    Write-Host "    adb shell mkdir -p $DeviceDir/config/$Product"
    Write-Host "    adb shell rm -f $lcWcRemote"
    Write-Host "    adb push $lcWcLocal $lcWcRemote"
    Invoke-Adb @('shell', "mkdir -p $DeviceDir/config/$Product/calibration")
    Invoke-Adb @('shell', "rm -f $lcChartsRemote")
    Invoke-Adb @('push', $lcChartsLocal, $lcChartsRemote)
    Invoke-Adb @('shell', "mkdir -p $DeviceDir/config/$Product")
    Invoke-Adb @('shell', "rm -f $lcWcRemote")
    Invoke-Adb @('push', $lcWcLocal, $lcWcRemote)
    Write-Ok "载荷表与工况选择已推送 (selected_key = $LoadChartsSelectedKey)"
}

# ---- 7 自启 + 验收 ----
Write-Step '[9/9] 装自启 + 冷启动验收'
if ($arch -eq 'arm32') {
    # 出厂固件的 pre_init/S10lv_demo 会先启动厂商 LVGL demo，
    # 它抢占 DRM master 和 CMA，导致 qt app 起得来但屏幕是 demo/黑屏。
    # 改名成 K10 前缀使其不再被 rcS 执行（与 arm64 关掉 S50launcher 同理）。
    Invoke-Adb @('shell', 'if [ -f /etc/init.d/pre_init/S10lv_demo ]; then mv /etc/init.d/pre_init/S10lv_demo /etc/init.d/pre_init/K10lv_demo; fi')
    Invoke-Adb @('shell', 'p=$(pidof lv_demo); [ -n "$p" ] && kill -9 $p; true')
    # 各车型共用一份开机脚本 (产品取自安装名 S10qt-app-<车型>), 设备上的安装名不变
    $initSrc = Join-Path $ScriptDir 'device\pre_init-S10qt-app'
    if (-not (Test-Path -LiteralPath $initSrc)) { throw "缺少 $initSrc" }
    Push-TextFile -LocalPath $initSrc -RemotePath "/etc/init.d/pre_init/S10qt-app-$Product"
    Invoke-Adb @('shell', "chmod +x /etc/init.d/pre_init/S10qt-app-$Product")
    $ec = Join-Path $ScriptDir 'device\S98ec200a'
    if (Test-Path $ec) {
        Push-TextFile -LocalPath $ec -RemotePath '/etc/init.d/S98ec200a'
        Invoke-Adb @('shell', 'chmod +x /etc/init.d/S98ec200a')
    }
} else {
    # 各车型共用一份启动脚本模板: 首行 shebang + 第 2 行 PRODUCT=<车型> + 其余原样 → 设备固定名 kiosk-launch.sh
    $launchTmpl = Join-Path $ScriptDir 'device\kiosk-launch-arm64.sh'
    if (-not (Test-Path -LiteralPath $launchTmpl)) { throw "缺少 $launchTmpl" }
    $launchLines = @(Get-Content -LiteralPath $launchTmpl -Encoding UTF8)
    if ($launchLines.Count -lt 2) { throw "启动脚本模板异常 (不足 2 行): $launchTmpl" }
    $launchTmp = Join-Path ([IO.Path]::GetTempPath()) ("kiosk-launch-$Product-" + [guid]::NewGuid().ToString('N') + '.sh')
    $launchBody = @($launchLines[0], "PRODUCT=$Product") + @($launchLines[1..($launchLines.Count - 1)])
    [IO.File]::WriteAllText($launchTmp, (($launchBody -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    Push-TextFile -LocalPath $launchTmp -RemotePath "$DeviceDir/kiosk-launch.sh"
    Remove-Item -LiteralPath $launchTmp -Force -ErrorAction SilentlyContinue
    Invoke-Adb @('shell', "chmod +x $DeviceDir/kiosk-launch.sh")
    Push-TextFile -LocalPath (Join-Path $ScriptDir 'device\S49weston') -RemotePath '/etc/init.d/S49weston'
    Invoke-Adb @('shell', 'chmod +x /etc/init.d/S49weston')
    Invoke-Adb @('shell', 'mv /etc/init.d/S50launcher /etc/init.d/K50launcher 2>/dev/null || true')
}
Invoke-Adb @('shell', 'sync')

if ($DryRun) {
    Write-Host ''
    Write-Host '  [dry-run] adb reboot && 等待首帧'
    if ($LoadChartsTmp -and (Test-Path -LiteralPath $LoadChartsTmp -PathType Container)) {
        Remove-Item -LiteralPath $LoadChartsTmp -Recurse -Force -ErrorAction SilentlyContinue
        $LoadChartsTmp = ''
    }
    exit 0
}

Write-Host '  重启设备并等待首帧…'
Invoke-Adb @('reboot') | Out-Null
Start-Sleep -Seconds 45
for ($i = 1; $i -le 12; $i++) {
    # $pid 是 PowerShell 的自动变量 (进程 ID, 只读), 不能拿来赋值
    $appPid = (Invoke-Adb @('shell', "pidof $crate") -AllowFail).Trim()
    if ($appPid) {
        Write-Ok "冷启动验收通过: $crate 已运行 (PID $appPid)"
        # 进程活着不代表画面归它：确认没有 lv_demo 抢屏，且 DRM master 是它
        $lv = (Invoke-Adb @('shell', 'pidof lv_demo') -AllowFail).Trim()
        if ($lv) { Write-Warn2 "lv_demo 仍在运行 (PID $lv)，屏幕可能被它占用" }
        $clients = Invoke-Adb @('shell', 'cat /sys/kernel/debug/dri/0/clients 2>/dev/null') -AllowFail
        if ($clients -match "(?m)^\s*$([regex]::Escape($crate))\s+\d+\s+\d+\s+y") {
            Write-Ok 'DRM master 已切到 app（画面由本程序接管）'
        } elseif ($clients) {
            Write-Warn2 "DRM master 不在 $crate 手上，屏幕可能仍是开机 logo：$($clients.Trim())"
        }
        Write-Host ''
        Write-Ok "=== 出厂部署完成: $Product ($arch) ==="
        if ($LoadChartsTmp -and (Test-Path -LiteralPath $LoadChartsTmp -PathType Container)) {
            Remove-Item -LiteralPath $LoadChartsTmp -Recurse -Force -ErrorAction SilentlyContinue
            $LoadChartsTmp = ''
        }
        exit 0
    }
    Start-Sleep -Seconds 10
}
throw "冷启动验收失败: 60s 内未见 $crate 进程 (查 $DeviceDir/startup.log)"
} finally {
    if ($LoadChartsTmp -and (Test-Path -LiteralPath $LoadChartsTmp -PathType Container)) {
        Remove-Item -LiteralPath $LoadChartsTmp -Recurse -Force -ErrorAction SilentlyContinue
        $LoadChartsTmp = ''
    }
}
