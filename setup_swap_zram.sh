#!/bin/bash
# 严格模式：捕获未定义变量和管道错误，关键命令均显式检查返回值
set -uo pipefail

# ==========================================
# Linux 一键配置/卸载 ZRAM 与 Swap 脚本
# 自动识别内存大小并进行最优配置
# 支持交互菜单、自动模式与命令行参数
# ==========================================

SWAP_FILE="/swapfile"
SYSCTL_CONF="/etc/sysctl.d/99-zram-swap.conf"
ZRAM_SERVICE="/etc/systemd/system/zram-auto.service"
ZRAM_START="/usr/local/bin/zram-start.sh"
ZRAM_STOP="/usr/local/bin/zram-stop.sh"
ZRAM_STATE_FILE="/var/run/zram_dev_name"
FSTAB_BACKUP_PREFIX="/etc/fstab.bak."
BBR_SYSCTL_CONF="/etc/sysctl.d/99-bbr.conf"
BBR_MODULES_CONF="/etc/modules-load.d/tcp_bbr.conf"

# ==========================================
# 通用辅助函数
# ==========================================
info()  { printf '%s\n' "$*"; }
warn()  { printf '⚠️  %s\n' "$*" >&2; }
error() { printf '❌ %s\n' "$*" >&2; }
die()   { error "$*"; exit 1; }

require_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || die "缺少必要命令: ${cmd}，请先安装后再运行。"
    done
}

# 验证输入是否为正整数（防注入），并限制长度避免算术溢出
validate_positive_int() {
    local input="$1"
    local name="$2"
    if ! [[ "$input" =~ ^[0-9]+$ ]] || [ "$input" -le 0 ]; then
        die "${name}必须是正整数，当前值: '${input}'"
    fi
    if [ "${#input}" -gt 12 ]; then
        die "${name}数值过大，当前值: '${input}'"
    fi
}

# 解析用户输入的尺寸：纯数字按 MB，数字+G/g 按 GB 换算为 MB
# 结果写入全局变量 PARSED_SIZE_MB（不要放在命令替换中调用，否则 die 只会退出子 shell）
parse_size_mb() {
    local raw="$1"
    local name="$2"
    local num mb
    if [[ "$raw" =~ ^([0-9]+)[Gg]$ ]]; then
        num="${BASH_REMATCH[1]}"
        if [ "${#num}" -gt 9 ]; then
            die "${name}数值过大，当前值: '${raw}'"
        fi
        mb=$((num * 1024))
    elif [[ "$raw" =~ ^[0-9]+$ ]]; then
        mb=$raw
    else
        die "${name}格式错误，请输入数字（MB）或数字+G（GB），当前值: '${raw}'"
    fi
    validate_positive_int "$mb" "$name"
    PARSED_SIZE_MB=$mb
}

# 把 MB 向上取整到整 GB，并返回 MB（最小 1GB）
round_up_gb_mb() {
    local mb="$1"
    local gb=$(((mb + 1023) / 1024))
    [ "$gb" -lt 1 ] && gb=1
    printf '%s' $((gb * 1024))
}

# MB 转 GB 显示字符串（输入应为 1024 的整数倍）
mb_to_gb_str() {
    local mb="$1"
    printf '%s' $((mb / 1024))
}

# MB 转 GB 显示（保留一位小数，适用于任意 MB 值）
mb_to_gb_display() {
    local mb="$1"
    awk -v m="$mb" 'BEGIN { printf "%.1f", m/1024 }'
}

usage() {
    cat <<'EOF'
用法: bash setup_swap_zram.sh [选项]

不带参数运行时显示交互菜单。

选项:
  --auto        自动模式，按推荐值一键配置
  --verify      检查当前 ZRAM 与 Swap 状态
  --uninstall   卸载所有 ZRAM 与 Swap 配置
  --bbr         开启 BBR 网络加速
  --no-bbr      关闭 BBR，恢复默认拥塞控制
  -y, --yes     与 --uninstall 配合使用，跳过确认提示
  -h, --help    显示本帮助

示例:
  sudo bash setup_swap_zram.sh --auto
  sudo bash setup_swap_zram.sh --verify
  sudo bash setup_swap_zram.sh --bbr
  sudo bash setup_swap_zram.sh --no-bbr
  sudo bash setup_swap_zram.sh --uninstall --yes
EOF
}

# 备份 fstab，便于误操作后回滚
backup_fstab() {
    local backup="${FSTAB_BACKUP_PREFIX}$(date +%Y%m%d%H%M%S)"
    if cp -a /etc/fstab "$backup" 2>/dev/null; then
        info "🛡️  已备份 /etc/fstab -> ${backup}"
    else
        warn "无法备份 /etc/fstab，请自行确认配置正确。"
    fi
}

