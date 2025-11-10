#!/bin/sh

# Port Traffic Limit for OpenWrt - 端口流量限制脚本
# OpenWrt 版本 v1.0.0
# 功能：为多个端口设置独立的流量限制（支持JSON配置）

SCRIPT_VERSION="1.0.0-openwrt"
LAST_UPDATE="2025-11-03"

# 设置 PATH
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# OpenWrt 适配路径
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="$SCRIPT_DIR"
PORT_CONFIG_FILE="$WORK_DIR/ports_config.json"
MACHINE_CONFIG_FILE="$WORK_DIR/config.txt"
PORT_LOG_FILE="$WORK_DIR/trafficcop_port.log"
PORT_SCRIPT_PATH="$WORK_DIR/port_traffic_limit.sh"
PORT_STATE_DIR="$WORK_DIR/.state"

# 跟随系统时间；如显式配置TIMEZONE则使用
[ -n "$TIMEZONE" ] && export TZ="$TIMEZONE"

# 颜色定义
RED=''
GREEN=''
YELLOW=''
BLUE=''
CYAN=''
NC=''

# 日志函数 - 带轮转功能
log_message() {
    local msg="$1"
    local timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    
    # 日志轮转：>1MB 直接清空当前文件（仅保留1MB以内）
    if [ -f "$PORT_LOG_FILE" ]; then
        local log_size=$(wc -c <"$PORT_LOG_FILE" 2>/dev/null || echo 0)
        if [ "$log_size" -gt 1048576 ]; then
            : > "$PORT_LOG_FILE"
        fi
    fi
    
    echo "$timestamp $msg" >> "$PORT_LOG_FILE"
}

# 轻量推送（读取主配置，支持 bark/pushdeer）
send_webhook_port() {
    local message="$1"
    [ -f "$MACHINE_CONFIG_FILE" ] && . "$MACHINE_CONFIG_FILE"
    [ "$WEBHOOK_ENABLED" = "true" ] || { log_message "端口推送未启用，跳过: $message"; return 1; }
    _enc() { echo "$1" | sed ':a;N;$!ba;s/\r//g' | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/\n/%0A/g'; }
    local send_result=1
    case "$WEBHOOK_TYPE" in
        bark)
            local device_key="${BARK_DEVICE_KEY:-$WEBHOOK_KEY}"; [ -n "$device_key" ] || { log_message "Bark未配置Device Key"; return 1; }
            local server="${WEBHOOK_URL:-https://api.day.app}"; server=${server%/}
            local push_conf="$WORK_DIR/push_config.txt"; [ -f "$push_conf" ] && . "$push_conf"
            local title=$(_enc "${BARK_TITLE:-流量}"); local content=$(_enc "$message")
            local sound="${BARK_SOUND:-alarm}"; local group="${BARK_GROUP:-流量}"
            local url="$server/$device_key/$title/$content?sound=$sound&group=$group"
            if command -v wget >/devnull 2>&1; then wget -q -O /dev/null "$url" && send_result=0; elif command -v curl >/dev/null 2>&1; then curl -s -o /dev/null "$url" && send_result=0; fi
            ;;
        pushdeer)
            [ -n "$WEBHOOK_URL" ] && [ -n "$WEBHOOK_KEY" ] || { log_message "PushDeer未配置URL/KEY"; return 1; }
            local content=$(_enc "$message")
            local url="${WEBHOOK_URL}?pushkey=${WEBHOOK_KEY}&text=${content}"
            if command -v wget >/dev/null 2>&1; then wget -q -O /dev/null "$url" && send_result=0; elif command -v curl >/dev/null 2>&1; then curl -s -o /dev/null "$url" && send_result=0; fi
            ;;
        *) send_result=1 ;;
    esac
    if [ $send_result -eq 0 ]; then
        log_message "✓ 端口推送成功: $message"
    else
        log_message "✗ 端口推送失败: $message"
    fi
    return $send_result
}

# Simple lock to avoid concurrent cron runs
LOCK_FILE="$WORK_DIR/port_limit.lock"
acquire_lock() {
    ( set -o noclobber; echo $$ > "$LOCK_FILE" ) 2>/dev/null || return 1
    trap 'rm -f "$LOCK_FILE"; exit $?' INT TERM EXIT
    return 0
}
release_lock() {
    rm -f "$LOCK_FILE"
    trap - INT TERM EXIT
}

