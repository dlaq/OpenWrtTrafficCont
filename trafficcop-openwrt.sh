#!/bin/sh

# TrafficCop for OpenWrt - 智能流量监控与限制脚本
# OpenWrt移植版本 v1.0.0
# 从原版本 1.0.84 改编

# 设置 PATH 确保能找到所有命令
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# 运行于当前目录
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="$SCRIPT_DIR"
CONFIG_FILE="$WORK_DIR/config.txt"
LOG_FILE="$WORK_DIR/trafficcop.log"
SCRIPT_PATH="$WORK_DIR/trafficcop-openwrt.sh"
LOCK_FILE="$WORK_DIR/trafficcop.lock"

# 可选时区（从配置TIMEZONE加载），默认跟随系统时间（不强制修改TZ）
[ -n "$TIMEZONE" ] && export TZ="$TIMEZONE"

# 简单锁避免并发
acquire_lock() {
    ( set -o noclobber; echo $$ > "$LOCK_FILE" ) 2>/dev/null || return 1
    trap 'rm -f "$LOCK_FILE"; exit $?' INT TERM EXIT
    return 0
}
release_lock() {
    rm -f "$LOCK_FILE"
    trap - INT TERM EXIT
}

# 日志函数 - 只记录到文件，避免logger参数错误
log_message() {
    local msg="$1"
    local timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    # : >1MB
    if [ -f "$LOG_FILE" ] && [ "$(wc -c <"$LOG_FILE" 2>/dev/null)" -gt 1048576 ]; then
        : > "$LOG_FILE"
    fi
    echo "$timestamp $msg" >> "$LOG_FILE"
}

# 显示版本信息（只在非cron模式）
if [ "$1" != "--cron" ] && [ "$1" != "--run" ]; then
    echo "-----------------------------------------------------"
    echo "TrafficCop for OpenWrt v1.0.0 (基于原版 1.0.84)"
    echo "-----------------------------------------------------"
fi

# 在脚本开始时杀死所有其他实例
kill_other_instances() {
    local current_pid=$$
    local script_name=$(basename "$0")
    for pid in $(ps | grep "$script_name" | grep -v grep | awk '{print $1}'); do
        if [ "$pid" != "$current_pid" ]; then
            log_message "终止其他脚本实例 (PID: $pid)"
            kill $pid 2>/dev/null
        fi
    done
}

# 迁移旧文件（如果存在）
migrate_files() {
    # 创建新的工作目录
    mkdir -p "$WORK_DIR"
    mkdir -p /var/log

    # 仅首次迁移，避免重复追加历史日志
    local migrate_mark="$WORK_DIR/.migrated"
    if [ -f "$migrate_mark" ]; then
        return 0
    fi
    
    # 迁移配置文件（从原Debian版本路径）
    if [ -f "/root/TrafficCop/traffic_monitor_config.txt" ]; then
        mv "/root/TrafficCop/traffic_monitor_config.txt" "$CONFIG_FILE" 2>/dev/null || cp "/root/TrafficCop/traffic_monitor_config.txt" "$CONFIG_FILE"
        log_message "已从 /root/TrafficCop 迁移配置文件"
    fi
    
    # 迁移日志文件（移动或仅追加一次）
    if [ -f "/root/TrafficCop/traffic_monitor.log" ]; then
        cat "/root/TrafficCop/traffic_monitor.log" >> "$LOG_FILE"
        rm -f "/root/TrafficCop/traffic_monitor.log" 2>/dev/null
        log_message "已从 /root/TrafficCop 迁移日志文件"
    fi
    
    log_message "文件迁移完成，工作目录: $WORK_DIR"
    touch "$migrate_mark"
}

# OpenWrt包安装检查和安装 - 使用opkg替代apt-get
check_and_install_packages() {
    log_message "检查必需的软件包..."
    
    local need_install=0
    local missing_packages=""
    
    # 检查vnstat
    if ! opkg list-installed | grep -q "^vnstat "; then
        log_message "vnstat 未安装"
        missing_packages="$missing_packages vnstat"
        need_install=1
    fi
    
    # 检查jq
    if ! opkg list-installed | grep -q "^jq "; then
        log_message "jq 未安装"
        missing_packages="$missing_packages jq"
        need_install=1
    fi
    
    # 检查tc命令（来自tc-bpf或tc-tiny包）
    if ! command -v tc >/dev/null 2>&1; then
        if ! opkg list-installed | grep -q "^tc-bpf " && ! opkg list-installed | grep -q "^tc-tiny "; then
            log_message "tc 未安装"
            missing_packages="$missing_packages tc-bpf"
            need_install=1
        fi
    fi
    
    # 检查iptables命令（来自iptables-nft包）
    if ! command -v iptables >/dev/null 2>&1; then
        if ! opkg list-installed | grep -q "^iptables-nft "; then
            log_message "iptables 未安装"
            missing_packages="$missing_packages iptables-nft"
            need_install=1
        fi
    fi
    
    # 如果需要安装，执行安装
    if [ $need_install -eq 1 ]; then
        log_message "正在更新软件包列表..."
        if ! opkg update; then
            log_message "更新软件包列表失败，请检查网络连接"
            return 1
        fi
        
        log_message "正在安装缺失的软件包:$missing_packages"
        for package in $missing_packages; do
            log_message "正在安装 $package..."
            if opkg install "$package" 2>&1 | tee -a "$LOG_FILE"; then
                log_message "$package 安装成功"
            else
                log_message "$package 安装失败"
            fi
        done
    fi
    
    log_message "所有必要的软件包检查完成"
    
    # 验证 tc 命令是否可用
    if ! command -v tc >/dev/null 2>&1; then
        log_message "警告：'tc' 命令不可用，可能影响限速功能"
    fi
    
    # 获取 vnstat 版本
    local vnstat_version=$(vnstat --version 2>&1 | head -n 1)
    log_message "vnstat 版本: $vnstat_version"
    log_message "当前配置: MODE=$TRAFFIC_MODE PERIOD=$TRAFFIC_PERIOD LIMIT=$TRAFFIC_LIMIT TOL=$TRAFFIC_TOLERANCE MAIN_IF=$MAIN_INTERFACE LIMIT_MODE=$LIMIT_MODE SPEED=$LIMIT_SPEED"
    
    # 获取主要网络接口
    local main_interface=$(ip route | grep default | awk '{print $5}' | head -n 1)
    log_message "主要网络接口: $main_interface"
    
    # 注意：仅在 --install/--config 时初始化 vnstat，避免运行期意外重置数据库
    if [ -n "$main_interface" ]; then
        case "$1" in
            --install|--config)
                vnstat -u -i "$main_interface" >/dev/null 2>&1 || vnstat -i "$main_interface" >/dev/null 2>&1
                [ -x /etc/init.d/vnstat ] && { /etc/init.d/vnstat enable >/dev/null 2>&1; /etc/init.d/vnstat start >/dev/null 2>&1; }
                log_message "vnstat 数据库/服务已就绪"
                ;;
            *) : ;; # --run 不触碰 vnstat 数据库
        esac
    fi
}