# 确保文件以换行结尾，避免追加时粘到上一行
ensure_trailing_newline() {
    local target="$1"
    if [ -s "$target" ] && [ "$(tail -c 1 "$target" | wc -l)" -eq 0 ]; then
        printf '\n' >> "$target"
    fi
}

# 安全删除 fstab 中指定设备的 swap 条目
# 使用字段精确匹配，不受路径中正则字符影响，也能处理行首空白
safe_fstab_remove() {
    local swap_path="$1"
    local fstab_file="$2"
    local tmp_file="${fstab_file}.tmp.$$"
    awk -v path="$swap_path" '$1 == path && $3 == "swap" { next } { print }' \
        "$fstab_file" > "$tmp_file" || die "处理 ${fstab_file} 失败。"
    # 保留原文件权限与 inode，避免直接 mv 改变属性
    cat "$tmp_file" > "$fstab_file" || die "写回 ${fstab_file} 失败。"
    rm -f "$tmp_file"
}

# 安全更新 fstab 条目：先移除旧条目，再追加新条目
safe_fstab_update() {
    local swap_path="$1"
    local new_entry="$2"
    local fstab_file="$3"
    if awk -v path="$swap_path" '$1 == path && $3 == "swap" { found=1 } END { exit !found }' "$fstab_file"; then
        safe_fstab_remove "$swap_path" "$fstab_file"
    fi
    ensure_trailing_newline "$fstab_file"
    printf '%s\n' "$new_entry" >> "$fstab_file" || die "写入 ${fstab_file} 失败。"
}

# 读取物理内存（MB）
detect_memory_mb() {
    local mem
    mem=$(free -m | awk '/^Mem:/{print $2; exit}')
    if ! [[ "$mem" =~ ^[0-9]+$ ]] || [ "$mem" -le 0 ]; then
        die "无法获取物理内存大小。"
    fi
    printf '%s' "$mem"
}

# 按内存大小给出推荐值（GB 整数档位）
recommend_sizes() {
    TOTAL_MEM_MB=$(detect_memory_mb)
    local mem_gb=$(((TOTAL_MEM_MB + 1023) / 1024))
    info "✅ 检测到物理内存: ${TOTAL_MEM_MB} MB（约 ${mem_gb} GB）"

    # ZRAM = 内存一半，向上取整到整 GB
    DEFAULT_ZRAM_MB=$(round_up_gb_mb $((TOTAL_MEM_MB / 2)))

    # Swap 按档位：小于 2GB 用内存×2；2~8GB 等于内存；大于 8GB 封顶 8GB
    local raw_swap_mb
    if [ "$TOTAL_MEM_MB" -lt 2048 ]; then
        raw_swap_mb=$((TOTAL_MEM_MB * 2))
    elif [ "$TOTAL_MEM_MB" -lt 8192 ]; then
        raw_swap_mb=$TOTAL_MEM_MB
    else
        raw_swap_mb=8192
    fi
    DEFAULT_SWAP_MB=$(round_up_gb_mb "$raw_swap_mb")
    if [ "$DEFAULT_SWAP_MB" -gt 8192 ]; then
        DEFAULT_SWAP_MB=8192
    fi
}

# 从 /proc/swaps 中列出 ZRAM 交换设备
# 返回 0 表示至少有一个 ZRAM 设备正在作为 swap 使用
zram_swap_summary() {
    local found=0
    local dev type size used prio size_gb used_gb algo
    while read -r dev type size used prio; do
        case "$dev" in
            /dev/zram*)
                found=1
                size_gb=$(awk -v s="$size" 'BEGIN { printf "%.1f", s/1024/1024 }')
                used_gb=$(awk -v u="$used" 'BEGIN { printf "%.1f", u/1024/1024 }')
                algo=""
                if $ZRAMCTL_AVAILABLE; then
                    algo=$(zramctl --noheadings -o NAME,ALGORITHM 2>/dev/null \
                        | awk -v d="${dev#/dev/}" '$1 == d { print $2; exit }')
                fi
                if [ -n "$algo" ]; then
                    info "  ✅ ${dev} - ${size_gb} GB (已用: ${used_gb} GB, 算法: ${algo})"
                else
                    info "  ✅ ${dev} - ${size_gb} GB (已用: ${used_gb} GB)"
                fi
                ;;
        esac
    done < <(tail -n +2 /proc/swaps 2>/dev/null)
    [ "$found" -eq 1 ]
}