# 显示版本信息
if [ "$1" != "--cron" ]; then
    echo "-----------------------------------------------------"
    echo "$(date '+%Y-%m-%d %H:%M:%S') Port Traffic Limit v${SCRIPT_VERSION}"
    mkdir -p "$PORT_STATE_DIR"
fi

# 检查并安装jq
check_and_install_jq() {
    if ! command -v jq >/dev/null 2>&1; then
        printf "%sjq未安装，正在安装...\n" "${2}"
        opkg update
        opkg install jq
        if [ $? -ne 0 ]; then
            printf "%s无法安装jq，请手动安装\n" "${2}"
            return 1
        fi
    fi
    return 0
}

# 检查必要工具
check_required_tools() {
    local tools="iptables tc"
    local missing=""
    
    for tool in $tools; do
        if ! command -v $tool >/dev/null 2>&1; then
            missing="$missing $tool"
        fi
    done
    
    if [ -n "$missing" ]; then
        printf "%s缺少必要工具:$missing\n" "${2}"
        printf "%s正在安装...\n" "${2}"
        opkg update
        opkg install iptables tc kmod-sched iptables-mod-extra
        return $?
    fi
    
    check_and_install_jq
    return $?
}

# 初始化JSON配置文件
init_config_file() {
    mkdir -p "$WORK_DIR"
    if [ ! -f "$PORT_CONFIG_FILE" ]; then
        echo '{"ports":[]}' > "$PORT_CONFIG_FILE"
        printf "%s已创建配置文件: $PORT_CONFIG_FILE\n" "${2}"
    fi
}

# 读取机器配置
read_machine_config() {
    if [ -f "$MACHINE_CONFIG_FILE" ]; then
        . "$MACHINE_CONFIG_FILE"
        return 0
    else
        return 1
    fi
}

# 检查端口是否已配置
port_exists() {
    local port=$1
    if [ -f "$PORT_CONFIG_FILE" ]; then
        local count=$(cat "$PORT_CONFIG_FILE" | jq -r ".ports[] | select(.port == $port) | .port" | wc -l)
        [ "$count" -gt 0 ]
        return $?
    fi
    return 1
}

# 获取所有配置的端口
get_all_ports() {
    if [ -f "$PORT_CONFIG_FILE" ]; then
        cat "$PORT_CONFIG_FILE" | jq -r '.ports[].port'
    fi
}

# 添加端口配置
add_port_config() {
    local port=$1
    local description=$2
    local traffic_limit=$3
    local traffic_tolerance=$4
    local traffic_mode=$5
    local traffic_period=$6
    local period_start_day=$7
    local limit_speed=$8
    local main_interface=$9
    local limit_mode=${10}
    
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    
    # 创建新端口配置
    local new_port=$(cat <<EOF
{
  "port": $port,
  "description": "$description",
  "traffic_limit": $traffic_limit,
  "traffic_tolerance": $traffic_tolerance,
  "traffic_mode": "$traffic_mode",
  "traffic_period": "$traffic_period",
  "period_start_day": $period_start_day,
  "limit_speed": $limit_speed,
  "main_interface": "$main_interface",
  "limit_mode": "$limit_mode",
  "created_at": "$timestamp",
  "last_reset": "$(date '+%Y-%m-%d')"
}
EOF
)
    
    # 使用临时文件更新JSON
    local temp_file=$(mktemp)
    cat "$PORT_CONFIG_FILE" | jq ".ports += [$new_port]" > "$temp_file"
    mv "$temp_file" "$PORT_CONFIG_FILE"
    
    printf "%s端口 $port 配置已添加\n" "${2}"
}

# 删除端口配置
remove_port_config() {
    local port=$1
    
    # 清理iptables规则
    cleanup_port_iptables "$port"
    
    # 从JSON中删除
    local temp_file=$(mktemp)
    cat "$PORT_CONFIG_FILE" | jq ".ports = [.ports[] | select(.port != $port)]" > "$temp_file"
    mv "$temp_file" "$PORT_CONFIG_FILE"
    
    printf "%s端口 $port 配置已删除\n" "${2}"
}

