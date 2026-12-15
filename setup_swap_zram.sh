#!/bin/bash
# 严格模式：捕获未定义变量和管道错误，关键命令均显式检查返回值
set -uo pipefail

# ==========================================
# Linux 一键配置/卸载 ZRAM 与 Swap 脚本
# 自动识别内存大小并进行最优配置
# 支持交互菜单、自动模式、命令行参数、配置外置与预演
# ==========================================

SWAP_FILE="/swapfile"
SYSCTL_CONF="/etc/sysctl.d/99-zram-swap.conf"
ZRAM_SERVICE="/etc/systemd/system/zram-auto.service"
ZRAM_START="/usr/local/bin/zram-start.sh"
ZRAM_STOP="/usr/local/bin/zram-stop.sh"
ZRAM_STATE_FILE="/var/run/zram_dev_name"
FSTAB_BACKUP_PREFIX="/etc/fstab.bak."
# BBR 参数按常见做法追加到系统主配置 /etc/sysctl.conf，再用 sysctl -p 应用。
# 注意：/etc/sysctl.conf 是系统文件，只能追加/移除本脚本写入的行，不可整体删除或覆盖。
BBR_SYSCTL_CONF="/etc/sysctl.conf"
BBR_LEGACY_SYSCTL_CONF="/etc/sysctl.d/99-bbr.conf"
BBR_MODULES_CONF="/etc/modules-load.d/tcp_bbr.conf"
BBR_CONF_BACKUP_PREFIX="/etc/sysctl.conf.bak."
BBR_QDISC_LINE="net.core.default_qdisc=fq"
BBR_CC_LINE="net.ipv4.tcp_congestion_control=bbr"
CONFIG_FILE="/etc/swap-zram.conf"
SYSCTL_BACKUP="/etc/swap-zram.sysctl.bak"
# 尺寸上限（MB）= 1TB，防止误输入导致超大 Swap 文件或算术溢出
MAX_SIZE_MB=1048576

# 运行状态
DRY_RUN=false
NORMALIZED_UINT=0
CONFIG_LOADED=false
CFG_ZRAM_MB=""
CFG_SWAP_MB=""
CFG_SWAPPINESS=""
CFG_PAGE_CLUSTER=""
CFG_VFS_CACHE_PRESSURE=""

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

# ---------- 预演（dry-run）执行包装 ----------
# 简单命令：直接传参，避免 eval 注入
run() {
    if $DRY_RUN; then
        info "  [预演] $*"
        return 0
    fi
    "$@"
}

# 带 shell 语法（重定向）的命令字符串
run_sh() {
    if $DRY_RUN; then
        info "  [预演] $*"
        return 0
    fi
    eval "$*"
}

# 写文件：从 stdin 读入；预演时打印提示并丢弃内容
write_file() {
    local path="$1"
    if $DRY_RUN; then
        info "  [预演] 写入文件: $path"
        cat > /dev/null
        return 0
    fi
    cat > "$path"
}

# 删除文件（可多个）
remove_file() {
    local target
    for target in "$@"; do
        if $DRY_RUN; then
            info "  [预演] 删除: $target"
        else
            rm -f "$target"
        fi
    done
}