# 检查配置和定时任务 - OpenWrt使用/etc/crontabs/root
check_existing_setup() {
    if [ -s "$CONFIG_FILE" ]; then  
        . "$CONFIG_FILE"
        log_message "配置已存在"
        # OpenWrt cron配置在 /etc/crontabs/root
        if grep -q "$SCRIPT_PATH" /etc/crontabs/root 2>/dev/null; then
            log_message "定时任务已在执行"
        else
            log_message "警告：定时任务未找到，可能需要重新设置"
        fi
        return 0
    else
        return 1
    fi
}

# 读取配置
read_config() {
    if [ -f "$CONFIG_FILE" ]; then
        # 清空之前的变量，确保重新加载
        unset TRAFFIC_MODE TRAFFIC_PERIOD TRAFFIC_LIMIT TRAFFIC_TOLERANCE
        unset LIMIT_MODE LIMIT_SPEED MAIN_INTERFACE PERIOD_START_DAY
        unset WEBHOOK_ENABLED WEBHOOK_URL WEBHOOK_KEY WEBHOOK_TYPE BARK_DEVICE_KEY
        unset DAILY_REPORT_ENABLED DAILY_REPORT_TIME
        unset ALERT_30_SENT ALERT_50_SENT ALERT_70_SENT ALERT_90_SENT
        unset ALERT_LIMIT_STARTED LIMIT_ACTIVE LAST_PERIOD_ID
        
        # 加载配置文件
        . "$CONFIG_FILE"
        
        # 设置默认值（如果配置文件中没有）
        WEBHOOK_ENABLED=${WEBHOOK_ENABLED:-false}
        WEBHOOK_TYPE=${WEBHOOK_TYPE:-pushdeer}
        ALERT_30_SENT=${ALERT_30_SENT:-false}
        ALERT_50_SENT=${ALERT_50_SENT:-false}
        ALERT_70_SENT=${ALERT_70_SENT:-false}
        ALERT_90_SENT=${ALERT_90_SENT:-false}
        LIMIT_ACTIVE=${LIMIT_ACTIVE:-false}
        
        [ -n "$TIMEZONE" ] && export TZ="$TIMEZONE"
        return 0
    else
        return 1
    fi
}

# 写入配置
write_config() {
    cat > "$CONFIG_FILE" << EOF
TRAFFIC_MODE=$TRAFFIC_MODE
TRAFFIC_PERIOD=$TRAFFIC_PERIOD
PERIOD_START_DAY=${PERIOD_START_DAY:-1}
TRAFFIC_LIMIT=$TRAFFIC_LIMIT
TRAFFIC_TOLERANCE=$TRAFFIC_TOLERANCE
LIMIT_SPEED=${LIMIT_SPEED:-20}
MAIN_INTERFACE=$MAIN_INTERFACE
LIMIT_MODE=$LIMIT_MODE
WEBHOOK_TYPE=${WEBHOOK_TYPE:-none}
WEBHOOK_URL=${WEBHOOK_URL}
WEBHOOK_KEY=${WEBHOOK_KEY}
WEBHOOK_ENABLED=${WEBHOOK_ENABLED:-false}
BARK_DEVICE_KEY=${BARK_DEVICE_KEY}
DAILY_REPORT_ENABLED=${DAILY_REPORT_ENABLED:-false}
DAILY_REPORT_TIME=${DAILY_REPORT_TIME:-08:00}
ALERT_30_SENT=${ALERT_30_SENT:-false}
ALERT_50_SENT=${ALERT_50_SENT:-false}
ALERT_70_SENT=${ALERT_70_SENT:-false}
ALERT_90_SENT=${ALERT_90_SENT:-false}
LIMIT_ACTIVE=${LIMIT_ACTIVE:-false}
LAST_PERIOD_ID=${LAST_PERIOD_ID}
MSG_PREFIX_INFO=${MSG_PREFIX_INFO:-[流量提醒]}
MSG_PREFIX_WARNING=${MSG_PREFIX_WARNING:-[流量警告]}
MSG_PREFIX_CRITICAL=${MSG_PREFIX_CRITICAL:-[流量严重警告]}
MSG_PREFIX_ACTION=${MSG_PREFIX_ACTION:-[流量]}
MSG_PREFIX_DAILY=${MSG_PREFIX_DAILY:-[流量每日报告]}
EOF
    log_message "配置已更新"
}

# 显示当前配置
show_current_config() {
    log_message "当前配置:"
    log_message "流量统计模式: $TRAFFIC_MODE"
    log_message "流量统计周期: $TRAFFIC_PERIOD"
    log_message "周期起始日: ${PERIOD_START_DAY:-1}"
    log_message "流量限制: $TRAFFIC_LIMIT GB"
    log_message "容错范围: $TRAFFIC_TOLERANCE GB"
    log_message "限速: ${LIMIT_SPEED:-20} kbit/s"
    log_message "主要网络接口: $MAIN_INTERFACE"
    log_message "限制模式: $LIMIT_MODE"
    log_message "Webhook推送: ${WEBHOOK_ENABLED:-未启用}"
}