# 设置iptables规则统计端口流量
setup_port_iptables() {
    local port=$1
    local interface=$2
    
    # 检查规则是否已存在
    if ! iptables -C INPUT -i "$interface" -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
        iptables -I INPUT -i "$interface" -p tcp --dport "$port" -j ACCEPT
    fi
    
    if ! iptables -C OUTPUT -o "$interface" -p tcp --sport "$port" -j ACCEPT 2>/dev/null; then
        iptables -I OUTPUT -o "$interface" -p tcp --sport "$port" -j ACCEPT
    fi
    
    # UDP规则
    if ! iptables -C INPUT -i "$interface" -p udp --dport "$port" -j ACCEPT 2>/dev/null; then
        iptables -I INPUT -i "$interface" -p udp --dport "$port" -j ACCEPT
    fi
    
    if ! iptables -C OUTPUT -o "$interface" -p udp --sport "$port" -j ACCEPT 2>/dev/null; then
        iptables -I OUTPUT -o "$interface" -p udp --sport "$port" -j ACCEPT
    fi
    
    log_message "端口 $port iptables规则已设置"
}

# 清理端口iptables规则
cleanup_port_iptables() {
    local port=$1
    
    # 删除所有相关规则
    iptables -D INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null
    iptables -D OUTPUT -p tcp --sport "$port" -j ACCEPT 2>/dev/null
    iptables -D INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null
    iptables -D OUTPUT -p udp --sport "$port" -j ACCEPT 2>/dev/null
    
    log_message "端口 $port iptables规则已清理"
}

# 获取端口流量使用（字节）
get_port_traffic_bytes() {
    local port=$1
    local traffic_mode=$2
    
    # 获取入站流量
    local rx_bytes=$(iptables -L INPUT -v -n -x 2>/dev/null | grep "dpt:$port" | awk '{sum+=$2} END {print sum+0}')
    # 获取出站流量
    local tx_bytes=$(iptables -L OUTPUT -v -n -x 2>/dev/null | grep "spt:$port" | awk '{sum+=$2} END {print sum+0}')
    
    local usage_bytes=0
    case $traffic_mode in
        outbound)
            usage_bytes=$tx_bytes
            ;;
        inbound)
            usage_bytes=$rx_bytes
            ;;
        total)
            usage_bytes=$(awk "BEGIN {print $rx_bytes + $tx_bytes}")
            ;;
        max)
            if [ $rx_bytes -gt $tx_bytes ]; then
                usage_bytes=$rx_bytes
            else
                usage_bytes=$tx_bytes
            fi
            ;;
    esac
    
    echo "$usage_bytes"
}

# 获取端口流量使用（GB）
get_port_traffic_gb() {
    local port=$1
    local traffic_mode=$2
    
    local bytes=$(get_port_traffic_bytes "$port" "$traffic_mode")
    # 转换为GB
    awk "BEGIN {printf \"%.3f\", $bytes/1024/1024/1024}"
}

# 应用端口TC限速
apply_port_tc_limit() {
    local port=$1
    local interface=$2
    local speed=$3
    
    # 创建端口过滤器，使用tc对特定端口限速
    # 需要先建立qdisc和class层次结构
    
    # 检查根qdisc是否存在
    if ! tc qdisc show dev "$interface" | grep -q "root"; then
        # 创建根HTB qdisc
        tc qdisc add dev "$interface" root handle 1: htb default 30 2>/dev/null
    fi
    
    # 为此端口创建class（使用端口号作为class id的一部分）
    local class_id="1:$(echo $port | tail -c 4)"  # 使用端口号后3位
    tc class add dev "$interface" parent 1: classid ${class_id} htb rate ${speed}kbit ceil ${speed}kbit 2>/dev/null
    
    # 添加过滤器匹配端口
    tc filter add dev "$interface" protocol ip parent 1: prio 1 u32 match ip sport ${port} 0xffff flowid ${class_id} 2>/dev/null
    tc filter add dev "$interface" protocol ip parent 1: prio 1 u32 match ip dport ${port} 0xffff flowid ${class_id} 2>/dev/null
    
    log_message "端口 $port 已应用TC限速: ${speed}kbit/s (class: ${class_id})"
}

