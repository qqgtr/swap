# Linux 一键配置 ZRAM、Swap 与 BBR 脚本

自动识别内存大小并进行最优配置，支持 ZRAM 压缩交换、磁盘 Swap 文件管理和 BBR 网络加速。

## 功能特性

- **自动模式** - 按 GB 整数档位一键配置，输出统一用 GB 显示
- **自定义配置** - 手动输入大小，支持 `4G` 这样的 GB 写法，也支持纯数字 MB
- **BBR 加速** - 独立开启/关闭 BBR 拥塞控制，自动持久化并验证
- **删除卸载** - 完全清除 ZRAM/Swap 配置，自动备份 `/etc/fstab`
- **验证配置** - 检查当前 ZRAM、Swap 与 BBR 状态
- **非交互参数** - 支持 `--auto` / `--verify` / `--uninstall` / `--bbr` / `--no-bbr`，便于自动化调用
- **兼容性回退** - 无 `zramctl` 或旧版 `zramctl` 时自动使用 sysfs 方案

## 使用方法

### 国内使用

**自动安装（一键）：**
```bash
curl -sSL https://gh-proxy.org/https://raw.githubusercontent.com/qqgtr/swap/main/setup_swap_zram.sh -o setup_swap_zram.sh && sudo bash setup_swap_zram.sh
```

### 海外使用

**自动安装（一键）：**
```bash
curl -sSL https://raw.githubusercontent.com/qqgtr/swap/main/setup_swap_zram.sh -o setup_swap_zram.sh && sudo bash setup_swap_zram.sh
```

### 交互菜单

不带参数运行时显示菜单：

```
1) 自动模式（使用推荐值，一键配置）
2) 自定义配置（手动输入大小）
3) 验证配置（检查当前状态）
4) 删除卸载（清除 ZRAM/Swap 配置）
5) 开启 BBR 网络加速
6) 关闭 BBR 网络加速
```

### 命令行参数

```bash
sudo bash setup_swap_zram.sh --auto              # 自动模式，无需交互
sudo bash setup_swap_zram.sh --verify            # 仅检查当前状态
sudo bash setup_swap_zram.sh --bbr               # 开启 BBR 网络加速
sudo bash setup_swap_zram.sh --no-bbr            # 关闭 BBR，恢复默认拥塞控制
sudo bash setup_swap_zram.sh --uninstall --yes   # 卸载且不询问确认
sudo bash setup_swap_zram.sh --help              # 查看帮助
```

### 自定义输入单位

自定义模式下输入纯数字按 **MB** 处理，也支持 `数字+G/g` 按 **GB** 处理，例如 `4G` 等于 `4096MB`；直接回车则使用推荐档位。脚本提示与验证结果统一以 **GB** 显示。

## BBR 网络加速

BBR 是独立的网络优化功能，不会随 ZRAM/Swap 配置自动开启，也不会被 `--uninstall` 关闭。按需单独执行：

```bash
sudo bash setup_swap_zram.sh --bbr      # 开启
sudo bash setup_swap_zram.sh --no-bbr   # 关闭
```

开启时脚本会：

- 检测内核是否提供 `bbr` 拥塞控制（不足时尝试 `modprobe tcp_bbr`）；
- 写入 `/etc/modules-load.d/tcp_bbr.conf`，确保重启后加载模块；
- 写入 `/etc/sysctl.d/99-bbr.conf`，设置 `net.core.default_qdisc=fq` 与 `net.ipv4.tcp_congestion_control=bbr`；
- 立即应用并验证，失败时给出明确错误。

关闭时删除上述两个配置文件，并把拥塞控制恢复为 `cubic`、队列规则恢复为 `fq_codel`。

BBR 要求 Linux 4.9 及以上内核；`--verify` 会显示当前 BBR 状态，但未开启 BBR 不会导致验证失败。

## 支持系统

### 支持的主流发行版

| 发行版 | 版本要求 | 状态 |
|---------|----------|------|
| Ubuntu | 18.04+ | ✅ |
| Debian | 10+ | ✅ |
| CentOS | 7+ | ✅ |
| Rocky Linux | 8+ | ✅ |
| AlmaLinux | 8+ | ✅ |
| Fedora | 30+ | ✅ |
| openSUSE | 15+ | ✅ |
| Arch Linux | 最新 | ✅ |
| RHEL | 7+ | ✅ |
| Oracle Linux | 7+ | ✅ |
| Alibaba Cloud Linux (Alinux) | 2+ | ✅ |
| Tencent Cloud Linux (TencentOS) | 3+ | ✅ |
| Amazon Linux | 2+ | ✅ |

### 不支持的环境

- Windows / macOS（非 Linux 系统）
- OpenVZ / LXC 容器（不支持加载内核模块）
- WSL 1（Windows Subsystem for Linux 第一代）
- 精简版系统（缺少 `systemd`、`zram` 模块）

## 系统要求

| 要求项 | 说明 |
|--------|------|
| 操作系统 | Linux（支持 Systemd） |
| 内核模块 | 支持 ZRAM 模块（主流发行版默认内置）；BBR 需 Linux 4.9+ 与 `tcp_bbr` |
| 权限 | root 或 sudo 权限 |
| 必需工具 | bash、systemctl、modprobe、free、dd、mkswap、swapon、swapoff、sysctl、mkdir、tr |
| 可选工具 | zramctl（推荐；缺失或过旧时自动回退到 sysfs 方案） |

## 配置策略

自动模式按 **GB 整数档位**向上取整（ZRAM 最小 1GB，Swap 最大 8GB）：

| 物理内存档位 | ZRAM | 磁盘 Swap | 举例 |
|-------------|------|-----------|------|
| < 2GB       | 内存一半，向上取整到整 GB（至少 1GB） | 内存 × 2，向上取整到整 GB | 1.5GB → ZRAM 1GB / Swap 3GB |
| 2GB~8GB     | 同上 | 等于内存，向上取整到整 GB | 3.5GB → ZRAM 2GB / Swap 4GB |
| > 8GB       | 同上 | 固定 8GB | 16GB → ZRAM 8GB / Swap 8GB |

## 配置内容

- **ZRAM** - 压缩内存交换，按 GB 整数档位配置，优先级 100（高）；优先使用 zstd，自动回退 lzo-rle / lzo / lz4
- **磁盘 Swap** - `/swapfile`，按 GB 整数档位配置，优先级 10（低）
- **Systemd 服务** - 开机自启 `zram-auto.service`
- **交换内核参数** - `vm.swappiness=100`, `vm.page-cluster=0`, `vm.vfs_cache_pressure=50`
- **BBR 配置** - `/etc/sysctl.d/99-bbr.conf` 与 `/etc/modules-load.d/tcp_bbr.conf`（独立开启时生成）

## 安全性说明

- 修改 `/etc/fstab` 前会自动备份为 `/etc/fstab.bak.<时间戳>`
- 使用字段精确匹配清理 fstab 条目，避免误删注释或其他设备的 swap 条目
- 创建 Swap 文件后会校验实际大小，并严格检查 `mkswap` / `swapon` 的执行结果
- 卸载时会同时停止已运行但未启用开机自启的 `zram-auto.service`
- 生成的 `/usr/local/bin/zram-*.sh` 权限为 `700`，仅 root 可读写执行
- BBR 配置与 ZRAM/Swap 解耦：`--uninstall` 不会关闭 BBR，需用 `--no-bbr` 单独关闭