# Webhook推送函数 - 修复：正确判断是否已配置推送服务
send_webhook() {
    local message="$1"
    # 保留原始换行，按推送类型内部编码
    message="$message"
    
    # 如果config里的前缀为空，使用默认值
    MSG_PREFIX_INFO=${MSG_PREFIX_INFO:-[TrafficCop提醒]}
    MSG_PREFIX_WARNING=${MSG_PREFIX_WARNING:-[TrafficCop警告]}
    MSG_PREFIX_CRITICAL=${MSG_PREFIX_CRITICAL:-[TrafficCop严重警告]}
    MSG_PREFIX_ACTION=${MSG_PREFIX_ACTION:-[TrafficCop]}
    MSG_PREFIX_DAILY=${MSG_PREFIX_DAILY:-[TrafficCop每日报告]}
    
    # 修复：检查WEBHOOK_ENABLED（如果这个变量为false则认为未启用）
    # 检查是否启用webhook - 必须配置WEBHOOK_TYPE且不为空，且WEBHOOK_ENABLED不为false
    if [ "$WEBHOOK_ENABLED" = "false" ] || [ -z "$WEBHOOK_TYPE" ] || [ "$WEBHOOK_TYPE" = "none" ]; then
        log_message "推送服务未启用，跳过推送: $message"
        return 1
    fi
    
    # Bark需要BARK_DEVICE_KEY或WEBHOOK_KEY
    if [ "$WEBHOOK_TYPE" = "bark" ]; then
        if [ -z "$BARK_DEVICE_KEY" ] && [ -z "$WEBHOOK_KEY" ]; then
            log_message "Bark未配置Device Key，跳过推送: $message"
            return 1
        fi
    fi
    
    # PushDeer需要WEBHOOK_URL和WEBHOOK_KEY
    if [ "$WEBHOOK_TYPE" = "pushdeer" ]; then
        if [ -z "$WEBHOOK_URL" ] || [ -z "$WEBHOOK_KEY" ]; then
            log_message "PushDeer未配置URL或KEY，跳过推送: $message"
            return 1
        fi
    fi
    
    # URL编码函数
    url_encode() {
        echo "$1" | sed ':a;N;$!ba;s/\r//g' | sed \
            -e 's/%/%25/g' \
            -e 's/ /%20/g' \
            -e 's/!/%21/g' \
            -e 's/"/%22/g' \
            -e 's/#/%23/g' \
            -e 's/\$/%24/g' \
            -e 's/&/%26/g' \
            -e 's/(/%28/g' \
            -e 's/)/%29/g' \
            -e 's/\*/%2A/g' \
            -e 's/+/%2B/g' \
            -e 's/,/%2C/g' \
            -e 's/\//%2F/g' \
            -e 's/:/%3A/g' \
            -e 's/;/%3B/g' \
            -e 's/=/%3D/g' \
            -e 's/?/%3F/g' \
            -e 's/@/%40/g' \
            -e 's/\[/%5B/g' \
            -e 's/\\/%5C/g' \
            -e 's/\]/%5D/g' \
            -e 's/\n/%0A/g'
    }
    
    # 根据推送类型构建URL
    local full_url=""
    local webhook_type="${WEBHOOK_TYPE:-pushdeer}"
    
    case "$webhook_type" in
        bark)
            # Bark推送 - API: {server}/{device_key}/{title}/{content}
            if [ -z "$BARK_DEVICE_KEY" ] && [ -z "$WEBHOOK_KEY" ]; then
                log_message "Bark未正确配置 (Device Key为空)"
                return 1
            fi
            
            local device_key="${BARK_DEVICE_KEY:-$WEBHOOK_KEY}"
            # 读取个性化Bark推送配置（可选）
            local push_conf="$WORK_DIR/push_config.txt"
            [ -f "$push_conf" ] && . "$push_conf"
            local bark_title="${BARK_TITLE:-流量}"
            local bark_sound="${BARK_SOUND:-alarm}"
            local bark_group="${BARK_GROUP:-流量}"
            local bark_icon="${BARK_ICON}"
            
            local encoded_title=$(url_encode "$bark_title")
            local encoded_msg=$(url_encode "$message")
            local encoded_group=$(url_encode "$bark_group")
            local icon_param=""
            if [ -n "$bark_icon" ]; then
                local encoded_icon=$(url_encode "$bark_icon")
                icon_param="&icon=${encoded_icon}"
            fi
            
            # 支持自定义Bark服务器
            local bark_server="${WEBHOOK_URL:-https://api.day.app}"
            bark_server=$(echo "$bark_server" | sed 's:/*$::')
            
            # Bark URL: {server}/key/title/content?sound=...&group=...&icon=...
            full_url="${bark_server}/${device_key}/${encoded_title}/${encoded_msg}?sound=${bark_sound}&group=${encoded_group}${icon_param}"
            log_message "发送Bark推送: $message (服务器: $bark_server)"
            ;;
            
        pushdeer|*)
            # PushDeer推送（默认）
            if [ -z "$WEBHOOK_URL" ] || [ -z "$WEBHOOK_KEY" ]; then
                log_message "PushDeer未正确配置 (URL或KEY为空)"
                return 1
            fi
            
            local encoded_msg=$(url_encode "$message")
            full_url="${WEBHOOK_URL}?pushkey=${WEBHOOK_KEY}&text=${encoded_msg}"
            log_message "发送PushDeer推送: $message"
            ;;
    esac
    
    # 使用wget或curl发送
    local send_result=1
    if command -v wget >/dev/null 2>&1; then
        if wget -q -O /dev/null "$full_url" 2>>"$LOG_FILE"; then
            send_result=0
        fi
    elif command -v curl >/dev/null 2>&1; then
        if curl -s -o /dev/null "$full_url" 2>>"$LOG_FILE"; then
            send_result=0
        fi
    else
        log_message "错误：未找到wget或curl命令"
        return 1
    fi
    
    if [ $send_result -eq 0 ]; then
        log_message "✓ 推送成功"
    else
        log_message "✗ 推送失败"
    fi
    
    return $send_result
}

# 检测主要网络接口
get_main_interface() {
    # OpenWrt通常使用br-lan, eth0, eth1等
    local interface=$(ip route | grep default | awk '{print $5}' | head -n 1)
    
    if [ -z "$interface" ]; then
        # 如果没有默认路由，尝试常见接口
        for iface in br-lan eth0 eth1 wan; do
            if ip link show $iface >/dev/null 2>&1; then
                interface=$iface
                break
            fi
        done
    fi
    
    echo "$interface"
}

