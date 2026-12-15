# Linux 一键配置 ZRAM、Swap 与 BBR 脚本

自动识别内存大小并进行最优配置，支持 ZRAM 压缩交换、磁盘 Swap 文件管理和 BBR 网络加速。

## 功能特性

- **自动模式** - 按 GB 整数档位一键配置，输出统一用 GB 显示；优先读取配置文件
- **自定义配置** - 手动输入大小，支持 `4G` 这样的 GB 写法，也支持纯数字 MB
- **BBR 加速** - 独立开启/关闭 BBR 拥塞控制，自动持久化并验证
- **配置外置** - 参数写入 `/etc/swap-zram.conf`，可手动编辑后重新运行生效
- **卸载回滚** - 卸载时自动恢复安装前的原始内核参数，并备份 `/etc/fstab`
- **实时状态** - `--status` 面板展示 ZRAM 压缩率、Swap 使用率、BBR 状态
- **预演模式** - `--dry-run` 只打印将执行的操作，不改动系统
- **非交互参数** - 支持 `--auto` / `--verify` / `--status` / `--uninstall` / `--bbr` / `--no-bbr` / `--dry-run`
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
1) 自动模式（使用推荐值/配置文件，一键配置）
2) 自定义配置（手动输入大小）
3) 验证配置（检查当前状态）
4) 删除卸载（清除 ZRAM/Swap 配置并恢复内核参数）
5) 开启 BBR 网络加速
6) 关闭 BBR 网络加速
7) 实时状态面板（压缩率/使用率/BBR）
```

直接回车默认使用自动模式；输入 1~7 之外的值会报错并退出，不会误触发系统配置。

### 命令行参数

```bash
sudo bash setup_swap_zram.sh --auto              # 自动模式，无需交互
sudo bash setup_swap_zram.sh --status            # 实时状态面板
sudo bash setup_swap_zram.sh --verify            # 仅检查当前状态
sudo bash setup_swap_zram.sh --auto --dry-run    # 预演：只打印不执行
sudo bash setup_swap_zram.sh --bbr               # 开启 BBR 网络加速
sudo bash setup_swap_zram.sh --no-bbr            # 关闭 BBR，恢复默认拥塞控制
sudo bash setup_swap_zram.sh --uninstall --yes   # 卸载且不询问确认
sudo bash setup_swap_zram.sh --help              # 查看帮助
```

### 自定义输入单位

自定义模式下输入纯数字按 **MB** 处理，也支持 `数字+G/g` 按 **GB** 处理，例如 `4G` 等于 `4096MB`；直接回车则使用推荐档位。尺寸上限为 1TB（1048576MB），非法或超限输入会直接报错退出。脚本提示与验证结果统一以 **GB** 显示，非整 GB 时保留一位小数。

## 配置外置与回滚

- 安装完成后生成 `/etc/swap-zram.conf`，内容示例：
  ```bash
  ZRAM_MB=2048
  SWAP_MB=4096
  SWAPPINESS=100
  PAGE_CLUSTER=0
  VFS_CACHE_PRESSURE=50
  ```
- 下次运行时自动读取该文件，**逐项覆盖**推荐值：可以只配置其中一项，未配置的项仍按内存档位推荐。直接编辑配置再运行 `--auto` 即可应用。
- 配置项会做严格校验，非数字或超范围的值会被忽略并给出警告；数值中的前导零按十进制处理（如 `0100` = 100MB，不会被当成八进制）。允许范围：

  | 配置项 | 允许范围 |
  |--------|----------|
  | `ZRAM_MB` / `SWAP_MB` | 1 ~ 1048576（MB，上限 1TB），防止误输入创建超大 Swap 文件 |
  | `SWAPPINESS` | 0 ~ 100 |
  | `PAGE_CLUSTER` | 0 ~ 31 |
  | `VFS_CACHE_PRESSURE` | 0 ~ 10000 |

- 首次安装前，脚本把 `vm.swappiness` / `vm.page-cluster` / `vm.vfs_cache_pressure` 的原始值备份到 `/etc/swap-zram.sysctl.bak`。
- 执行 `--uninstall` 时会从备份恢复这些原始值并清理备份文件，避免调优参数残留。若备份文件丢失，会给出提示并跳过恢复。

## 预演模式（--dry-run）

`--dry-run` 可与任意操作组合。所有写操作（创建 Swap 文件、写 systemd 服务、修改 sysctl、卸载删除、BBR 开关）都只打印 `[预演]` 提示而不真正执行，用于变更前确认行为。注意：状态类命令（`--status` / `--verify`）本身是只读的；`--bbr --dry-run` 在内核尚未提供 BBR 时仍会完整展示将执行的操作并给出警告，不会直接失败退出。

## 实时状态面板（--status）

展示内存概况、每个 ZRAM 设备的算法/大小/数据量/压缩后大小/压缩比（需 zramctl 支持 `--bytes`）、Swap 文件使用率、当前内核参数、BBR 状态、服务状态以及配置文件内容。

## BBR 网络加速

BBR 是独立的网络优化功能，不会随 ZRAM/Swap 配置自动开启，也不会被 `--uninstall` 关闭。按需单独执行：

```bash
sudo bash setup_swap_zram.sh --bbr      # 开启
sudo bash setup_swap_zram.sh --no-bbr   # 关闭
```

开启时脚本会执行与手工配置等价的操作：

- 检测内核是否提供 `bbr` 拥塞控制（不足时尝试 `modprobe tcp_bbr`）；
- 写入 `/etc/modules-load.d/tcp_bbr.conf`，确保重启后加载模块；
- 向 `/etc/sysctl.conf` **追加**以下两行（等价于 `echo ... >> /etc/sysctl.conf`）：
  ```bash
  echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
  echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
  ```
- 执行 `sysctl -p` 立即应用；
- 输出验证信息：`sysctl net.ipv4.tcp_available_congestion_control` 与 `lsmod | grep bbr`，并校验当前拥塞控制是否真的变为 `bbr`，失败时给出明确错误。

`/etc/sysctl.conf` 是系统文件，脚本**只追加本脚本的两行、绝不覆盖或整体删除**，改动前会备份为 `/etc/sysctl.conf.bak.<时间戳>`；重复执行 `--bbr` 会精确去重，不会累加重复行。

关闭时（`--no-bbr`）只从 `/etc/sysctl.conf` 移除这两行、删除模块加载配置，并把拥塞控制恢复为 `cubic`、队列规则恢复为 `fq_codel`；文件里的其他设置保持不变。旧版本生成的 `/etc/sysctl.d/99-bbr.conf` 也会被自动清理。

BBR 要求 Linux 4.9 及以上内核；`--status` / `--verify` 会显示当前 BBR 状态、可用拥塞控制列表与 `tcp_bbr` 模块加载情况，但未开启 BBR 不会导致验证失败。若 `lsmod` 不可用或 BBR 已内建进内核，脚本会回退读取 `/proc/modules` 并给出提示。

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
| 必需工具 | bash、systemctl、modprobe、free、dd、mkswap、swapon、swapoff、sysctl、mkdir、tr、sed |
| 可选工具 | zramctl（推荐；缺失或过旧时自动回退到 sysfs 方案；支持 `--bytes` 时状态面板显示压缩比）、lsmod（用于 BBR 模块验证，缺失时回退读取 `/proc/modules`） |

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
- **交换内核参数** - `vm.swappiness=100`, `vm.page-cluster=0`, `vm.vfs_cache_pressure=50`（值可在配置文件中覆盖）
- **配置文件** - `/etc/swap-zram.conf`（安装后生成，可手动编辑）
- **回滚备份** - `/etc/swap-zram.sysctl.bak`（保存安装前的原始内核参数）
- **BBR 配置** - 向 `/etc/sysctl.conf` 追加 `net.core.default_qdisc=fq` 与 `net.ipv4.tcp_congestion_control=bbr`，并执行 `sysctl -p`；模块加载配置 `/etc/modules-load.d/tcp_bbr.conf`

## 安全性说明

- 修改 `/etc/fstab` 前会自动备份为 `/etc/fstab.bak.<时间戳>`
- 使用字段精确匹配清理 fstab 条目，避免误删注释或其他设备的 swap 条目
- 创建 Swap 文件后会校验实际大小，并严格检查 `mkswap` / `swapon` 的执行结果
- 卸载时会同时停止已运行但未启用开机自启的 `zram-auto.service`
- 卸载时从 `/etc/swap-zram.sysctl.bak` 恢复原始内核参数，避免调优值残留
- 配置文件解析只接受数字值并校验范围，忽略注释与空白，避免注入与异常尺寸
- 生成的 `/usr/local/bin/zram-*.sh` 权限为 `700`，仅 root 可读写执行
- BBR 配置与 ZRAM/Swap 解耦：`--uninstall` 不会关闭 BBR，需用 `--no-bbr` 单独关闭
- 修改 `/etc/sysctl.conf` 前备份为 `/etc/sysctl.conf.bak.<时间戳>`；只追加/移除本脚本的两行参数，不覆盖系统原有配置
- `--dry-run` 下所有写操作均被拦截，可安全预演变更