# 阻断端口流量
block_port_traffic() {
    local port=$1
    
    # 使用iptables DROP规则阻断
    iptables -I INPUT -p tcp --dport "$port" -j DROP 2>/dev/null
    iptables -I OUTPUT -p tcp --sport "$port" -j DROP 2>/dev/null
    iptables -I INPUT -p udp --dport "$port" -j DROP 2>/dev/null
    iptables -I OUTPUT -p udp --sport "$port" -j DROP 2>/dev/null
    
    log_message "端口 $port 流量已阻断"
}

# 解除端口阻断
unblock_port_traffic() {
    local port=$1
    
    iptables -D INPUT -p tcp --dport "$port" -j DROP 2>/dev/null
    iptables -D OUTPUT -p tcp --sport "$port" -j DROP 2>/dev/null
    iptables -D INPUT -p udp --dport "$port" -j DROP 2>/dev/null
    iptables -D OUTPUT -p udp --sport "$port" -j DROP 2>/dev/null
    
    log_message "端口 $port 阻断已解除"
}

# 检查并重置端口计数器（周期重置）
check_and_reset_port_counters() {
    # 使用与主监控相同的周期ID逻辑
    if [ -f "$MACHINE_CONFIG_FILE" ]; then
        . "$MACHINE_CONFIG_FILE"
        
        local traffic_period="${TRAFFIC_PERIOD:-monthly}"
        local period_id=""
        
        case "$traffic_period" in
            daily)
                period_id=$(date +%Y%m%d)
                ;;
            monthly)
                # 与主脚本对齐：锚定 PERIOD_START_DAY 的周期ID（YYYY-MM-SD）
                local y=$(date +%Y)
                local m=$(date +%m)
                local d=$(date +%d | sed 's/^0*//')
                local sd=${PERIOD_START_DAY:-1}
                if [ "$d" -lt "$sd" ]; then
                    if [ "$m" -eq 01 ]; then y=$((y-1)); m=12; else m=$(printf "%02d" $((10#$m-1))); fi
                fi
                period_id=$(printf "%04d-%02d-%02d" "$y" "$m" "$sd")
                ;;
            yearly)
                period_id=$(date +%Y)
                ;;
        esac
        
        local last_port_period_file="$WORK_DIR/.last_port_period"
        local last_period_id=""
        [ -f "$last_port_period_file" ] && last_period_id=$(cat "$last_port_period_file")
        
        if [ "$period_id" != "$last_period_id" ]; then
            log_message "检测到周期变更 ($last_period_id -> $period_id)，重置所有端口计数器"
            
            # 清理所有端口的iptables规则并重新初始化
            local ports=$(get_all_ports)
            for port in $ports; do
                cleanup_port_iptables "$port"
                local config=$(cat "$PORT_CONFIG_FILE" | jq -r ".ports[] | select(.port == $port)")
                local main_interface=$(echo "$config" | jq -r '.main_interface')
                [ -n "$main_interface" ] && [ "$main_interface" != "null" ] && setup_port_iptables "$port" "$main_interface"
            done
            # 清零计数器，确保新周期端口统计从0开始
            iptables -Z INPUT 2>/dev/null || true
            iptables -Z OUTPUT 2>/dev/null || true
            iptables -Z FORWARD 2>/dev/null || true
            
            echo "$period_id" > "$last_port_period_file"
            log_message "端口计数器已重置并清零，新周期: $period_id"
        fi
    fi
}

# 监控端口流量
monitor_port_traffic() {
    local port=$1
    
    # 读取端口配置
    local config=$(cat "$PORT_CONFIG_FILE" | jq -r ".ports[] | select(.port == $port)")
    
    if [ -z "$config" ]; then
        log_message "端口 $port 配置不存在"
        return 1
    fi
    
    local traffic_limit=$(echo "$config" | jq -r '.traffic_limit')
    local traffic_tolerance=$(echo "$config" | jq -r '.traffic_tolerance')
    local traffic_mode=$(echo "$config" | jq -r '.traffic_mode')
    local limit_mode=$(echo "$config" | jq -r '.limit_mode')
    local limit_speed=$(echo "$config" | jq -r '.limit_speed')
    local main_interface=$(echo "$config" | jq -r '.main_interface')
    
    # 获取当前使用量
    local current_usage=$(get_port_traffic_gb "$port" "$traffic_mode")
    local limit_threshold=$(awk "BEGIN {print $traffic_limit - $traffic_tolerance}")
    
    log_message "端口 $port 流量: ${current_usage}GB / ${traffic_limit}GB"
    local cu2=$(awk "BEGIN {printf \"%.2f\", $current_usage}")
    local tl2=$(awk "BEGIN {printf \"%.2f\", $traffic_limit}")
    local p2=$(awk "BEGIN { if ($traffic_limit>0) printf \"%.2f\", ($current_usage/$traffic_limit)*100; else printf \"0.00\"}")
    local warn_flag="$PORT_STATE_DIR/port_${port}_warn"
    local limited_flag="$PORT_STATE_DIR/port_${port}_limited"
    local blocked_flag="$PORT_STATE_DIR/port_${port}_blocked"

    # 加载消息前缀（如有）
    [ -f "$MACHINE_CONFIG_FILE" ] && . "$MACHINE_CONFIG_FILE"
    MSG_PREFIX_WARNING=${MSG_PREFIX_WARNING:-[流量警告]}
    MSG_PREFIX_ACTION=${MSG_PREFIX_ACTION:-[流量]}
    MSG_PREFIX_CRITICAL=${MSG_PREFIX_CRITICAL:-[流量严重警告]}
    
    # 检查是否超限
    if [ $(awk "BEGIN {print ($current_usage >= $limit_threshold) ? 1 : 0}") -eq 1 ]; then
        log_message "端口 $port 警告：流量接近限制！"
        if [ ! -f "$warn_flag" ]; then
            if send_webhook_port "${MSG_PREFIX_WARNING} 端口${port} 接近限制 | 已用: ${cu2}GB/${tl2}GB (${p2}%)"; then
                : > "$warn_flag"
            fi
        fi
        
        if [ "$limit_mode" = "tc" ]; then
            apply_port_tc_limit "$port" "$main_interface" "$limit_speed"
            if [ ! -f "$limited_flag" ]; then
                if send_webhook_port "${MSG_PREFIX_ACTION} 端口${port} 已应用限速: ${limit_speed}kbit/s | 已用: ${cu2}GB/${tl2}GB (${p2}%)"; then
                    : > "$limited_flag"
                fi
            fi
        elif [ "$limit_mode" = "block" ]; then
            if [ $(awk "BEGIN {print ($current_usage >= $traffic_limit) ? 1 : 0}") -eq 1 ]; then
                block_port_traffic "$port"
                if [ ! -f "$blocked_flag" ]; then
                    if send_webhook_port "${MSG_PREFIX_CRITICAL} 端口${port} 已达上限，已阻断 | 已用: ${cu2}GB/${tl2}GB (${p2}%)"; then
                        : > "$blocked_flag"
                    fi
                fi
            fi
        fi
    else
        # 未超限，清理状态标记；阻断模式确保没有限制
        rm -f "$warn_flag" "$limited_flag" "$blocked_flag" 2>/dev/null
        if [ "$limit_mode" = "block" ]; then
            unblock_port_traffic "$port"
        fi
    fi
}

# 监控所有配置的端口
monitor_all_ports() {
    log_message "开始监控所有端口流量..."
    
    # 首先检查是否需要重置计数器
    check_and_reset_port_counters
    
    local ports=$(get_all_ports)
    
    for port in $ports; do
        monitor_port_traffic "$port"
    done
    
    log_message "端口流量监控完成"
}

# 交互式添加端口
interactive_add_port() {
    printf "%s=== 添加端口流量限制 ===\n" "${2}"
    echo ""
    
    # 输入端口号
    read -p "请输入端口号 (1-65535): " port
    
    # 验证端口号
    if ! echo "$port" | grep -qE '^[0-9]+$' || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        printf "%s无效的端口号\n" "${2}"
        return 1
    fi
    
    # 检查是否已存在
    if port_exists "$port"; then
        printf "%s端口 $port 已配置\n" "${2}"
        read -p "是否要重新配置? (y/N): " confirm
        if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
            return 0
        fi
        remove_port_config "$port"
    fi
    
    # 输入描述
    read -p "端口描述: " description
    description=${description:-"Port $port"}
    
    # 输入流量限制
    read -p "流量限制 (GB): " traffic_limit
    if ! echo "$traffic_limit" | grep -qE '^[0-9]+\.?[0-9]*$'; then
        printf "%s无效的流量限制\n" "${2}"
        return 1
    fi
    
    # 输入容错范围
    read -p "容错范围 (GB, 默认${traffic_limit}的10%): " traffic_tolerance
    traffic_tolerance=${traffic_tolerance:-$(awk "BEGIN {printf \"%.2f\", $traffic_limit * 0.1}")}
    
    # 检查是否有机器配置
    local has_machine_config=0
    if read_machine_config; then
        has_machine_config=1
        echo ""
        printf "%s检测到机器流量配置：\n" "${2}"
        echo "  统计模式: $TRAFFIC_MODE"
        echo "  统计周期: $TRAFFIC_PERIOD"
        echo "  周期起始日: $PERIOD_START_DAY"
        echo "  主要接口: $MAIN_INTERFACE"
        echo "  限制模式: $LIMIT_MODE"
        echo "  限速值: $LIMIT_SPEED kbit/s"
        echo ""
        read -p "是否使用机器配置? (Y/n): " use_machine
        
        if [ "$use_machine" != "n" ] && [ "$use_machine" != "N" ]; then
            # 使用机器配置
            traffic_mode=$TRAFFIC_MODE
            traffic_period=$TRAFFIC_PERIOD
            period_start_day=$PERIOD_START_DAY
            limit_speed=$LIMIT_SPEED
            main_interface=$MAIN_INTERFACE
            limit_mode=$LIMIT_MODE
        else
            # 自定义配置
            interactive_port_config
        fi
    else
        # 没有机器配置，需要自定义
        printf "%s未检测到机器配置，需要自定义端口配置\n" "${2}"
        interactive_port_config
    fi
    
    # 添加配置
    add_port_config "$port" "$description" "$traffic_limit" "$traffic_tolerance" \
        "$traffic_mode" "$traffic_period" "$period_start_day" "$limit_speed" \
        "$main_interface" "$limit_mode"
    
    # 设置iptables规则
    setup_port_iptables "$port" "$main_interface"
    
    # 设置cron任务
    setup_port_cron
    
    echo ""
    printf "%s端口 $port 配置完成！\n" "${2}"
}

# 交互式端口配置
interactive_port_config() {
    # 流量统计模式
    echo ""
    echo "选择流量统计模式:"
    echo "1) outbound - 仅出站"
    echo "2) inbound - 仅入站"
    echo "3) total - 总计"
    echo "4) max - 最大值"
    read -p "请选择 (1-4): " mode_choice
    
    case $mode_choice in
        1) traffic_mode="outbound" ;;
        2) traffic_mode="inbound" ;;
        3) traffic_mode="total" ;;
        4) traffic_mode="max" ;;
        *) traffic_mode="total" ;;
    esac
    
    # 统计周期
    echo ""
    echo "选择统计周期:"
    echo "1) monthly - 月度"
    echo "2) quarterly - 季度"
    echo "3) yearly - 年度"
    read -p "请选择 (1-3): " period_choice
    
    case $period_choice in
        1) traffic_period="monthly" ;;
        2) traffic_period="quarterly" ;;
        3) traffic_period="yearly" ;;
        *) traffic_period="monthly" ;;
    esac
    
    # 周期起始日
    read -p "周期起始日 (1-28, 默认1): " period_start_day
    period_start_day=${period_start_day:-1}
    
    # 网络接口
    local detected_interface=$(ip route | grep default | awk '{print $5}' | head -n 1)
    read -p "网络接口 (默认$detected_interface): " main_interface
    main_interface=${main_interface:-$detected_interface}
    
    # 限制模式
    echo ""
    echo "选择限制模式:"
    echo "1) tc - TC限速"
    echo "2) block - 阻断流量"
    read -p "请选择 (1-2): " limit_choice
    
    case $limit_choice in
        1) 
            limit_mode="tc"
            read -p "限速值 (kbit/s, 默认20): " limit_speed
            limit_speed=${limit_speed:-20}
            ;;
        2) 
            limit_mode="block"
            limit_speed=0
            ;;
        *)
            limit_mode="tc"
            limit_speed=20
            ;;
    esac
}