# ==========================================
# BBR 网络加速（独立于 ZRAM/Swap 配置）
# ==========================================
bbr_available() {
    local list
    list=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null \
        || cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)
    if printf '%s' "$list" | tr ' ' '\n' | grep -qx bbr; then
        return 0
    fi
    # 尝试加载 tcp_bbr 模块后再检测
    modprobe tcp_bbr 2>/dev/null || true
    list=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null \
        || cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)
    printf '%s' "$list" | tr ' ' '\n' | grep -qx bbr
}

enable_bbr() {
    info ""
    info "=========================================="
    info "  开启 BBR 网络加速"
    info "=========================================="

    if ! bbr_available; then
        die "当前内核不支持 BBR（需 Linux 4.9+ 且包含 tcp_bbr 模块）。"
    fi

    mkdir -p /etc/modules-load.d || die "创建 /etc/modules-load.d 失败。"
    printf 'tcp_bbr\n' > "$BBR_MODULES_CONF" || die "写入 ${BBR_MODULES_CONF} 失败。"

    cat > "$BBR_SYSCTL_CONF" <<EOF
# 开启 BBR 拥塞控制（由 setup_swap_zram.sh 生成）
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF

    modprobe tcp_bbr 2>/dev/null || true
    if ! sysctl -p "$BBR_SYSCTL_CONF" >/dev/null 2>&1; then
        warn "应用 BBR sysctl 参数失败，请检查 ${BBR_SYSCTL_CONF}。"
    fi

    local current qdisc
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || true)
    if [ "$current" = "bbr" ]; then
        info "✅ BBR 已开启并生效（拥塞控制: ${current}, 队列: ${qdisc}）。"
        info "💡 配置已持久化到 ${BBR_SYSCTL_CONF} 和 ${BBR_MODULES_CONF}。"
    else
        die "BBR 开启失败，当前拥塞控制为 '${current}'。请检查内核与权限。"
    fi
    exit 0
}

disable_bbr() {
    info ""
    info "=========================================="
    info "  关闭 BBR 网络加速"
    info "=========================================="

    rm -f "$BBR_SYSCTL_CONF" "$BBR_MODULES_CONF"
    sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || warn "恢复拥塞控制失败，请手动检查。"
    sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1 || warn "恢复队列规则失败，请手动检查。"
    sysctl --system >/dev/null 2>&1 || true

    local current qdisc
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || true)
    if [ "$current" != "bbr" ]; then
        info "✅ BBR 已关闭（拥塞控制: ${current}, 队列: ${qdisc}）。"
    else
        warn "BBR 仍显示为当前拥塞控制，可能需要重启网络或系统。"
    fi
    exit 0
}

bbr_status_line() {
    local current qdisc
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "未知")
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "未知")
    if [ "$current" = "bbr" ]; then
        info "  ✅ BBR 已启用 (拥塞控制: ${current}, 队列: ${qdisc})"
    else
        info "  ℹ️  BBR 未启用 (拥塞控制: ${current}, 队列: ${qdisc})"
    fi
}

# ==========================================
# 命令行参数解析
# ==========================================
ACTION=""
ASSUME_YES=false
while [ "$#" -gt 0 ]; do
    case "$1" in
        --auto)      ACTION=1 ;;
        --verify)    ACTION=3 ;;
        --uninstall) ACTION=4 ;;
        --bbr)       ACTION=5 ;;
        --no-bbr)    ACTION=6 ;;
        -y|--yes)    ASSUME_YES=true ;;
        -h|--help)   usage; exit 0 ;;
        *)
            error "未知参数: $1"
            usage >&2
            exit 1
            ;;
    esac
    shift
done

# ==========================================
# 运行环境预检
# ==========================================
require_cmd awk grep tail wc dd mkswap swapon swapoff sysctl systemctl modprobe free chmod cat date cp stat mkdir tr

if [ "$EUID" -ne 0 ]; then
    die "请使用 root 用户或 sudo 运行此脚本。"
fi

if [ ! -d /run/systemd/system ]; then
    die "未检测到 Systemd，此脚本仅支持 Systemd 系统。不支持 OpenVZ/LXC 容器、SysVinit 或 Upstart。"
fi

# 判断内核是否支持 ZRAM：模块已加载 / 设备节点存在 / modprobe 可加载
ZRAM_SUPPORTED=false
if grep -qw zram /proc/modules 2>/dev/null; then
    ZRAM_SUPPORTED=true
elif [ -e /dev/zram0 ] || [ -d /sys/block/zram0 ]; then
    ZRAM_SUPPORTED=true
elif modprobe --dry-run zram >/dev/null 2>&1; then
    ZRAM_SUPPORTED=true
fi
if ! $ZRAM_SUPPORTED; then
    die "内核不支持 zram 模块，或当前环境不允许加载。"