# 校验并规范化无符号整数：
#   - 仅接受纯数字（防注入）
#   - 用 10# 去掉前导零，避免 bash 把 "08" / "0100" 当八进制解析
#   - 限制长度与上限，避免算术溢出或误创建超大 Swap
# 成功时把规范化后的十进制值写入全局 NORMALIZED_UINT，失败返回非 0
normalize_uint() {
    local raw="$1"
    local max="$2"
    local n
    [[ "$raw" =~ ^[0-9]+$ ]] || return 1
    [ "${#raw}" -le 9 ] || return 1
    n=$((10#$raw)) || return 1
    [ "$n" -le "$max" ] || return 1
    NORMALIZED_UINT=$n
    return 0
}

# 验证输入是否为正整数，并限制上限避免算术溢出
validate_positive_int() {
    local input="$1"
    local name="$2"
    local max="${3:-$MAX_SIZE_MB}"
    if ! normalize_uint "$input" "$max"; then
        die "${name}必须是 1~${max} 之间的正整数，当前值: '${input}'"
    fi
    if [ "$NORMALIZED_UINT" -le 0 ]; then
        die "${name}必须大于 0，当前值: '${input}'"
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
        # 用 10# 去掉前导零，避免 "08G" 这类输入被当成八进制解析失败
        num=$((10#$num))
        mb=$((num * 1024))
    elif [[ "$raw" =~ ^[0-9]+$ ]]; then
        mb=$raw
    else
        die "${name}格式错误，请输入数字（MB）或数字+G（GB），当前值: '${raw}'"
    fi
    validate_positive_int "$mb" "$name"
    PARSED_SIZE_MB=$NORMALIZED_UINT
}

# 把 MB 向上取整到整 GB，并返回 MB（最小 1GB）
round_up_gb_mb() {
    local mb="$1"
    local gb=$(((mb + 1023) / 1024))
    [ "$gb" -lt 1 ] && gb=1
    printf '%s' $((gb * 1024))
}

# MB 转 GB 显示：整 GB 显示整数，非整 GB 保留一位小数（避免截断误报）
mb_to_gb_str() {
    local mb="$1"
    if [ $((mb % 1024)) -eq 0 ]; then
        printf '%s' $((mb / 1024))
    else
        awk -v m="$mb" 'BEGIN { printf "%.1f", m/1024 }'
    fi
}

# MB 转 GB 显示（保留一位小数，适用于任意 MB 值）
mb_to_gb_display() {
    local mb="$1"
    awk -v m="$mb" 'BEGIN { printf "%.1f", m/1024 }'
}

# 字节数转人类可读 GB
format_bytes_gb() {
    local b="$1"
    if [[ "$b" =~ ^[0-9]+$ ]]; then
        awk -v b="$b" 'BEGIN { printf "%.2f GB", b/1024/1024/1024 }'
    else
        printf '%s' "$b"
    fi
}

# ---------- 配置外置 ----------
load_config() {
    CONFIG_LOADED=false
    CFG_ZRAM_MB=""
    CFG_SWAP_MB=""
    CFG_SWAPPINESS=""
    CFG_PAGE_CLUSTER=""
    CFG_VFS_CACHE_PRESSURE=""
    [ -f "$CONFIG_FILE" ] || return 0

    local line key value max
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in ''|\#*) continue ;; esac
        key="${line%%=*}"
        value="${line#*=}"
        key="$(printf '%s' "$key" | tr -d '[:space:]')"
        value="$(printf '%s' "$value" | tr -d '[:space:]')"
        value="${value%%#*}"
        case "$key" in
            ZRAM_MB|SWAP_MB)
                if normalize_uint "$value" "$MAX_SIZE_MB" && [ "$NORMALIZED_UINT" -gt 0 ]; then
                    case "$key" in
                        ZRAM_MB) CFG_ZRAM_MB=$NORMALIZED_UINT ;;
                        SWAP_MB) CFG_SWAP_MB=$NORMALIZED_UINT ;;
                    esac
                else
                    warn "配置文件中 ${key} 的值无效: '${value}'（应为 1~${MAX_SIZE_MB} 的整数），已忽略。"
                fi
                ;;
            SWAPPINESS|PAGE_CLUSTER|VFS_CACHE_PRESSURE)
                case "$key" in
                    SWAPPINESS)         max=100 ;;
                    PAGE_CLUSTER)       max=31 ;;
                    VFS_CACHE_PRESSURE) max=10000 ;;
                esac
                if normalize_uint "$value" "$max"; then
                    case "$key" in
                        SWAPPINESS)         CFG_SWAPPINESS=$NORMALIZED_UINT ;;
                        PAGE_CLUSTER)       CFG_PAGE_CLUSTER=$NORMALIZED_UINT ;;
                        VFS_CACHE_PRESSURE) CFG_VFS_CACHE_PRESSURE=$NORMALIZED_UINT ;;
                    esac
                else
                    warn "配置文件中 ${key} 的值无效: '${value}'（应为 0~${max} 的整数），已忽略。"
                fi
                ;;
        esac
    done < "$CONFIG_FILE"
    CONFIG_LOADED=true
    info "✅ 已加载配置文件: ${CONFIG_FILE}"
}

save_config() {
    info "⏳ 保存配置到 ${CONFIG_FILE}..."
    cat <<EOF | write_file "$CONFIG_FILE"
# Linux ZRAM + Swap 配置文件
# 由 setup_swap_zram.sh 生成，可手动编辑；单位：MB
ZRAM_MB=${ZRAM_MB}
SWAP_MB=${SWAP_MB}
SWAPPINESS=${SYSCTL_SWAPPINESS}
PAGE_CLUSTER=${SYSCTL_PAGE_CLUSTER}
VFS_CACHE_PRESSURE=${SYSCTL_VFS_CACHE_PRESSURE}
EOF
    if ! $DRY_RUN; then
        chmod 644 "$CONFIG_FILE" || warn "设置 ${CONFIG_FILE} 权限失败。"
    fi
}

# ---------- sysctl 原始值备份与恢复 ----------
backup_original_sysctl() {
    [ -f "$SYSCTL_BACKUP" ] && return 0
    local swappiness page_cluster vfs_cache_pressure
    swappiness=$(sysctl -n vm.swappiness 2>/dev/null || echo "60")
    page_cluster=$(sysctl -n vm.page-cluster 2>/dev/null || echo "3")
    vfs_cache_pressure=$(sysctl -n vm.vfs_cache_pressure 2>/dev/null || echo "100")
    info "⏳ 备份原始内核参数到 ${SYSCTL_BACKUP}..."
    cat <<EOF | write_file "$SYSCTL_BACKUP"
# 安装前的原始内核参数，卸载时用于恢复
vm.swappiness=${swappiness}
vm.page-cluster=${page_cluster}
vm.vfs_cache_pressure=${vfs_cache_pressure}
EOF
}

restore_sysctl() {
    if [ ! -f "$SYSCTL_BACKUP" ]; then
        warn "未找到 sysctl 备份 ${SYSCTL_BACKUP}，跳过恢复。"
        return 0
    fi
    info "⏳ 恢复原始内核参数..."
    local line key value
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|\#*) continue ;; esac
        key="${line%%=*}"
        value="${line#*=}"
        if $DRY_RUN; then
            info "  [预演] sysctl -w ${key}=${value}"
        else
            sysctl -w "${key}=${value}" >/dev/null 2>&1 || warn "恢复 ${key} 失败。"
        fi
    done < "$SYSCTL_BACKUP"
    remove_file "$SYSCTL_BACKUP"
}