# 获取流量统计 - 适配vnstat JSON输出
get_traffic_usage() {
    local mode=$1
    local period=$2
    local interface=$3
    local start_day=${4:-1}
    
    local current_day=$(date +%d | sed 's/^0*//')
    local vnstat_json=""
    
    # 根据周期类型获取vnstat数据
    case $period in
        monthly)
            # 
            local y=$(date +%Y)
            local m=$(date +%m | sed 's/^0*//')
            local sd=$start_day
            local py=$y
            local pm=$m
            if [ "$current_day" -lt "$sd" ]; then
                if [ "$m" -eq 1 ]; then py=$((y-1)); pm=12; else pm=$((m-1)); fi
            fi
            local start_year=$py
            local start_month=$pm
            local start_day_num=$sd
            vnstat_json=$(vnstat -i "$interface" --json d)
            rx=$(echo "$vnstat_json" | jq -r --argjson sy "$start_year" --argjson sm "$start_month" --argjson sd "$start_day_num" '
                [ .interfaces[0].traffic.days[]
                  | select((.date.year > $sy)
                           or (.date.year == $sy and .date.month > $sm)
                           or (.date.year == $sy and .date.month == $sm and .date.day >= $sd))
                  | .rx ] | add // 0')
            tx=$(echo "$vnstat_json" | jq -r --argjson sy "$start_year" --argjson sm "$start_month" --argjson sd "$start_day_num" '
                [ .interfaces[0].traffic.days[]
                  | select((.date.year > $sy)
                           or (.date.year == $sy and .date.month > $sm)
                           or (.date.year == $sy and .date.month == $sm and .date.day >= $sd))
                  | .tx ] | add // 0')
            ;;
        quarterly)
            vnstat_json=$(vnstat -i "$interface" --json m)
            rx=$(echo "$vnstat_json" | jq -r '(.interfaces[0].traffic.months | (.[-1], .[-2], .[-3]) | map(select(.!=null)) | map(.rx) | add) // 0')
            tx=$(echo "$vnstat_json" | jq -r '(.interfaces[0].traffic.months | (.[-1], .[-2], .[-3]) | map(select(.!=null)) | map(.tx) | add) // 0')
            ;;
        yearly)
            vnstat_json=$(vnstat -i "$interface" --json y)
            rx=$(echo "$vnstat_json" | jq -r 'if (.interfaces[0].traffic.years|length)>0 then .interfaces[0].traffic.years[(.interfaces[0].traffic.years|length)-1].rx else 0 end')
            tx=$(echo "$vnstat_json" | jq -r 'if (.interfaces[0].traffic.years|length)>0 then .interfaces[0].traffic.years[(.interfaces[0].traffic.years|length)-1].tx else 0 end')
            ;;
        *)
            log_message "错误：未知的周期类型 $period"
            return 1
            ;;
    esac
    
    # 转换为GB，使用awk替代bc
    # vnstat monthly/yearly values are in KiB; convert KiB -> GiB by dividing by 1048576
    local rx_gb=$(awk "BEGIN {printf \"%.6f\", $rx / 1048576}")
    local tx_gb=$(awk "BEGIN {printf \"%.6f\", $tx / 1048576}")
    
    # 根据模式返回
    case $mode in
        outbound)
            echo "$tx_gb"
            ;;
        inbound)
            echo "$rx_gb"
            ;;
        total)
            awk "BEGIN {printf \"%.6f\", $rx_gb + $tx_gb}"
            ;;
        max)
            if [ $(awk "BEGIN {print ($rx_gb > $tx_gb) ? 1 : 0}") -eq 1 ]; then
                echo "$rx_gb"
            else
                echo "$tx_gb"
            fi
            ;;
        *)
            echo "0"
            ;;
    esac
}

# TC限速函数
apply_tc_limit() {
    local interface=$1
    local speed=$2
    
    # 清除现有规则（若不存在则忽略）
    tc qdisc del dev "$interface" root 2>/dev/null
    
    # 应用新限速
    if tc qdisc add dev "$interface" root tbf rate "${speed}kbit" burst 32kbit latency 400ms; then
        log_message "已对接口 $interface 应用 ${speed}kbit/s 限速"
    fi
}

# 移除TC限速
remove_tc_limit() {
    local interface=$1
    if tc qdisc del dev "$interface" root 2>/dev/null; then
        log_message "已移除接口 $interface 的限速"
    fi
}

# 关机模式（OpenWrt可能不支持poweroff，使用halt或reboot）
shutdown_system() {
    log_message "流量超限，准备关机..."
    sync
    # OpenWrt使用halt而非poweroff
    halt
}