fi

# zramctl 可选，但需确认支持 --find，否则走 sysfs 备用方案
ZRAMCTL_AVAILABLE=false
ZRAMCTL_FIND=false
if command -v zramctl >/dev/null 2>&1; then
    ZRAMCTL_AVAILABLE=true
    ZRAM_HELP=$(zramctl --help 2>&1 || true)
    if printf '%s\n' "$ZRAM_HELP" | grep -q -- '--find'; then
        ZRAMCTL_FIND=true
    fi
fi
if $ZRAMCTL_AVAILABLE && ! $ZRAMCTL_FIND; then
    warn "当前 zramctl 不支持 --find，将使用 sysfs 备用方案。"
fi

# 检测 dd 是否支持 status=progress
if dd if=/dev/zero of=/dev/null bs=1M count=0 status=progress >/dev/null 2>&1; then
    DD_PROGRESS=true
else
    DD_PROGRESS=false
fi

# ==========================================
# 卸载函数
# ==========================================
uninstall() {
    info ""
    info "=========================================="
    info "  开始卸载 ZRAM 和 Swap 配置"
    info "=========================================="

    # 1. 停止并禁用 ZRAM 服务（无论是否 enabled，先尝试 stop）
    info "⏳ 停止并禁用 zram-auto.service..."
    systemctl stop zram-auto.service 2>/dev/null || true
    systemctl disable zram-auto.service 2>/dev/null || true

    # 2. 关闭所有 ZRAM 交换设备
    info "⏳ 关闭 ZRAM 设备..."
    if $ZRAMCTL_AVAILABLE; then
        local dev
        for dev in $(zramctl --noheadings -o NAME 2>/dev/null); do
            swapoff "/dev/${dev}" 2>/dev/null || true
            zramctl --reset "/dev/${dev}" 2>/dev/null || true
        done
    fi
    # 兼容 sysfs 设备与未安装 zramctl 的情况
    while read -r dev type size used prio; do
        case "$dev" in
            /dev/zram*)
                swapoff "$dev" 2>/dev/null || true
                local devname
                devname=$(basename "$dev")
                echo 1 > "/sys/block/${devname}/reset" 2>/dev/null || true
                ;;
        esac
    done < <(tail -n +2 /proc/swaps 2>/dev/null)

    # 3. 删除 Systemd 服务与辅助脚本
    if [ -f "$ZRAM_SERVICE" ]; then
        info "🗑️ 删除 ${ZRAM_SERVICE}..."
        rm -f "$ZRAM_SERVICE"
    fi
    if [ -f "$ZRAM_START" ]; then
        info "🗑️ 删除 ${ZRAM_START}..."
        rm -f "$ZRAM_START"
    fi
    if [ -f "$ZRAM_STOP" ]; then
        info "🗑️ 删除 ${ZRAM_STOP}..."
        rm -f "$ZRAM_STOP"
    fi

    # 4. 清理运行时记录（兼容新旧路径）
    rm -f "$ZRAM_STATE_FILE" /run/zram_dev_name 2>/dev/null || true

    # 5. 关闭并删除磁盘 Swap 文件
    if grep -qF "$SWAP_FILE" /proc/swaps 2>/dev/null; then
        info "⏳ 关闭磁盘 Swap..."
        swapoff "$SWAP_FILE" 2>/dev/null || warn "关闭 ${SWAP_FILE} 失败，请检查是否被占用。"
    fi
    if [ -f "$SWAP_FILE" ]; then
        info "🗑️ 删除 ${SWAP_FILE}..."
        rm -f "$SWAP_FILE"
    fi

    # 6. 从 fstab 移除条目（先备份）
    if awk -v path="$SWAP_FILE" '$1 == path && $3 == "swap" { found=1 } END { exit !found }' /etc/fstab 2>/dev/null; then
        info "🗑️ 从 /etc/fstab 移除 Swap 条目..."
        backup_fstab
        safe_fstab_remove "$SWAP_FILE" /etc/fstab
    fi

    # 7. 删除 sysctl 配置
    if [ -f "$SYSCTL_CONF" ]; then
        info "🗑️ 删除 ${SYSCTL_CONF}..."
        rm -f "$SYSCTL_CONF"
    fi

    systemctl daemon-reload 2>/dev/null || true

    info ""
    info "=========================================="
    info "✅ 卸载完成！所有 ZRAM 和 Swap 配置已移除。"
    info "=========================================="
    info "💡 提示: 如需立即恢复默认内核参数，可执行: sysctl --system"
    info ""
    swapon --show 2>/dev/null || info "当前无已启用的 Swap。"
    info ""
    exit 0
}