usage() {
    cat <<'EOF'
用法: bash setup_swap_zram.sh [选项]

不带参数运行时显示交互菜单。

选项:
  --auto        自动模式，按推荐值（或配置文件）一键配置
  --verify      检查当前 ZRAM 与 Swap 状态
  --status      实时状态面板（压缩率、使用率、BBR 等）
  --uninstall   卸载所有 ZRAM 与 Swap 配置
  --bbr         开启 BBR 网络加速
  --no-bbr      关闭 BBR，恢复默认拥塞控制
  --dry-run     预演模式：只打印将要执行的操作，不实际改动系统
  -y, --yes     与 --uninstall 配合使用，跳过确认提示
  -h, --help    显示本帮助

配置文件: /etc/swap-zram.conf（安装后生成，可手动编辑）
原始内核参数备份: /etc/swap-zram.sysctl.bak（卸载时自动恢复）
BBR 参数: /etc/sysctl.conf（--bbr 追加两行后执行 sysctl -p；--no-bbr 仅移除这两行）

示例:
  sudo bash setup_swap_zram.sh --auto
  sudo bash setup_swap_zram.sh --status
  sudo bash setup_swap_zram.sh --auto --dry-run
  sudo bash setup_swap_zram.sh --verify
  sudo bash setup_swap_zram.sh --bbr
  sudo bash setup_swap_zram.sh --no-bbr
  sudo bash setup_swap_zram.sh --uninstall --yes
EOF
}

# 备份 fstab，便于误操作后回滚
backup_fstab() {
    local backup="${FSTAB_BACKUP_PREFIX}$(date +%Y%m%d%H%M%S)"
    if $DRY_RUN; then
        info "  [预演] 备份 /etc/fstab -> ${backup}"
        return 0
    fi
    if cp -a /etc/fstab "$backup" 2>/dev/null; then
        info "🛡️  已备份 /etc/fstab -> ${backup}"
    else
        warn "无法备份 /etc/fstab，请自行确认配置正确。"
    fi
}

# 确保文件以换行结尾，避免追加时粘到上一行
ensure_trailing_newline() {
    local target="$1"
    if $DRY_RUN; then return 0; fi
    if [ -s "$target" ] && [ "$(tail -c 1 "$target" | wc -l)" -eq 0 ]; then
        printf '\n' >> "$target"
    fi
}

# 安全删除 fstab 中指定设备的 swap 条目
safe_fstab_remove() {
    local swap_path="$1"
    local fstab_file="$2"
    local tmp_file="${fstab_file}.tmp.$$"
    if $DRY_RUN; then
        info "  [预演] 从 ${fstab_file} 移除 ${swap_path} 的 swap 条目"
        return 0
    fi
    awk -v path="$swap_path" '$1 == path && $3 == "swap" { next } { print }' \
        "$fstab_file" > "$tmp_file" || die "处理 ${fstab_file} 失败。"
    cat "$tmp_file" > "$fstab_file" || die "写回 ${fstab_file} 失败。"
    rm -f "$tmp_file"
}

# 安全更新 fstab 条目：先移除旧条目，再追加新条目
safe_fstab_update() {
    local swap_path="$1"
    local new_entry="$2"
    local fstab_file="$3"
    if $DRY_RUN; then
        info "  [预演] 更新 ${fstab_file}: ${new_entry}"
        return 0
    fi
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

# 按内存大小给出推荐值（GB 整数档位；配置文件优先）
recommend_sizes() {
    TOTAL_MEM_MB=$(detect_memory_mb)
    local mem_gb=$(((TOTAL_MEM_MB + 1023) / 1024))
    info "✅ 检测到物理内存: ${TOTAL_MEM_MB} MB（约 ${mem_gb} GB）"

    # 先按内存档位计算推荐值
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

    # 配置文件中的尺寸逐项覆盖（允许只配置其中一项，另一项仍用推荐值）
    if [ -n "$CFG_ZRAM_MB" ] || [ -n "$CFG_SWAP_MB" ]; then
        if [ -n "$CFG_ZRAM_MB" ]; then DEFAULT_ZRAM_MB=$CFG_ZRAM_MB; fi
        if [ -n "$CFG_SWAP_MB" ]; then DEFAULT_SWAP_MB=$CFG_SWAP_MB; fi
        info "✅ 应用配置文件中的大小: ZRAM $(mb_to_gb_display "$DEFAULT_ZRAM_MB") GB / Swap $(mb_to_gb_display "$DEFAULT_SWAP_MB") GB"
    fi
}

# 从 /proc/swaps 中列出 ZRAM 交换设备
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
    run modprobe tcp_bbr 2>/dev/null || true
    list=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null \
        || cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)
    printf '%s' "$list" | tr ' ' '\n' | grep -qx bbr
}

# 改动 /etc/sysctl.conf 前备份，便于回滚
backup_sysctl_conf() {
    local backup="${BBR_CONF_BACKUP_PREFIX}$(date +%Y%m%d%H%M%S)"
    if $DRY_RUN; then
        info "  [预演] 备份 ${BBR_SYSCTL_CONF} -> ${backup}"
        return 0
    fi
    [ -f "$BBR_SYSCTL_CONF" ] || return 0
    if cp -a "$BBR_SYSCTL_CONF" "$backup" 2>/dev/null; then
        info "🛡️  已备份 ${BBR_SYSCTL_CONF} -> ${backup}"
    else
        warn "无法备份 ${BBR_SYSCTL_CONF}，请自行确认配置正确。"
    fi
}

