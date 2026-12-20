# K2 —— PHICOMM K2（PSG1218）padavan-ng 固件

给斐讯 K2 编 padavan-ng（Linux 3.4.x / MT7620A + MT7612E）的构建仓库，配置按 8MB flash + 64MB RAM 裁剪，刷完即中文界面、`192.168.123.1`、北京时间、定时重启、默认关闭硬件 NAT 并启用 zram。

## 硬件

| 项目 | 参数 |
| --- | --- |
| SoC | MT7620A 580MHz |
| 无线 | 2.4G MT7620 内置 2T2R 300M + 5G MT7612E 2T2R 867M |
| 内存 / 闪存 | 64MB DDR2 / 8MB SPI |
| 网口 | 1WAN + 4LAN 百兆（MT7620 内置交换机） |
| 分区 | Bootloader `0x0`+`0x30000`、Config `0x30000`+`0x10000`、Factory `0x40000`+`0x10000`、Firmware `0x50000` 起、Storage `0x7C0000`+`0x40000` |
| 固件上限 | `0x770000` = 7,798,784 字节 |
| 默认账号 | `admin` / `admin` |

`Factory` 分区存 WiFi 校准数据和 MAC，刷机前用 Breed 备份，别覆盖。

## 构建

```bash
# 准备上游（已 pin 到 c29b12da，改上游要同步补丁）
git clone https://github.com/nilabsent/padavan-ng.git
git -C padavan-ng checkout c29b12da69b1593a6e8cf65cd43767fc99bb6386

PADAVAN_DIR=$PWD/padavan-ng bash scripts/build-k2.sh
# 产物：out/K2-ng-<日期>.trx（只出裸 trx，不再附校验文件）
```

首次本地构建要自己编工具链（mipsel-linux-uclibc，约 20-40 分钟）；CI 上有 `actions/cache` 缓存，第二次起直接命中。

推送 `main` 或手动触发 `Build K2 (PSG1218) padavan-ng` 即可，跑完自动发 Release（tag `k2-YYYYMMDD-<run>`），资产只有 trx。

## 目录

```
bases/PSG1218/psg1218.config   固件功能开关（8MB 裁剪后的配置）
patches/0001-webui-chinese.patch   中文界面（CN.dict + 语言表 + www/Makefile）
patches/0002-defaults-cn.patch     默认 LAN 192.168.123.1、CST-8、阿里 NTP、默认中文
patches/0003-timed-reboot.patch    定时重启（WebUI 系统管理页 + cron）
patches/0004-hw-nat-off-zram-on.patch  默认关硬件 NAT（hw_nat_mode=2）+ 开 zram（zram_enable=1、内核 CONFIG_ZRAM=m）
scripts/build-k2.sh            唯一构建入口：板型 → 补丁 → 工具链 → 编译 → 收产物
```

## 已内置的默认值

- LAN `192.168.123.1`，DHCP 池 `192.168.123.100 - 192.168.123.156`
- 时区 `CST-8`，NTP `ntp.aliyun.com` / `ntp1.aliyun.com`
- 首选语言 `CN`，WebUI 中文
- 定时重启：系统管理 → 定时重启，`HH:MM` 每天一次，写 crontab（带 `#padavan_timed_reboot` 标记，重复保存不会堆条目）
- 硬件 NAT 默认关闭：`hw_nat_mode=2`，走 Linux 软件 NAT
- zram 默认启用：`zram_enable=1`（25% RAM），开机自动建 `/dev/zram0` 并 `swapon -p 32767`

## 端口映射

沿用上游 PSG1218 板型：WAN=4，LAN1=3、LAN2=2、LAN3=1、LAN4=0。如果刷完发现物理口顺序反了，改 `bases/PSG1218/` 下（或直接改上游板型）`kernel-3.4.x.config` 里的 `CONFIG_RAETH_ESW_PORT_WAN` / `LAN1..4`，重编即可。

## 功能取舍

带：IPv6、中文界面、Dropbear SSH、dnsmasq regex、厂商图标、zram（LZO 压缩交换）。
不带：HTTPS/Curl/OpenSSL 命令行、OpenVPN/AmneziaWG/WireGuard、Stubby/DoH/DNSCrypt、ipset、zapret、ZeroTier、tcpdump、xUPNPd —— 这些单件 0.3-2MB，8MB flash 塞不下。需要某个就打开对应 `CONFIG_FIRMWARE_INCLUDE_*`，同时关掉等价的体积项，注意 `scripts/build-k2.sh` 末尾会卡尺寸。

## 硬件 NAT 与 zram

- **`hw_nat_mode=2`（Disable (Slow)）**：关掉 MT7620 的硬件 NAT / FoE offload，改走 Linux 软件 NAT。K2 的 `mtk_esw` 硬 NAT 在长时间大流量下有死锁案例，表现是 LAN 全断、DHCP 与 WebUI 同时失联、只能断电重启。关掉后 CPU 占用略升，百兆口无感，稳定性优先。
- **`zram_enable=1`**：用户态由 `CONFIG_FIRMWARE_INCLUDE_ZRAM=y` 打开（本仓库模板已从注释状态改为启用，经 `cflags.mk` 注入 `-DSUPPORT_ZRAM`），`start_services_once()` 里 `start_zram()` 会 `module_smart_load("zram", "num_devices=1")`、按 `totalram/4` 给 `/dev/zram0` 设 disksize、`mkswap` 后 `swapon -p 32767`。内核侧需要 `CONFIG_ZSMALLOC=y` + `CONFIG_ZRAM=m`（`patches/0004` 补上，上游 PSG1218 内核配置原本没有 zram）。
- 想恢复厂商行为：WebUI「系统管理 → 系统设置」里把硬件加速调回 `Offload TCP/UDP for LAN/WLAN`、zram 设为禁用，或在 SSH 里 `nvram set hw_nat_mode=4 && nvram set zram_enable=0 && nvram commit && reboot`。