# ==========================================
# 验证函数
# ==========================================
verify() {
    local PASS=0 FAIL=0
    info ""
    info "=========================================="
    info "  验证 ZRAM 和 Swap 配置状态"
    info "=========================================="

    # 1. 磁盘 Swap 文件
    info ""
    info "▶ 磁盘 Swap 文件"
    if grep -qF "$SWAP_FILE" /proc/swaps 2>/dev/null; then
        local swap_info swap_size
        swap_info=$(grep -F "$SWAP_FILE" /proc/swaps 2>/dev/null)
        swap_size=$(printf '%s\n' "$swap_info" | awk '{printf "%.1f", $3/1024/1024}')
        info "  ✅ 已启用 - 大小: ${swap_size} GB"
        PASS=$((PASS + 1))
    else
        info "  ❌ 未启用或不存在"
        FAIL=$((FAIL + 1))
    fi

    # 2. ZRAM
    info ""
    info "▶ ZRAM 压缩交换"
    if zram_swap_summary; then
        PASS=$((PASS + 1))
    else
        info "  ❌ 未配置 ZRAM 交换设备"
        FAIL=$((FAIL + 1))
    fi

    # 3. Systemd 服务
    info ""
    info "▶ ZRAM 开机自启服务"
    if systemctl is-enabled zram-auto.service >/dev/null 2>&1; then
        info "  ✅ zram-auto.service 已启用"
        PASS=$((PASS + 1))
    else
        info "  ❌ zram-auto.service 未启用"
        FAIL=$((FAIL + 1))
    fi
    if systemctl is-active zram-auto.service >/dev/null 2>&1; then
        info "  ✅ zram-auto.service 当前运行中"
        PASS=$((PASS + 1))
    else
        info "  ❌ zram-auto.service 当前未运行"
        FAIL=$((FAIL + 1))
    fi

    # 4. sysctl 参数
    info ""
    info "▶ 内核交换参数"
    local param key expected current total=0 ok=0
    for param in "vm.swappiness=100" "vm.page-cluster=0" "vm.vfs_cache_pressure=50"; do
        key="${param%%=*}"
        expected="${param#*=}"
        current=$(sysctl -n "$key" 2>/dev/null || true)
        total=$((total + 1))
        if [ "$current" = "$expected" ]; then
            info "  ✅ ${key} = ${current}"
            ok=$((ok + 1))
        else
            info "  ⚠️  ${key} = ${current:-未知} (期望值: ${expected})"
        fi
    done
    if [ "$ok" -eq "$total" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
    fi

    # 5. BBR 状态（仅展示，不计入通过/失败）
    info ""
    info "▶ BBR 网络加速"
    bbr_status_line

    # 6. Swap 总览
    info ""
    info "▶ Swap 总览"
    local total_swap used_swap
    total_swap=$(free -m | awk '/^Swap:/{printf "%.1f", $2/1024}')
    used_swap=$(free -m | awk '/^Swap:/{printf "%.1f", $3/1024}')
    if awk -v v="$total_swap" 'BEGIN { exit !(v+0 > 0) }'; then
        info "  ℹ️  总 Swap: ${total_swap} GB | 已用: ${used_swap} GB"
        PASS=$((PASS + 1))
    else
        info "  ❌ 无可用 Swap 空间"
        FAIL=$((FAIL + 1))
    fi

    local total_checks=$((PASS + FAIL))
    info ""
    info "=========================================="
    if [ "$FAIL" -eq 0 ]; then
        info "🎉 所有检查项均通过！(${PASS}/${total_checks} 项)"
    else
        warn "通过: ${PASS} 项 | 失败: ${FAIL} 项"
    fi
    info "=========================================="
    info ""
    [ "$FAIL" -eq 0 ]
}

# ==========================================
# 菜单选择
# ==========================================
if [ -z "$ACTION" ]; then
    info ""
    info "=========================================="
    info "  Linux ZRAM + Swap + BBR 管理脚本"
    info "=========================================="
    info "  1) 自动模式（使用推荐值，一键配置）"
    info "  2) 自定义配置（手动输入大小）"
    info "  3) 验证配置（检查当前状态）"
    info "  4) 删除卸载（清除 ZRAM/Swap 配置）"
    info "  5) 开启 BBR 网络加速"
    info "  6) 关闭 BBR 网络加速"
    info "=========================================="
    read -r -p "请选择操作 (1/2/3/4/5/6): " ACTION
fi

case "$ACTION" in
    5)
        enable_bbr
        ;;
    6)
        disable_bbr
        ;;
    4)
        if ! $ASSUME_YES; then
            info ""
            read -r -p "⚠️  确定要卸载所有 ZRAM 和 Swap 配置吗？(y/N): " CONFIRM
            if [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]]; then
                info "已取消卸载。"
                exit 0
            fi
        fi
        uninstall
        ;;
    3)
        verify || true
        exit 0
        ;;
    2)
        info ""
        info "开始配置 ZRAM 和 Swap..."
        recommend_sizes

        info ""
        info "=========================================="
        info "  自定义配置（直接回车使用推荐值）"
        info "=========================================="
        read -r -p "📌 请输入 ZRAM 大小 (数字=MB, 如 4G) [推荐: $(mb_to_gb_str "$DEFAULT_ZRAM_MB") GB]: " INPUT_ZRAM
        if [ -z "$INPUT_ZRAM" ]; then
            ZRAM_MB=$DEFAULT_ZRAM_MB
            info "    → 使用推荐值: $(mb_to_gb_display "$ZRAM_MB") GB"
        else
            parse_size_mb "$INPUT_ZRAM" "ZRAM 大小"
            ZRAM_MB=$PARSED_SIZE_MB
        fi

        read -r -p "📌 请输入 Swap 文件大小 (数字=MB, 如 8G) [推荐: $(mb_to_gb_str "$DEFAULT_SWAP_MB") GB]: " INPUT_SWAP
        if [ -z "$INPUT_SWAP" ]; then
            SWAP_MB=$DEFAULT_SWAP_MB
            info "    → 使用推荐值: $(mb_to_gb_display "$SWAP_MB") GB"
        else
            parse_size_mb "$INPUT_SWAP" "Swap 文件大小"
            SWAP_MB=$PARSED_SIZE_MB
        fi

        info ""
        info "📊 计划配置 ZRAM 大小: $(mb_to_gb_display "$ZRAM_MB") GB (高优先级)"
        info "📊 计划配置 Swap 文件: $(mb_to_gb_display "$SWAP_MB") GB (低优先级)"
        info ""
        ;;
    1|*)
        info ""
        info "开始自动配置 ZRAM 和 Swap..."
        recommend_sizes
        ZRAM_MB=$DEFAULT_ZRAM_MB
        SWAP_MB=$DEFAULT_SWAP_MB

        info ""
        info "📊 自动配置 ZRAM 大小: $(mb_to_gb_str "$ZRAM_MB") GB (高优先级)"
        info "📊 自动配置 Swap 文件: $(mb_to_gb_str "$SWAP_MB") GB (低优先级)"
        info ""
        ;;