# 追加 BBR 参数到 /etc/sysctl.conf 并执行 sysctl -p
# 用 grep -qxF 精确去重，重复运行不会累加重复行
append_bbr_sysctl() {
    local line need_change=false
    info "⏳ 写入 BBR 参数到 ${BBR_SYSCTL_CONF}..."
    for line in "$BBR_QDISC_LINE" "$BBR_CC_LINE"; do
        grep -qxF -- "$line" "$BBR_SYSCTL_CONF" 2>/dev/null || need_change=true
    done

    if $DRY_RUN; then
        if $need_change; then
            backup_sysctl_conf
            info "  [预演] echo \"${BBR_QDISC_LINE}\" >> ${BBR_SYSCTL_CONF}"
            info "  [预演] echo \"${BBR_CC_LINE}\" >> ${BBR_SYSCTL_CONF}"
        else
            info "  [预演] BBR 参数已存在，无需改动 ${BBR_SYSCTL_CONF}"
        fi
        info "  [预演] sysctl -p"
        return 0
    fi

    if $need_change; then
        backup_sysctl_conf
        ensure_trailing_newline "$BBR_SYSCTL_CONF"
        for line in "$BBR_QDISC_LINE" "$BBR_CC_LINE"; do
            if grep -qxF -- "$line" "$BBR_SYSCTL_CONF" 2>/dev/null; then
                info "  ↪️  已存在，跳过: ${line}"
            else
                printf '%s\n' "$line" >> "$BBR_SYSCTL_CONF" \
                    || die "追加 BBR 参数到 ${BBR_SYSCTL_CONF} 失败。"
                info "  ➕ ${line}"
            fi
        done
    else
        info "  ℹ️  BBR 参数已存在，无需改动 ${BBR_SYSCTL_CONF}。"
    fi

    info "⏳ 执行 sysctl -p..."
    if ! sysctl -p >/dev/null 2>&1; then
        warn "sysctl -p 执行失败，请检查 ${BBR_SYSCTL_CONF} 中的参数是否合法。"
    fi
}

# 从 /etc/sysctl.conf 移除本脚本追加的 BBR 参数行（保留文件其余内容）
remove_bbr_sysctl() {
    info "⏳ 从 ${BBR_SYSCTL_CONF} 移除 BBR 参数..."
    if $DRY_RUN; then
        info "  [预演] 从 ${BBR_SYSCTL_CONF} 移除 ${BBR_QDISC_LINE}"
        info "  [预演] 从 ${BBR_SYSCTL_CONF} 移除 ${BBR_CC_LINE}"
        return 0
    fi
    [ -f "$BBR_SYSCTL_CONF" ] || return 0
    if ! grep -qxF -e "$BBR_QDISC_LINE" -e "$BBR_CC_LINE" "$BBR_SYSCTL_CONF" 2>/dev/null; then
        info "  ℹ️  ${BBR_SYSCTL_CONF} 中没有本脚本写入的 BBR 参数。"
        return 0
    fi
    backup_sysctl_conf
    local tmp_file="${BBR_SYSCTL_CONF}.tmp.$$"
    awk -v a="$BBR_QDISC_LINE" -v b="$BBR_CC_LINE" \
        '$0 != a && $0 != b { print }' "$BBR_SYSCTL_CONF" > "$tmp_file" \
        || die "处理 ${BBR_SYSCTL_CONF} 失败。"
    cat "$tmp_file" > "$BBR_SYSCTL_CONF" || die "写回 ${BBR_SYSCTL_CONF} 失败。"
    rm -f "$tmp_file"
    info "  🗑️  已移除 BBR 参数行，${BBR_SYSCTL_CONF} 其余内容保持不变。"
}

# 打印 BBR 生效诊断信息：可用拥塞控制与已加载的 bbr 模块（只读）
bbr_verify_details() {
    if $DRY_RUN; then
        info "  [预演] sysctl net.ipv4.tcp_available_congestion_control"
        info "  [预演] lsmod | grep bbr"
        return 0
    fi
    info ""
    info "▶ 可用拥塞控制 (sysctl net.ipv4.tcp_available_congestion_control)"
    sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | sed 's/^/  /' \
        || warn "无法读取 net.ipv4.tcp_available_congestion_control。"
    info ""
    info "▶ BBR 内核模块 (lsmod | grep bbr)"
    local loaded=""
    if command -v lsmod >/dev/null 2>&1; then
        loaded=$(lsmod | grep -i bbr || true)
    fi
    [ -z "$loaded" ] && loaded=$(grep -i '^tcp_bbr' /proc/modules 2>/dev/null || true)
    if [ -n "$loaded" ]; then
        printf '%s\n' "$loaded" | sed 's/^/  ✅ /'
    else
        info "  ℹ️  未在 lsmod 中检测到 bbr 模块（BBR 也可能已内建进内核）。"
    fi
}