# 设置端口监控cron任务
setup_port_cron() {
    local cron_job="* * * * * $PORT_SCRIPT_PATH --cron"
    
    # 检查是否已存在
    if ! grep -q "$PORT_SCRIPT_PATH" /etc/crontabs/root 2>/dev/null; then
        echo "$cron_job" >> /etc/crontabs/root
        /etc/init.d/cron restart
        log_message "端口监控定时任务已添加"
    fi
}

# 列出所有端口配置
list_ports() {
    printf "%s=== 已配置的端口 ===\n" "${2}"
    echo ""
    
    if [ ! -f "$PORT_CONFIG_FILE" ]; then
        echo "尚无端口配置"
        return
    fi
    
    local ports=$(get_all_ports)
    
    if [ -z "$ports" ]; then
        echo "尚无端口配置"
        return
    fi
    
    for port in $ports; do
        local config=$(cat "$PORT_CONFIG_FILE" | jq -r ".ports[] | select(.port == $port)")
        local description=$(echo "$config" | jq -r '.description')
        local traffic_limit=$(echo "$config" | jq -r '.traffic_limit')
        local limit_mode=$(echo "$config" | jq -r '.limit_mode')
        
        local current_usage=$(get_port_traffic_gb "$port" "total")
        local percentage=$(awk "BEGIN {printf \"%.1f\", ($current_usage / $traffic_limit) * 100}")
        
        echo "${GREEN}端口 $port${NC} - $description"
        echo "  流量: ${current_usage}GB / ${traffic_limit}GB ($percentage%)"
        echo "  模式: $limit_mode"
        echo ""
    done
}