esac

# ==========================================
# 配置磁盘 Swap 文件
# ==========================================
if [ -L "$SWAP_FILE" ]; then
    die "${SWAP_FILE} 是符号链接，出于安全考虑拒绝继续。"
fi

if grep -qF "$SWAP_FILE" /proc/swaps 2>/dev/null; then
    info "⚠️ 检测到已存在 ${SWAP_FILE}，正在卸载并重新创建..."
    swapoff "$SWAP_FILE" || die "无法关闭已存在的 ${SWAP_FILE}。"
fi

backup_fstab

info "⏳ 正在创建磁盘 Swap 文件 (${SWAP_FILE})..."
if $DD_PROGRESS; then
    dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$SWAP_MB" status=progress || die "创建 Swap 文件失败。"
else
    dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$SWAP_MB" || die "创建 Swap 文件失败。"
fi

# 校验实际文件大小，避免部分写入导致后续 mkswap/swapon 失败
ACTUAL_BYTES=$(stat -c %s "$SWAP_FILE" 2>/dev/null || echo 0)
EXPECTED_BYTES=$((SWAP_MB * 1024 * 1024))
if ! [[ "$ACTUAL_BYTES" =~ ^[0-9]+$ ]] || [ "$ACTUAL_BYTES" -lt "$EXPECTED_BYTES" ]; then
    rm -f "$SWAP_FILE"
    die "Swap 文件大小异常（实际 ${ACTUAL_BYTES} 字节，期望 ${EXPECTED_BYTES} 字节）。"
fi

chmod 600 "$SWAP_FILE" || die "设置 ${SWAP_FILE} 权限失败。"
mkswap "$SWAP_FILE" || die "格式化 Swap 文件失败。"
swapon "$SWAP_FILE" -p 10 || die "启用 Swap 文件失败。"

safe_fstab_update "$SWAP_FILE" "${SWAP_FILE} none swap sw,pri=10 0 0" /etc/fstab
info "✅ 磁盘 Swap 配置完成。"

# ==========================================
# 配置 ZRAM
# ==========================================
info "⏳ 正在配置 ZRAM..."