enable_bbr() {
    info ""
    info "=========================================="
    info "  开启 BBR 网络加速"
    info "=========================================="

    if ! bbr_available; then
        if $DRY_RUN; then
            warn "当前内核未检测到 BBR；预演模式仍继续展示将要执行的操作。"
        else
            die "当前内核不支持 BBR（需 Linux 4.9+ 且包含 tcp_bbr 模块）。"
        fi
    fi

    # 清理旧版本生成的独立配置文件，避免与 /etc/sysctl.conf 中的参数冲突
    if [ -f "$BBR_LEGACY_SYSCTL_CONF" ] || $DRY_RUN; then
        info "🗑️ 清理旧版配置 ${BBR_LEGACY_SYSCTL_CONF}..."
        remove_file "$BBR_LEGACY_SYSCTL_CONF"
    fi

    if $DRY_RUN; then
        info "  [预演] 创建目录: /etc/modules-load.d"
    else
        mkdir -p /etc/modules-load.d || die "创建 /etc/modules-load.d 失败。"
    fi
    printf 'tcp_bbr\n' | write_file "$BBR_MODULES_CONF"

    run modprobe tcp_bbr 2>/dev/null || true
    append_bbr_sysctl

    if $DRY_RUN; then
        bbr_verify_details
        info "  [预演] BBR 开启流程结束"
        return 0
    fi

    local current qdisc
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || true)
    if [ "$current" != "bbr" ]; then
        die "BBR 开启失败，当前拥塞控制为 '${current}'。请检查内核与权限。"
    fi
    info "✅ BBR 已开启并生效（拥塞控制: ${current}, 队列: ${qdisc}）。"
    info "💡 参数已追加到 ${BBR_SYSCTL_CONF}，模块持久化于 ${BBR_MODULES_CONF}。"
    bbr_verify_details
}

disable_bbr() {
    info ""
    info "=========================================="
    info "  关闭 BBR 网络加速"
    info "=========================================="

    # /etc/sysctl.conf 是系统文件，只移除本脚本追加的两行，绝不整体删除
    remove_bbr_sysctl
    remove_file "$BBR_LEGACY_SYSCTL_CONF" "$BBR_MODULES_CONF"
    if $DRY_RUN; then
        info "  [预演] sysctl -w net.ipv4.tcp_congestion_control=cubic"
        info "  [预演] sysctl -w net.core.default_qdisc=fq_codel"
        info "  [预演] sysctl -p"
        bbr_verify_details
        return 0
    fi
    sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || warn "恢复拥塞控制失败，请手动检查。"
    sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1 || warn "恢复队列规则失败，请手动检查。"
    sysctl -p >/dev/null 2>&1 || true

    local current qdisc
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || true)
    if [ "$current" != "bbr" ]; then
        info "✅ BBR 已关闭（拥塞控制: ${current}, 队列: ${qdisc}）。"
    else
        warn "BBR 仍显示为当前拥塞控制，可能需要重启网络或系统。"
    fi
}

bbr_status_line() {
    local current qdisc avail
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "未知")
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "未知")
    if [ "$current" = "bbr" ]; then
        info "  ✅ BBR 已启用 (拥塞控制: ${current}, 队列: ${qdisc})"
    else
        info "  ℹ️  BBR 未启用 (拥塞控制: ${current}, 队列: ${qdisc})"
    fi
    avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null \
        || cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)
    [ -n "$avail" ] && info "  ℹ️  可用拥塞控制: ${avail}"
    if command -v lsmod >/dev/null 2>&1 && lsmod | grep -qi bbr; then
        info "  ✅ tcp_bbr 模块已加载 (lsmod)"
    elif grep -qi '^tcp_bbr' /proc/modules 2>/dev/null; then
        info "  ✅ tcp_bbr 模块已加载 (/proc/modules)"
    else
        info "  ℹ️  lsmod 未见 tcp_bbr（可能已内建进内核）"
    fi
}

# ==========================================
# 实时状态面板
# ==========================================
status_panel() {
    info ""
    info "=========================================="
    info "  实时状态面板"
    info "=========================================="

    info ""
    info "▶ 内存"
    free -h | sed 's/^/  /'

    info ""
    info "▶ ZRAM 压缩交换"
    local zram_found=false name algo disksize data compr streams ratio
    local zram_cols="NAME,ALGORITHM,DISKSIZE,DATA,COMPR,STREAMS"
    if $ZRAMCTL_AVAILABLE; then
        while read -r name algo disksize data compr streams; do
            [ -z "$name" ] && continue
            zram_found=true
            ratio="N/A"
            if $ZRAMCTL_BYTES && [[ "$data" =~ ^[0-9]+$ ]] && [[ "$compr" =~ ^[0-9]+$ ]] && [ "$compr" -gt 0 ]; then
                ratio=$(awk -v d="$data" -v c="$compr" 'BEGIN { printf "%.1f", d/c }')
                info "  ✅ ${name} | 算法: ${algo} | 磁盘大小: $(format_bytes_gb "$disksize") | 原始: $(format_bytes_gb "$data") | 压缩后: $(format_bytes_gb "$compr") | 压缩比: ${ratio}x | 流: ${streams}"
            else
                info "  ✅ ${name} | 算法: ${algo} | 大小: ${disksize} | 数据: ${data} | 压缩后: ${compr} | 流: ${streams} | 压缩比: ${ratio}"
            fi
        done < <(zramctl --noheadings $ZRAMCTL_BYTES_OPT -o "$zram_cols" 2>/dev/null)
    fi
    if ! $zram_found; then
        if swapon --show 2>/dev/null | grep -q zram; then
            info "  ✅ ZRAM 已启用（通过 swapon，未安装 zramctl）"
        else
            info "  ❌ 未检测到 ZRAM 交换设备"
        fi
    fi

    info ""
    info "▶ 磁盘 Swap 文件"
    if grep -qF "$SWAP_FILE" /proc/swaps 2>/dev/null; then
        local swap_info size_gb used_gb pct
        swap_info=$(grep -F "$SWAP_FILE" /proc/swaps 2>/dev/null)
        size_gb=$(printf '%s\n' "$swap_info" | awk '{printf "%.2f", $3/1024/1024}')
        used_gb=$(printf '%s\n' "$swap_info" | awk '{printf "%.2f", $4/1024/1024}')
        pct=$(printf '%s\n' "$swap_info" | awk '{if ($3>0) printf "%.1f", $4/$3*100; else printf "0.0"}')
        info "  ✅ ${SWAP_FILE} - 大小: ${size_gb} GB | 已用: ${used_gb} GB (${pct}%)"
    else
        info "  ❌ ${SWAP_FILE} 未启用"
    fi

    info ""
    info "▶ 内核交换参数"
    local key
    for key in vm.swappiness vm.page-cluster vm.vfs_cache_pressure; do
        info "  ${key} = $(sysctl -n "$key" 2>/dev/null || echo "未知")"
    done

    info ""
    info "▶ BBR 网络加速"
    bbr_status_line

    info ""
    info "▶ ZRAM 开机自启服务"
    if systemctl is-enabled zram-auto.service >/dev/null 2>&1; then
        local state
        state=$(systemctl is-active zram-auto.service 2>/dev/null || echo "未知")
        info "  ✅ 已启用 | 当前状态: ${state}"
    else
        info "  ❌ 未启用"
    fi

    info ""
    info "▶ 配置文件"
    if [ -f "$CONFIG_FILE" ]; then
        info "  ✅ ${CONFIG_FILE}"
        grep -v '^#' "$CONFIG_FILE" 2>/dev/null | grep -v '^$' | sed 's/^/     /'
    else
        info "  ℹ️  未找到 ${CONFIG_FILE}（当前使用推荐值）"
    fi

    info ""
    info "=========================================="
    if $DRY_RUN; then
        warn "预演模式：以上为只读信息，未做任何改动。"
    fi
}