# 主菜单
show_menu() {
    clear
    echo "=================================="
    echo "  端口流量限制管理"
    echo "  版本: $SCRIPT_VERSION"
    echo "=================================="
    echo ""
    echo "1. 添加端口配置"
    echo "2. 删除端口配置"
    echo "3. 查看所有端口"
    echo "4. 查看端口流量"
    echo "5. 手动监控一次"
    echo "0. 退出"
    echo ""
}

# 主程序
main() {
    # 创建目录
    mkdir -p "$WORK_DIR"
    
    # 检查工具
    check_required_tools
    
    # 初始化配置文件
    init_config_file
    
    # 检查参数
    case "$1" in
        --cron)
            # cron模式，监控所有端口
            monitor_all_ports
            ;;
        --add)
            # 添加端口
            interactive_add_port
            ;;
        --remove)
            # 删除端口
            if [ -n "$2" ]; then
                remove_port_config "$2"
            else
                read -p "请输入要删除的端口号: " port
                if [ -n "$port" ]; then
                    remove_port_config "$port"
                fi
            fi
            ;;
        --list)
            # 列出端口
            list_ports
            ;;
        *)
            # 交互式菜单
            while true; do
                show_menu
                read -p "请选择操作 [0-5]: " choice
                
                case $choice in
                    1) interactive_add_port; read -p "按回车继续..." ;;
                    2) 
                        read -p "请输入要删除的端口号: " port
                        if [ -n "$port" ]; then
                            remove_port_config "$port"
                        fi
                        read -p "按回车继续..."
                        ;;
                    3) list_ports; read -p "按回车继续..." ;;
                    4) 
                        sh "$WORK_DIR/view_port_traffic.sh" 2>/dev/null || echo "查看脚本未安装"
                        read -p "按回车继续..."
                        ;;
                    5) monitor_all_ports; list_ports; read -p "按回车继续..." ;;
                    0) echo "退出"; break ;;
                    *) echo "无效选择"; sleep 1 ;;
                esac
            done
            ;;
    esac
}

# 执行主程序
main "$@"