modprobe zram 2>/dev/null || true
if ! grep -qw zram /proc/modules 2>/dev/null && [ ! -e /dev/zram0 ] && [ ! -d /sys/block/zram0 ]; then
    die "无法加载 zram 内核模块。"
fi

if $ZRAMCTL_AVAILABLE && $ZRAMCTL_FIND; then
    cat > "$ZRAM_START" <<'EOF'
#!/bin/bash
# 由 setup_swap_zram.sh 生成：启动 ZRAM（zramctl 方案）
set -uo pipefail

STATE_FILE="/var/run/zram_dev_name"
ZRAM_MB="${1:-}"
if ! [[ "$ZRAM_MB" =~ ^[0-9]+$ ]] || [ "$ZRAM_MB" -le 0 ]; then
    echo "错误: ZRAM 大小必须是正整数" >&2
    exit 1
fi

modprobe zram 2>/dev/null || true

# 清理上一次运行遗留的设备与状态
if [ -f "$STATE_FILE" ]; then
    OLD_DEV=$(cat "$STATE_FILE" 2>/dev/null || true)
    if [ -n "$OLD_DEV" ]; then
        swapoff "$OLD_DEV" 2>/dev/null || true
        zramctl --reset "$OLD_DEV" 2>/dev/null || true
    fi
    rm -f "$STATE_FILE"
fi

find_zram_dev() {
    local dev
    if dev=$(zramctl --find --size "${ZRAM_MB}M" --algorithm zstd 2>/dev/null) && [ -n "$dev" ]; then
        printf '%s' "$dev"; return 0
    fi
    if dev=$(zramctl --find --size "${ZRAM_MB}M" --algorithm lzo-rle 2>/dev/null) && [ -n "$dev" ]; then
        printf '%s' "$dev"; return 0
    fi
    if dev=$(zramctl --find --size "${ZRAM_MB}M" 2>/dev/null) && [ -n "$dev" ]; then
        printf '%s' "$dev"; return 0
    fi
    return 1
}

ZRAM_DEV=$(find_zram_dev) || { echo "错误: 无法找到可用的 ZRAM 设备" >&2; exit 1; }
mkswap "$ZRAM_DEV" || exit 1
swapon "$ZRAM_DEV" -p 100 || exit 1
printf '%s\n' "$ZRAM_DEV" > "$STATE_FILE" || exit 1
EOF

    cat > "$ZRAM_STOP" <<'EOF'
#!/bin/bash
# 由 setup_swap_zram.sh 生成：停止 ZRAM（zramctl 方案）
set -uo pipefail

STATE_FILE="/var/run/zram_dev_name"
if [ -f "$STATE_FILE" ]; then
    DEV=$(cat "$STATE_FILE" 2>/dev/null || true)
    if [ -n "$DEV" ]; then
        swapoff "$DEV" 2>/dev/null || true
        zramctl --reset "$DEV" 2>/dev/null || true
    fi
    rm -f "$STATE_FILE"
fi
EOF
else
    cat > "$ZRAM_START" <<'EOF'
#!/bin/bash
# 由 setup_swap_zram.sh 生成：启动 ZRAM（sysfs 备用方案）
set -uo pipefail

STATE_FILE="/var/run/zram_dev_name"
ZRAM_MB="${1:-}"
if ! [[ "$ZRAM_MB" =~ ^[0-9]+$ ]] || [ "$ZRAM_MB" -le 0 ]; then
    echo "错误: ZRAM 大小必须是正整数" >&2
    exit 1
fi

modprobe zram 2>/dev/null || true
if [ ! -e /sys/block/zram0/disksize ]; then
    echo "错误: /sys/block/zram0 不可用" >&2
    exit 1
fi

# 重置设备，避免旧配置导致 disksize 写入失败
echo 1 > /sys/block/zram0/reset 2>/dev/null || true

AVAILABLE_ALGO=$(cat /sys/block/zram0/comp_algorithm 2>/dev/null || true)
SELECTED=""
for algo in zstd lzo-rle lzo lz4; do
    if printf '%s' "$AVAILABLE_ALGO" | tr -d '[]' | tr ' ' '\n' | grep -qx "$algo"; then
        if echo "$algo" > /sys/block/zram0/comp_algorithm 2>/dev/null; then
            SELECTED="$algo"
            break
        fi
    fi
done
if [ -z "$SELECTED" ]; then
    echo "错误: 未找到可用的 ZRAM 压缩算法" >&2
    exit 1
fi

echo "${ZRAM_MB}M" > /sys/block/zram0/disksize || exit 1
mkswap /dev/zram0 || exit 1
swapon /dev/zram0 -p 100 || exit 1
printf 'zram0\n' > "$STATE_FILE" || exit 1
EOF

    cat > "$ZRAM_STOP" <<'EOF'