# ==========================================
# 卸载函数
# ==========================================
uninstall() {
    info ""
    info "=========================================="
    info "  开始卸载 ZRAM 和 Swap 配置"
    info "=========================================="

    info "⏳ 停止并禁用 zram-auto.service..."
    run systemctl stop zram-auto.service 2>/dev/null || true
    run systemctl disable zram-auto.service 2>/dev/null || true

    info "⏳ 关闭 ZRAM 设备..."
    if $ZRAMCTL_AVAILABLE; then
        local dev
        for dev in $(zramctl --noheadings -o NAME 2>/dev/null); do
            run swapoff "/dev/${dev}" 2>/dev/null || true
            run zramctl --reset "/dev/${dev}" 2>/dev/null || true
        done
    fi
    while read -r dev type size used prio; do
        case "$dev" in
            /dev/zram*)
                run swapoff "$dev" 2>/dev/null || true
                local devname
                devname=$(basename "$dev")
                run_sh "echo 1 > \"/sys/block/${devname}/reset\" 2>/dev/null" || true
                ;;
        esac
    done < <(tail -n +2 /proc/swaps 2>/dev/null)

    if [ -f "$ZRAM_SERVICE" ] || $DRY_RUN; then
        info "🗑️ 删除 ${ZRAM_SERVICE}..."
        remove_file "$ZRAM_SERVICE"
    fi
    if [ -f "$ZRAM_START" ] || $DRY_RUN; then
        info "🗑️ 删除 ${ZRAM_START}..."
        remove_file "$ZRAM_START"
    fi
    if [ -f "$ZRAM_STOP" ] || $DRY_RUN; then
        info "🗑️ 删除 ${ZRAM_STOP}..."
        remove_file "$ZRAM_STOP"
    fi

    remove_file "$ZRAM_STATE_FILE" /run/zram_dev_name

    if $DRY_RUN || grep -qF "$SWAP_FILE" /proc/swaps 2>/dev/null; then
        info "⏳ 关闭磁盘 Swap..."
        run swapoff "$SWAP_FILE" 2>/dev/null || warn "关闭 ${SWAP_FILE} 失败，请检查是否被占用。"
    fi
    if [ -f "$SWAP_FILE" ] || $DRY_RUN; then
        info "🗑️ 删除 ${SWAP_FILE}..."
        remove_file "$SWAP_FILE"
    fi

    if $DRY_RUN || awk -v path="$SWAP_FILE" '$1 == path && $3 == "swap" { found=1 } END { exit !found }' /etc/fstab 2>/dev/null; then
        info "🗑️ 从 /etc/fstab 移除 Swap 条目..."
        backup_fstab
        safe_fstab_remove "$SWAP_FILE" /etc/fstab
    fi

    if [ -f "$SYSCTL_CONF" ] || $DRY_RUN; then
        info "🗑️ 删除 ${SYSCTL_CONF}..."
        remove_file "$SYSCTL_CONF"
    fi
    restore_sysctl

    if [ -f "$CONFIG_FILE" ] || $DRY_RUN; then
        info "🗑️ 删除配置文件 ${CONFIG_FILE}..."
        remove_file "$CONFIG_FILE"
    fi

    run systemctl daemon-reload 2>/dev/null || true

    info ""
    info "=========================================="
    info "✅ 卸载完成！ZRAM、Swap 配置及相关内核参数已恢复。"
    info "=========================================="
    if $DRY_RUN; then
        warn "预演模式：以上操作均未实际执行。"
    else
        info "💡 提示: BBR 为独立功能，如需关闭请执行: sudo bash $0 --no-bbr"
    fi
    info ""
    swapon --show 2>/dev/null || info "当前无已启用的 Swap。"
    info ""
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

    info ""
    info "▶ ZRAM 压缩交换"
    if zram_swap_summary; then
        PASS=$((PASS + 1))
    else
        info "  ❌ 未配置 ZRAM 交换设备"
        FAIL=$((FAIL + 1))
    fi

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

    info ""
    info "▶ 内核交换参数"
    local param key expected current total=0 ok=0
    for param in "vm.swappiness=${SYSCTL_SWAPPINESS}" "vm.page-cluster=${SYSCTL_PAGE_CLUSTER}" "vm.vfs_cache_pressure=${SYSCTL_VFS_CACHE_PRESSURE}"; do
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

    info ""
    info "▶ BBR 网络加速"
    bbr_status_line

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
        --status)    ACTION=7 ;;
        --dry-run)   DRY_RUN=true ;;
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
require_cmd awk grep tail wc dd mkswap swapon swapoff sysctl systemctl modprobe free chmod cat date cp stat mkdir tr sed