maybe_reset_period() {
    local period_id=""
    case "$TRAFFIC_PERIOD" in
        monthly)
            local y=$(date +%Y)
            local m=$(date +%m)
            local d=$(date +%d | sed 's/^0*//')
            local sd=${PERIOD_START_DAY:-1}
            if [ "$d" -lt "$sd" ]; then
                if [ "$m" -eq 01 ]; then y=$((y-1)); m=12; else m=$(printf "%02d" $((10#$m-1))); fi
            fi
            period_id=$(printf "%04d-%02d-%02d" "$y" "$m" "$sd")
            ;;
        quarterly)
            local y=$(date +%Y)
            local m=$(date +%m)
            local q=$(( ( (10#$m - 1) / 3 ) + 1 ))
            period_id="$y-Q$q"
            ;;
        yearly)
            period_id="$(date +%Y)"
            ;;
    esac
    local last_id=$(grep '^LAST_PERIOD_ID=' "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
    if [ "$last_id" != "$period_id" ]; then
        sed -i 's/^ALERT_30_SENT=.*/ALERT_30_SENT=false/' "$CONFIG_FILE" 2>/dev/null
        sed -i 's/^ALERT_50_SENT=.*/ALERT_50_SENT=false/' "$CONFIG_FILE" 2>/dev/null
        sed -i 's/^ALERT_70_SENT=.*/ALERT_70_SENT=false/' "$CONFIG_FILE" 2>/dev/null
        sed -i 's/^ALERT_90_SENT=.*/ALERT_90_SENT=false/' "$CONFIG_FILE" 2>/dev/null
        sed -i 's/^LIMIT_ACTIVE=.*/LIMIT_ACTIVE=false/' "$CONFIG_FILE" 2>/dev/null || true
        remove_tc_limit "$MAIN_INTERFACE" 2>/dev/null
        if grep -q '^LAST_PERIOD_ID=' "$CONFIG_FILE" 2>/dev/null; then
            sed -i "s#^LAST_PERIOD_ID=.*#LAST_PERIOD_ID=$period_id#" "$CONFIG_FILE"
        else
            echo "LAST_PERIOD_ID=$period_id" >> "$CONFIG_FILE"
        fi
        read_config
    fi
}

# 主监控函数
monitor_traffic() {
    if ! read_config; then
        log_message "错误：无法读取配置文件"
        return 1
    fi

    maybe_reset_period
    
    local current_usage=$(get_traffic_usage "$TRAFFIC_MODE" "$TRAFFIC_PERIOD" "$MAIN_INTERFACE" "$PERIOD_START_DAY")
    local limit_threshold=$(awk "BEGIN {print $TRAFFIC_LIMIT - $TRAFFIC_TOLERANCE}")
    log_message "阈值下限: ${limit_threshold} GB"
    local usage_percentage=$(awk "BEGIN {printf \"%.1f\", ($current_usage / $TRAFFIC_LIMIT) * 100}")
    
    log_message "当前流量使用: ${current_usage} GB / ${TRAFFIC_LIMIT} GB (${usage_percentage}%) | tbf: $(tc qdisc show dev "$MAIN_INTERFACE" 2>/dev/null | grep -c tbf) | once:${ALERT_LIMIT_STARTED}"
    
    # 加载消息前缀（支持自定义）
    MSG_PREFIX_INFO=${MSG_PREFIX_INFO:-[TrafficCop提醒]}
    MSG_PREFIX_WARNING=${MSG_PREFIX_WARNING:-[TrafficCop警告]}
    MSG_PREFIX_CRITICAL=${MSG_PREFIX_CRITICAL:-[TrafficCop严重警告]}
    MSG_PREFIX_ACTION=${MSG_PREFIX_ACTION:-[TrafficCop]}
    
    # 检查各个阈值并推送（30%、50%、70%、90%）
    # 只在首次超过阈值时推送一次，无论推送成功或失败都记录已触发
    if [ $(awk "BEGIN {print ($usage_percentage >= 30) ? 1 : 0}") -eq 1 ] && [ "$ALERT_30_SENT" != "true" ]; then
        local cu2=$(awk "BEGIN {printf \"%.2f\", $current_usage}")
        local tl2=$(awk "BEGIN {printf \"%.2f\", $TRAFFIC_LIMIT}")
        log_message "触发30%阈值提醒：${cu2}GB/${tl2}GB (${usage_percentage}%)"
        send_webhook "${MSG_PREFIX_INFO} 流量已使用30% - ${cu2}GB/${tl2}GB (${usage_percentage}%)"
        # 修复：无论推送成功与否都标记为已发送，避免反复尝试
        sed -i 's/^ALERT_30_SENT=.*/ALERT_30_SENT=true/' "$CONFIG_FILE" 2>/dev/null
        grep -q '^ALERT_30_SENT=' "$CONFIG_FILE" 2>/dev/null || echo "ALERT_30_SENT=true" >> "$CONFIG_FILE"
        read_config
    fi
    
    if [ $(awk "BEGIN {print ($usage_percentage >= 50) ? 1 : 0}") -eq 1 ] && [ "$ALERT_50_SENT" != "true" ]; then
        local cu2=$(awk "BEGIN {printf \"%.2f\", $current_usage}")
        local tl2=$(awk "BEGIN {printf \"%.2f\", $TRAFFIC_LIMIT}")
        log_message "触发50%阈值提醒：${cu2}GB/${tl2}GB (${usage_percentage}%)"
        send_webhook "${MSG_PREFIX_INFO} 流量已使用50% - ${cu2}GB/${tl2}GB (${usage_percentage}%)"
        sed -i 's/^ALERT_50_SENT=.*/ALERT_50_SENT=true/' "$CONFIG_FILE" 2>/dev/null
        grep -q '^ALERT_50_SENT=' "$CONFIG_FILE" 2>/dev/null || echo "ALERT_50_SENT=true" >> "$CONFIG_FILE"
        read_config
    fi
    
    if [ $(awk "BEGIN {print ($usage_percentage >= 70) ? 1 : 0}") -eq 1 ] && [ "$ALERT_70_SENT" != "true" ]; then
        local cu2=$(awk "BEGIN {printf \"%.2f\", $current_usage}")
        local tl2=$(awk "BEGIN {printf \"%.2f\", $TRAFFIC_LIMIT}")
        log_message "触发70%阈值提醒：${cu2}GB/${tl2}GB (${usage_percentage}%)"
        send_webhook "${MSG_PREFIX_WARNING} 流量已使用70% - ${cu2}GB/${tl2}GB (${usage_percentage}%)"
        sed -i 's/^ALERT_70_SENT=.*/ALERT_70_SENT=true/' "$CONFIG_FILE" 2>/dev/null
        grep -q '^ALERT_70_SENT=' "$CONFIG_FILE" 2>/dev/null || echo "ALERT_70_SENT=true" >> "$CONFIG_FILE"
        read_config
    fi
    
    # 检查是否超限（基于阈值）
    if [ $(awk "BEGIN {print ($current_usage >= $limit_threshold) ? 1 : 0}") -eq 1 ]; then
        # 90%警告（只推送一次）
        if [ $(awk "BEGIN {print ($usage_percentage >= 90) ? 1 : 0}") -eq 1 ] && [ "$ALERT_90_SENT" != "true" ]; then
            local cu2=$(awk "BEGIN {printf \"%.2f\", $current_usage}")
            local tl2=$(awk "BEGIN {printf \"%.2f\", $TRAFFIC_LIMIT}")
            log_message "警告：流量接近限制！(≥90%) 当前 ${cu2}GB/${tl2}GB (${usage_percentage}%)"
            send_webhook "${MSG_PREFIX_CRITICAL} 流量已使用${usage_percentage}% - ${cu2}GB/${tl2}GB，即将限速！"
            sed -i 's/^ALERT_90_SENT=.*/ALERT_90_SENT=true/' "$CONFIG_FILE" 2>/dev/null
            grep -q '^ALERT_90_SENT=' "$CONFIG_FILE" 2>/dev/null || echo "ALERT_90_SENT=true" >> "$CONFIG_FILE"
            read_config
        fi
        
        # TC限速模式
        if [ "$LIMIT_MODE" = "tc" ]; then
            # 检查TC是否已应用（通过查询实际规则）
            local tc_active=$(tc qdisc show dev "$MAIN_INTERFACE" 2>/dev/null | grep -c tbf)
            
            if [ "$tc_active" -eq 0 ]; then
                # TC规则不存在，需要应用
                log_message "启动TC限速: ${LIMIT_SPEED}kbit/s"
                apply_tc_limit "$MAIN_INTERFACE" "$LIMIT_SPEED"
                
                # 修复：只有在LIMIT_ACTIVE标记未设置时才推送，推送后立即设置标记
                if [ "$LIMIT_ACTIVE" != "true" ]; then
                    send_webhook "${MSG_PREFIX_ACTION} 已启动限速模式: ${LIMIT_SPEED}kbit/s"
                    sed -i 's/^LIMIT_ACTIVE=.*/LIMIT_ACTIVE=true/' "$CONFIG_FILE" 2>/dev/null
                    grep -q '^LIMIT_ACTIVE=' "$CONFIG_FILE" 2>/dev/null || echo "LIMIT_ACTIVE=true" >> "$CONFIG_FILE"
                    read_config
                else
                    log_message "重新应用TC限速规则（规则丢失）"
                    send_webhook "${MSG_PREFIX_ACTION} 检测到TC规则丢失，已重新应用限速: ${LIMIT_SPEED}kbit/s"
                fi
            else
                # TC规则已存在，静默保持
                log_message "TC限速已激活，当前: ${current_usage}GB/${TRAFFIC_LIMIT}GB"
            fi
        # 关机模式
        elif [ "$LIMIT_MODE" = "shutdown" ]; then
            if [ $(awk "BEGIN {print ($current_usage >= $TRAFFIC_LIMIT) ? 1 : 0}") -eq 1 ] && [ "$LIMIT_ACTIVE" != "true" ]; then
                log_message "流量超限，即将关机"
                send_webhook "${MSG_PREFIX_ACTION} [紧急] 流量已超限，系统即将关机"
                sed -i 's/^LIMIT_ACTIVE=.*/LIMIT_ACTIVE=true/' "$CONFIG_FILE" 2>/dev/null
                grep -q '^LIMIT_ACTIVE=' "$CONFIG_FILE" 2>/dev/null || echo "LIMIT_ACTIVE=true" >> "$CONFIG_FILE"
                shutdown_system
            fi
        fi
    else
        # 未超限，移除限速
        if [ "$LIMIT_MODE" = "tc" ]; then
            if [ "$LIMIT_ACTIVE" = "true" ]; then
                log_message "流量恢复正常，移除限速"
                remove_tc_limit "$MAIN_INTERFACE"
                send_webhook "${MSG_PREFIX_ACTION} 已移除限速"
                sed -i 's/^LIMIT_ACTIVE=.*/LIMIT_ACTIVE=false/' "$CONFIG_FILE" 2>/dev/null
                grep -q '^LIMIT_ACTIVE=' "$CONFIG_FILE" 2>/dev/null || echo "LIMIT_ACTIVE=false" >> "$CONFIG_FILE"
                read_config
            else
                # 确保没有残留的TC规则
                remove_tc_limit "$MAIN_INTERFACE" 2>/dev/null
            fi
        fi
    fi
    
    # 每日推送（如果启用）
    check_daily_report
}

# 每日推送报告
check_daily_report() {
    if [ "$DAILY_REPORT_ENABLED" != "true" ]; then
        return 0
    fi
    [ -n "$TIMEZONE" ] && export TZ="$TIMEZONE"
    
    local current_time=$(date +%H:%M); local target_time=$(echo "$DAILY_REPORT_TIME" | tr -d '\r' | sed 's/^ *//;s/ *$//')
    log_message "每日报告检查 now=$current_time target=$target_time enabled=${DAILY_REPORT_ENABLED}"

    
    # 若到达或超过设定时间且今天未发送过，则发送（字符串比较，避免算术兼容性问题）
    if [ "$current_time" = "$target_time" ]; then
        log_message "触发每日报告"
        local current_usage=$(get_traffic_usage "$TRAFFIC_MODE" "$TRAFFIC_PERIOD" "$MAIN_INTERFACE" "$PERIOD_START_DAY")
        local usage_percentage=$(awk "BEGIN {printf \"%.1f\", ($current_usage / $TRAFFIC_LIMIT) * 100}")
        local remaining=$(awk "BEGIN {printf \"%.2f\", $TRAFFIC_LIMIT - $current_usage}")
        
        # 获取今日流量（使用 --oneline 第4列，兼容OpenWrt vnstat 1.18）
        local mon_line=$(vnstat -i "$MAIN_INTERFACE" --oneline 2>/dev/null)
        local today_traffic=$(echo "$mon_line" | awk -F';' '{print $4}')
        
        # 端口摘要（短，压平为单行，避免换行导致推送截断）
        local port_summary=""
        if [ -f "$WORK_DIR/port_traffic_helper.sh" ]; then
            # 优先用详情，过长则退化到摘要
            local details=$(sh "$WORK_DIR/port_traffic_helper.sh" details 2>/dev/null)
            if [ -n "$details" ] && [ "${#details}" -lt 800 ]; then
                port_summary="$details"
            else
                port_summary=$(sh "$WORK_DIR/port_traffic_helper.sh" summary 2>/dev/null)
            fi
        fi
        
        # 使用自定义前缀
        MSG_PREFIX_DAILY=${MSG_PREFIX_DAILY:-[TrafficCop每日报告]}
        local cu2=$(awk "BEGIN {printf \"%.2f\", $current_usage}")
        local tl2=$(awk "BEGIN {printf \"%.2f\", $TRAFFIC_LIMIT}")
        local rem2=$(awk "BEGIN {printf \"%.2f\", $remaining}")
        # 组装多行消息（保留换行，Bark编码时再转%0A）
        local daily_text="$(cat <<EOF
${MSG_PREFIX_DAILY}
总流量: ${cu2}GB / ${tl2}GB (${usage_percentage}%) | 剩余: ${rem2}GB | 今日: ${today_traffic}
${port_summary}
EOF
)"
        if send_webhook "$daily_text"; then
            true
        else
            log_message "每日推送失败，未创建标记，将在本日后续分钟补发"
        fi
        
        # 清理7天前的标记文件
        find "$WORK_DIR" -name "trafficcop_daily_report_*" -mtime +7 -delete 2>/dev/null
    fi
}

# 重置阈值告警标记（不改变限速状态）
reset_alert_flags() {
    if [ -f "$CONFIG_FILE" ]; then
        # 兼容手工编辑（前导空格/等号两侧空格），将各阈值标记置为 false
        sed -i \
            -e 's/^[[:space:]]*ALERT_30_SENT[[:space:]]*=.*/ALERT_30_SENT=false/' \
            -e 's/^[[:space:]]*ALERT_50_SENT[[:space:]]*=.*/ALERT_50_SENT=false/' \
            -e 's/^[[:space:]]*ALERT_70_SENT[[:space:]]*=.*/ALERT_70_SENT=false/' \
            -e 's/^[[:space:]]*ALERT_90_SENT[[:space:]]*=.*/ALERT_90_SENT=false/' \
            -e 's/^[[:space:]]*LIMIT_ACTIVE[[:space:]]*=.*/LIMIT_ACTIVE=false/' "$CONFIG_FILE" 2>/dev/null || true
        # 若缺失对应键，则追加一行，确保“最后一行”生效
        grep -q '^ALERT_30_SENT=' "$CONFIG_FILE" 2>/dev/null || echo 'ALERT_30_SENT=false' >> "$CONFIG_FILE"
        grep -q '^ALERT_50_SENT=' "$CONFIG_FILE" 2>/dev/null || echo 'ALERT_50_SENT=false' >> "$CONFIG_FILE"
        grep -q '^ALERT_70_SENT=' "$CONFIG_FILE" 2>/dev/null || echo 'ALERT_70_SENT=false' >> "$CONFIG_FILE"
        grep -q '^ALERT_90_SENT=' "$CONFIG_FILE" 2>/dev/null || echo 'ALERT_90_SENT=false' >> "$CONFIG_FILE"
        grep -q '^LIMIT_ACTIVE=' "$CONFIG_FILE" 2>/dev/null || echo 'LIMIT_ACTIVE=false' >> "$CONFIG_FILE"
        # 关闭当前TC限速（立即生效），下次cron会按实际用量重新评估
        read_config 2>/dev/null || true
        [ -n "$MAIN_INTERFACE" ] && remove_tc_limit "$MAIN_INTERFACE" 2>/dev/null
        rm -f "$WORK_DIR/.state"/port_*_warn "$WORK_DIR/.state"/port_*_limited "$WORK_DIR/.state"/port_*_blocked 2>/dev/null || true
        log_message "已重置阈值告警标记、端口推送标记，并关闭限速(LIMIT_ACTIVE=false)"
        return 0
    else
        echo "未找到配置文件: $CONFIG_FILE"
        return 1
    fi
}

# 设置定时任务（使用脚本所在目录的绝对路径）
setup_cron() {
    /etc/init.d/cron enable
    /etc/init.d/cron start
    local cron_job="* * * * * $SCRIPT_PATH --run"
    if ! grep -q "$SCRIPT_PATH" /etc/crontabs/root 2>/dev/null; then
        echo "$cron_job" >> /etc/crontabs/root
        log_message "定时任务已添加"
        /etc/init.d/cron restart
    else
        log_message "定时任务已存在"
    fi
}

# 交互式配置
interactive_config() {
    echo "==================================="
    echo "TrafficCop for OpenWrt - 配置向导"
    echo "==================================="
    echo ""
    
    # 获取并显示所有网络接口
    echo "可用网络接口列表:"
    ip link show | grep -E '^[0-9]+:' | awk -F': ' '{print "  " NR ") " $2}' | grep -v '@'
    echo ""
    
    # 获取默认接口
    local default_interface=$(get_main_interface)
    if [ -z "$default_interface" ]; then
        default_interface="br-lan"
    fi
    
    echo "推荐接口: $default_interface (默认网关)"
    printf "请输入网络接口名称 [$default_interface]: "
    read user_interface
    
    if [ -n "$user_interface" ]; then
        MAIN_INTERFACE="$user_interface"
    else
        MAIN_INTERFACE="$default_interface"
    fi
    
    echo "已选择接口: $MAIN_INTERFACE"
    
    # 流量统计模式
    echo ""
    echo "选择流量统计模式:"
    echo "1) outbound - 仅统计出站流量"
    echo "2) inbound - 仅统计入站流量"
    echo "3) total - 统计总流量（入站+出站）"
    echo "4) max - 统计入站和出站的最大值"
    read -p "请选择 (1-4): " mode_choice
    
    case $mode_choice in
        1) TRAFFIC_MODE="outbound" ;;
        2) TRAFFIC_MODE="inbound" ;;
        3) TRAFFIC_MODE="total" ;;
        4) TRAFFIC_MODE="max" ;;
        *) TRAFFIC_MODE="total" ;;
    esac
    
    # 流量周期
    echo ""
    echo "选择流量统计周期:"
    echo "1) monthly - 月度"
    echo "2) quarterly - 季度"
    echo "3) yearly - 年度"
    read -p "请选择 (1-3): " period_choice
    
    case $period_choice in
        1) TRAFFIC_PERIOD="monthly" ;;
        2) TRAFFIC_PERIOD="quarterly" ;;
        3) TRAFFIC_PERIOD="yearly" ;;
        *) TRAFFIC_PERIOD="monthly" ;;
    esac
    
    # 周期起始日
    read -p "输入周期起始日 (1-28, 默认1): " PERIOD_START_DAY
    PERIOD_START_DAY=${PERIOD_START_DAY:-1}
    
    # 流量限制
    read -p "输入流量限制 (GB): " TRAFFIC_LIMIT
    
    # 容错范围 - 使用awk替代bc
    read -p "输入容错范围 (GB, 默认${TRAFFIC_LIMIT}的10%): " TRAFFIC_TOLERANCE
    TRAFFIC_TOLERANCE=${TRAFFIC_TOLERANCE:-$(awk "BEGIN {printf \"%.2f\", $TRAFFIC_LIMIT * 0.1}")}
    
    # 限制模式
    echo ""
    echo "选择限制模式:"
    echo "1) tc - TC流量控制（限速）"
    echo "2) shutdown - 关机模式"
    read -p "请选择 (1-2): " limit_choice
    
    case $limit_choice in
        1) 
            LIMIT_MODE="tc"
            read -p "输入限速值 (kbit/s, 默认20): " LIMIT_SPEED
            LIMIT_SPEED=${LIMIT_SPEED:-20}
            ;;
        2) 
            LIMIT_MODE="shutdown"
            LIMIT_SPEED=0
            ;;
        *) 
            LIMIT_MODE="tc"
            LIMIT_SPEED=20
            ;;
    esac
    
    # 保存配置（保留现有webhook配置）
    # 先读取旧配置，保留webhook相关变量
    if [ -f "$CONFIG_FILE" ]; then
        # 保存旧的webhook配置
        OLD_WEBHOOK_TYPE=$(grep "^WEBHOOK_TYPE=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_WEBHOOK_URL=$(grep "^WEBHOOK_URL=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_WEBHOOK_KEY=$(grep "^WEBHOOK_KEY=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_WEBHOOK_ENABLED=$(grep "^WEBHOOK_ENABLED=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_BARK_DEVICE_KEY=$(grep "^BARK_DEVICE_KEY=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_DAILY_REPORT_ENABLED=$(grep "^DAILY_REPORT_ENABLED=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_DAILY_REPORT_TIME=$(grep "^DAILY_REPORT_TIME=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_MSG_PREFIX_INFO=$(grep "^MSG_PREFIX_INFO=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_MSG_PREFIX_WARNING=$(grep "^MSG_PREFIX_WARNING=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_MSG_PREFIX_CRITICAL=$(grep "^MSG_PREFIX_CRITICAL=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_MSG_PREFIX_ACTION=$(grep "^MSG_PREFIX_ACTION=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        OLD_MSG_PREFIX_DAILY=$(grep "^MSG_PREFIX_DAILY=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2-)
        
        # 恢复旧值（如果存在）
        WEBHOOK_TYPE=${WEBHOOK_TYPE:-$OLD_WEBHOOK_TYPE}
        WEBHOOK_URL=${WEBHOOK_URL:-$OLD_WEBHOOK_URL}
        WEBHOOK_KEY=${WEBHOOK_KEY:-$OLD_WEBHOOK_KEY}
        WEBHOOK_ENABLED=${WEBHOOK_ENABLED:-$OLD_WEBHOOK_ENABLED}
        BARK_DEVICE_KEY=${BARK_DEVICE_KEY:-$OLD_BARK_DEVICE_KEY}
        DAILY_REPORT_ENABLED=${DAILY_REPORT_ENABLED:-$OLD_DAILY_REPORT_ENABLED}
        DAILY_REPORT_TIME=${DAILY_REPORT_TIME:-$OLD_DAILY_REPORT_TIME}
        MSG_PREFIX_INFO=${MSG_PREFIX_INFO:-$OLD_MSG_PREFIX_INFO}
        MSG_PREFIX_WARNING=${MSG_PREFIX_WARNING:-$OLD_MSG_PREFIX_WARNING}
        MSG_PREFIX_CRITICAL=${MSG_PREFIX_CRITICAL:-$OLD_MSG_PREFIX_CRITICAL}
        MSG_PREFIX_ACTION=${MSG_PREFIX_ACTION:-$OLD_MSG_PREFIX_ACTION}
        MSG_PREFIX_DAILY=${MSG_PREFIX_DAILY:-$OLD_MSG_PREFIX_DAILY}
    fi
    
    write_config
    show_current_config
    
    # Webhook可选配置（简化版）
    echo ""
    echo "提示: 可在主菜单选择 '2. 配置Webhook推送' 启用推送通知"
    
    # 设置定时任务
    echo ""
    read -p "是否立即启用监控? (Y/n): " enable_now
    if [ "$enable_now" != "n" ] && [ "$enable_now" != "N" ]; then
        setup_cron
        echo "监控已启用！"
    fi
}

# 主程序
main() {
    # 创建工作目录和日志文件
    mkdir -p "$WORK_DIR"
    mkdir -p /var/log
    touch "$LOG_FILE"
    
    # 迁移旧文件
    migrate_files
    
    # 检查参数
    case "$1" in
        --run|--cron)
            # 运行监控（由cron调用）
            log_message "========== 开始监控 =========="
            acquire_lock || { log_message "已有实例在运行，跳过本轮"; exit 0; }
            if read_config; then
                log_message "配置已加载"
                monitor_traffic
                release_lock
                log_message "========== 监控结束 =========="
            else
                log_message "错误：未找到配置文件"
            fi
            ;;
        --install)
            # 安装依赖
            check_and_install_packages
            ;;
        --config)
            # 交互式配置
            check_and_install_packages
            interactive_config
            ;;
        --reset-alerts)
            if read_config; then
                reset_alert_flags && echo "已重置告警推送标记"
                # 立即重新评估并推送阈值告警/动作
                monitor_traffic
            else
                echo "未找到配置，无法重置"
            fi
            ;;
        --status)
            # 显示状态
            if read_config; then
                show_current_config
                monitor_traffic
            else
                echo "未找到配置，请先运行配置: $0 --config"
            fi
            ;;
        --test-webhook)
            # 测试推送功能
            if read_config; then
                # 构建服务器信息
                local server_info=""
                if [ "$WEBHOOK_TYPE" = "bark" ]; then
                    server_info=" (服务器: ${WEBHOOK_URL:-https://api.day.app})"
                fi
                echo "发送测试推送..."
                send_webhook "[TrafficCop测试] 推送功能正常工作！当前时间: $(date '+%Y-%m-%d %H:%M:%S')${server_info}"
                if [ $? -eq 0 ]; then
                    echo ""
                    echo "✓ 测试推送已发送，请检查设备是否收到"
                else
                    echo ""
                    echo "✗ 推送发送失败，请检查："
                    echo "  1. WEBHOOK_ENABLED=$WEBHOOK_ENABLED"
                    echo "  2. WEBHOOK_TYPE=$WEBHOOK_TYPE"
                    if [ "$WEBHOOK_TYPE" = "bark" ]; then
                        echo "  3. BARK_DEVICE_KEY=$BARK_DEVICE_KEY"
                        echo "  4. WEBHOOK_URL=${WEBHOOK_URL:-https://api.day.app}"
                    else
                        echo "  3. WEBHOOK_KEY=$WEBHOOK_KEY"
                        echo "  4. WEBHOOK_URL=$WEBHOOK_URL"
                    fi
                    echo "  5. 查看日志: $LOG_FILE"
                fi
            else
                echo "未找到配置，请先运行配置: $0 --config"
            fi
            ;;
        *)
            # 默认：显示帮助或配置
            if [ -f "$CONFIG_FILE" ]; then
                read_config
                show_current_config
                echo ""
                echo "如需修改，请运行: $0 --config"
            else
                echo "TrafficCop for OpenWrt - 使用方法:"
                echo ""
                echo "  $0 --config        交互式配置"
                echo "  $0 --install       安装依赖"
                echo "  $0 --run           运行监控(cron调用)"
                echo "  $0 --status        查看状态"
                echo "  $0 --test-webhook  测试推送"
                echo ""
                echo "首次使用请运行: $0 --config"
            fi
            ;;
    esac
}

# 执行主程序
main "$@"