#!/bin/bash
# 由 setup_swap_zram.sh 生成：停止 ZRAM（sysfs 备用方案）
set -uo pipefail

STATE_FILE="/var/run/zram_dev_name"
if [ -f "$STATE_FILE" ]; then
    DEV=$(cat "$STATE_FILE" 2>/dev/null || true)
    if [ -n "$DEV" ]; then
        swapoff "/dev/$DEV" 2>/dev/null || true
        echo 1 > "/sys/block/$DEV/reset" 2>/dev/null || true
    fi
    rm -f "$STATE_FILE"
fi
EOF
fi

chmod 700 "$ZRAM_START" || die "设置 ${ZRAM_START} 权限失败。"
chmod 700 "$ZRAM_STOP" || die "设置 ${ZRAM_STOP} 权限失败。"

cat > "$ZRAM_SERVICE" <<EOF
[Unit]
Description=Auto Setup ZRAM (${ZRAM_MB}MB)
Before=swap.target
After=systemd-modules-load.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${ZRAM_START} ${ZRAM_MB}
ExecStop=${ZRAM_STOP}

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload || die "systemctl daemon-reload 失败。"
systemctl stop zram-auto.service 2>/dev/null || true

SERVICE_OK=true
if ! systemctl enable --now zram-auto.service; then
    warn "ZRAM 服务启动失败，请检查日志: journalctl -u zram-auto.service"
    SERVICE_OK=false
elif ! systemctl is-active zram-auto.service >/dev/null 2>&1; then
    warn "ZRAM 服务已启用但未处于运行状态。"
    SERVICE_OK=false
else
    info "✅ ZRAM 配置完成。"
fi

# ==========================================
# 内核参数优化
# ==========================================
info "⏳ 正在优化系统内核交换参数..."

cat > "$SYSCTL_CONF" <<EOF
# 优先使用 Swap（有极快的 ZRAM，调高此值可减少 OOM）
vm.swappiness=100
# 避免一次性读取多个内存页到 Swap，ZRAM 按页压缩，设为 0 最高效
vm.page-cluster=0
# 倾向于保留目录和 inode 缓存
vm.vfs_cache_pressure=50
EOF

if ! sysctl -p "$SYSCTL_CONF" >/dev/null 2>&1; then
    warn "内核参数应用失败，请检查 ${SYSCTL_CONF}。"
fi

SYSCTL_OK=true
for param in "vm.swappiness=100" "vm.page-cluster=0" "vm.vfs_cache_pressure=50"; do
    key="${param%%=*}"
    expected="${param#*=}"
    current=$(sysctl -n "$key" 2>/dev/null || true)
    if [ "$current" != "$expected" ]; then
        SYSCTL_OK=false
    fi
done
if ! $SYSCTL_OK; then
    warn "部分内核参数未生效，请检查当前内核是否支持。"
fi

# ==========================================
# 配置后验证
# ==========================================
info ""
info "=========================================="
info "  🔍 正在验证配置..."
info "=========================================="
info ""

SWAP_OK=true
if grep -qF "$SWAP_FILE" /proc/swaps 2>/dev/null; then
    swap_info=$(grep -F "$SWAP_FILE" /proc/swaps 2>/dev/null)
    swap_size=$(printf '%s\n' "$swap_info" | awk '{printf "%.1f", $3/1024/1024}')
    info "  ✅ 磁盘 Swap 已启用 - ${swap_size} GB"
else
    info "  ❌ 磁盘 Swap 未启用"
    SWAP_OK=false
fi

info ""
info "  ▶ ZRAM 状态"
ZRAM_OK=true
if ! zram_swap_summary; then
    info "  ❌ ZRAM 未启用"
    ZRAM_OK=false
fi

info ""
if systemctl is-enabled zram-auto.service >/dev/null 2>&1; then
    info "  ✅ 开机自启服务已启用"
else
    info "  ❌ 开机自启服务未启用"
    SERVICE_OK=false
fi

info ""
if $SYSCTL_OK; then
    info "  ✅ 内核参数已应用"
else
    info "  ⚠️  内核参数未完全生效"
fi

info ""
info "=========================================="
if $SWAP_OK && $ZRAM_OK && $SERVICE_OK && $SYSCTL_OK; then
    info "🎉 配置验证通过！所有组件运行正常。"
else
    warn "配置存在异常，请检查上方输出。"
fi
info "=========================================="
info ""
info "当前系统的 Swap 状态如下："
info "------------------------------------------"
swapon --show 2>/dev/null || true
free -h