if [ "$EUID" -ne 0 ]; then
    die "请使用 root 用户或 sudo 运行此脚本。"
fi

if [ ! -d /run/systemd/system ]; then
    die "未检测到 Systemd，此脚本仅支持 Systemd 系统。不支持 OpenVZ/LXC 容器、SysVinit 或 Upstart。"
fi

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

# zramctl 可选，检测 --find 与 --bytes
ZRAMCTL_AVAILABLE=false
ZRAMCTL_FIND=false
ZRAMCTL_BYTES=false
ZRAMCTL_BYTES_OPT=""
if command -v zramctl >/dev/null 2>&1; then
    ZRAMCTL_AVAILABLE=true
    ZRAM_HELP=$(zramctl --help 2>&1 || true)
    if printf '%s\n' "$ZRAM_HELP" | grep -q -- '--find'; then
        ZRAMCTL_FIND=true
    fi
    if printf '%s\n' "$ZRAM_HELP" | grep -q -- '--bytes'; then
        ZRAMCTL_BYTES=true
        ZRAMCTL_BYTES_OPT="--bytes"
    fi
fi
if $ZRAMCTL_AVAILABLE && ! $ZRAMCTL_FIND; then
    warn "当前 zramctl 不支持 --find，将使用 sysfs 备用方案。"
fi

if dd if=/dev/zero of=/dev/null bs=1M count=0 status=progress >/dev/null 2>&1; then
    DD_PROGRESS=true
else
    DD_PROGRESS=false
fi

# 加载配置文件，并确定 sysctl 期望值
load_config
SYSCTL_SWAPPINESS="${CFG_SWAPPINESS:-100}"
SYSCTL_PAGE_CLUSTER="${CFG_PAGE_CLUSTER:-0}"
SYSCTL_VFS_CACHE_PRESSURE="${CFG_VFS_CACHE_PRESSURE:-50}"

if $DRY_RUN; then
    info ""
    warn "========== 预演模式已启用：所有写操作只打印不执行 =========="
fi

# ==========================================
# 菜单选择
# ==========================================
if [ -z "$ACTION" ]; then
    info ""
    info "=========================================="
    info "  Linux ZRAM + Swap + BBR 管理脚本"
    info "=========================================="
    info "  1) 自动模式（使用推荐值/配置文件，一键配置）"
    info "  2) 自定义配置（手动输入大小）"
    info "  3) 验证配置（检查当前状态）"
    info "  4) 删除卸载（清除 ZRAM/Swap 配置并恢复内核参数）"
    info "  5) 开启 BBR 网络加速"
    info "  6) 关闭 BBR 网络加速"
    info "  7) 实时状态面板（压缩率/使用率/BBR）"
    info "=========================================="
    read -r -p "请选择操作 (1/2/3/4/5/6/7): " ACTION
    if [ -z "$ACTION" ]; then
        ACTION=1
        info "（未输入，默认使用自动模式）"
    fi
fi

case "$ACTION" in
    7)
        status_panel
        exit 0
        ;;
    5)
        enable_bbr
        exit 0
        ;;
    6)
        disable_bbr
        exit 0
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
        exit 0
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
    1)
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
    *)
        error "无效选择: '${ACTION}'（可选 1/2/3/4/5/6/7）"
        usage >&2
        exit 1
        ;;
esac

# 防御性校验：走到安装流程时，尺寸变量必须已由配置模式确定且落在安全范围内
: "${ZRAM_MB:?内部错误：ZRAM_MB 未设置}"
: "${SWAP_MB:?内部错误：SWAP_MB 未设置}"
if ! normalize_uint "$ZRAM_MB" "$MAX_SIZE_MB" || [ "$NORMALIZED_UINT" -le 0 ]; then
    die "ZRAM 尺寸无效（应为 1~${MAX_SIZE_MB} MB），已停止以避免创建超大 Swap 文件。"
fi
ZRAM_MB=$NORMALIZED_UINT
if ! normalize_uint "$SWAP_MB" "$MAX_SIZE_MB" || [ "$NORMALIZED_UINT" -le 0 ]; then
    die "Swap 尺寸无效（应为 1~${MAX_SIZE_MB} MB），已停止以避免创建超大 Swap 文件。"
fi
SWAP_MB=$NORMALIZED_UINT

# ==========================================
# 配置磁盘 Swap 文件
# ==========================================
if [ -L "$SWAP_FILE" ]; then
    die "${SWAP_FILE} 是符号链接，出于安全考虑拒绝继续。"
fi

if grep -qF "$SWAP_FILE" /proc/swaps 2>/dev/null; then
    info "⚠️ 检测到已存在 ${SWAP_FILE}，正在卸载并重新创建..."
    run swapoff "$SWAP_FILE" || die "无法关闭已存在的 ${SWAP_FILE}。"
fi

backup_fstab

info "⏳ 正在创建磁盘 Swap 文件 (${SWAP_FILE})..."
if $DRY_RUN; then
    info "  [预演] dd if=/dev/zero of=${SWAP_FILE} bs=1M count=${SWAP_MB}"
else
    if $DD_PROGRESS; then
        dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$SWAP_MB" status=progress || die "创建 Swap 文件失败。"
    else
        dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$SWAP_MB" || die "创建 Swap 文件失败。"
    fi
fi

if ! $DRY_RUN; then
    ACTUAL_BYTES=$(stat -c %s "$SWAP_FILE" 2>/dev/null || echo 0)
    EXPECTED_BYTES=$((SWAP_MB * 1024 * 1024))
    if ! [[ "$ACTUAL_BYTES" =~ ^[0-9]+$ ]] || [ "$ACTUAL_BYTES" -lt "$EXPECTED_BYTES" ]; then
        remove_file "$SWAP_FILE"
        die "Swap 文件大小异常（实际 ${ACTUAL_BYTES} 字节，期望 ${EXPECTED_BYTES} 字节）。"
    fi
fi

run chmod 600 "$SWAP_FILE" || die "设置 ${SWAP_FILE} 权限失败。"
run mkswap "$SWAP_FILE" || die "格式化 Swap 文件失败。"
run swapon "$SWAP_FILE" -p 10 || die "启用 Swap 文件失败。"

safe_fstab_update "$SWAP_FILE" "${SWAP_FILE} none swap sw,pri=10 0 0" /etc/fstab
info "✅ 磁盘 Swap 配置完成。"

# ==========================================
# 配置 ZRAM
# ==========================================
info "⏳ 正在配置 ZRAM..."

run modprobe zram 2>/dev/null || true
if ! $DRY_RUN && ! grep -qw zram /proc/modules 2>/dev/null && [ ! -e /dev/zram0 ] && [ ! -d /sys/block/zram0 ]; then
    die "无法加载 zram 内核模块。"
fi

if $ZRAMCTL_AVAILABLE && $ZRAMCTL_FIND; then
    cat <<'EOF' | write_file "$ZRAM_START"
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

    cat <<'EOF' | write_file "$ZRAM_STOP"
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
    cat <<'EOF' | write_file "$ZRAM_START"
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

    cat <<'EOF' | write_file "$ZRAM_STOP"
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

if ! $DRY_RUN; then
    chmod 700 "$ZRAM_START" || die "设置 ${ZRAM_START} 权限失败。"
    chmod 700 "$ZRAM_STOP" || die "设置 ${ZRAM_STOP} 权限失败。"
else
    info "  [预演] chmod 700 ${ZRAM_START} ${ZRAM_STOP}"
fi

cat <<EOF | write_file "$ZRAM_SERVICE"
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

run systemctl daemon-reload || die "systemctl daemon-reload 失败。"
run systemctl stop zram-auto.service 2>/dev/null || true

SERVICE_OK=true
if $DRY_RUN; then
    info "  [预演] systemctl enable --now zram-auto.service"
else
    if ! systemctl enable --now zram-auto.service; then
        warn "ZRAM 服务启动失败，请检查日志: journalctl -u zram-auto.service"
        SERVICE_OK=false
    elif ! systemctl is-active zram-auto.service >/dev/null 2>&1; then
        warn "ZRAM 服务已启用但未处于运行状态。"
        SERVICE_OK=false
    else
        info "✅ ZRAM 配置完成。"
    fi
fi

# ==========================================
# 内核参数优化
# ==========================================
info "⏳ 正在优化系统内核交换参数..."

backup_original_sysctl

cat <<EOF | write_file "$SYSCTL_CONF"
# 优先使用 Swap（有极快的 ZRAM，调高此值可减少 OOM）
vm.swappiness=${SYSCTL_SWAPPINESS}
# 避免一次性读取多个内存页到 Swap，ZRAM 按页压缩，设为 0 最高效
vm.page-cluster=${SYSCTL_PAGE_CLUSTER}
# 倾向于保留目录和 inode 缓存
vm.vfs_cache_pressure=${SYSCTL_VFS_CACHE_PRESSURE}
EOF

if $DRY_RUN; then
    info "  [预演] sysctl -p ${SYSCTL_CONF}"
elif ! sysctl -p "$SYSCTL_CONF" >/dev/null 2>&1; then
    warn "内核参数应用失败，请检查 ${SYSCTL_CONF}。"
fi

if ! $DRY_RUN; then
    SYSCTL_OK=true
    for param in "vm.swappiness=${SYSCTL_SWAPPINESS}" "vm.page-cluster=${SYSCTL_PAGE_CLUSTER}" "vm.vfs_cache_pressure=${SYSCTL_VFS_CACHE_PRESSURE}"; do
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
else
    SYSCTL_OK=true
fi

save_config

# ==========================================
# 配置后验证（预演模式到此结束）
# ==========================================
if $DRY_RUN; then
    info ""
    info "=========================================="
    info "  🔍 预演完成：以上操作均未实际执行"
    info "=========================================="
    info "💡 去掉 --dry-run 重新运行即可真正应用配置。"
    exit 0
fi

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
