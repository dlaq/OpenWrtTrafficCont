#!/bin/sh

# View Port Traffic for OpenWrt - 查看端口流量使用情况
# OpenWrt 版本 v1.0.0

SCRIPT_VERSION="1.0.0-openwrt"

# 跟随系统时间；如显式配置TIMEZONE则使用
[ -n "$TIMEZONE" ] && export TZ="$TIMEZONE"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="$SCRIPT_DIR"
PORTS_CONFIG_FILE="$WORK_DIR/ports_config.json"
IPTABLES="$(command -v iptables-nft || command -v iptables || echo iptables)"

# 颜色定义
RED=''
GREEN=''
YELLOW=''
BLUE=''
PURPLE=''
CYAN=''
NC=''

# 获取端口流量使用情况（字节）
get_port_traffic_bytes() {
    local port=$1
    local traffic_mode=$2
    
    local rx_bytes=$($IPTABLES -L INPUT -v -n -x 2>/dev/null | grep -E "(tcp|udp).*dpt:$port(\s|$)" | awk '{sum+=$2} END {print sum+0}')
    local tx_bytes=$($IPTABLES -L OUTPUT -v -n -x 2>/dev/null | grep -E "(tcp|udp).*spt:$port(\s|$)" | awk '{sum+=$2} END {print sum+0}')
    
    local usage_bytes=0
    case $traffic_mode in
        outbound) usage_bytes=$tx_bytes ;;
        inbound) usage_bytes=$rx_bytes ;;
        total) usage_bytes=$(awk "BEGIN {print $rx_bytes + $tx_bytes}") ;;
        max)
            if [ $rx_bytes -gt $tx_bytes ]; then
                usage_bytes=$rx_bytes
            else
                usage_bytes=$tx_bytes
            fi
            ;;
        *) usage_bytes=$(awk "BEGIN {print $rx_bytes + $tx_bytes}") ;;
    esac
    
    echo "$usage_bytes"
}

# 获取端口流量使用情况（GB）
get_port_traffic_gb() {
    local port=$1
    local traffic_mode=$2
    
    local bytes=$(get_port_traffic_bytes "$port" "$traffic_mode")
    
    if [ "$bytes" -gt 0 ]; then
        awk "BEGIN {printf \"%.3f\", $bytes/1024/1024/1024}"
    else
        echo "0.000"
    fi
}

# 计算百分比
calculate_percentage() {
    local usage=$1
    local limit=$2
    
    if [ $(awk "BEGIN {print ($limit > 0) ? 1 : 0}") -eq 1 ]; then
        awk "BEGIN {printf \"%.2f\", ($usage / $limit) * 100}"
    else
        echo "0.00"
    fi
}

# 获取状态颜色
get_status_color() {
    local percentage=$1
    
    if [ $(awk "BEGIN {print ($percentage >= 90) ? 1 : 0}") -eq 1 ]; then
        echo "$RED"
    elif [ $(awk "BEGIN {print ($percentage >= 75) ? 1 : 0}") -eq 1 ]; then
        echo "$YELLOW"
    else
        echo "$GREEN"
    fi
}

# 获取状态图标
get_status_icon() {
    local percentage=$1
    
    if [ $(awk "BEGIN {print ($percentage >= 90) ? 1 : 0}") -eq 1 ]; then
        echo "🔴"
    elif [ $(awk "BEGIN {print ($percentage >= 75) ? 1 : 0}") -eq 1 ]; then
        echo "🟡"
    else
        echo "✅"
    fi
}

# 显示进度条
show_progress_bar() {
    local percentage=$1
    local width=30
    local filled=$(awk "BEGIN {printf \"%d\", ($percentage * $width) / 100}")
    
    # 确保不越界
    [ "$filled" -lt 0 ] && filled=0
    [ "$filled" -gt "$width" ] && filled=$width
    
    local color=$(get_status_color "$percentage")
    
    echo -n "["    
    local i=0
    while [ $i -lt $filled ]; do
        echo -n "█"
        i=$((i + 1))
    done
    
    while [ $i -lt $width ]; do
        echo -n " "
        i=$((i + 1))
    done
    
    echo "]${NC}"
}

# 显示端口流量详情
show_port_details() {
    local port=$1
    local config=$(cat "$PORTS_CONFIG_FILE" 2>/dev/null | jq -r ".ports[] | select(.port == $port)")
    
    if [ -z "$config" ]; then
        printf "%s端口 $port 未配置\n" "${2}"
        return 1
    fi
    
    local description=$(echo "$config" | jq -r '.description')
    local traffic_limit=$(echo "$config" | jq -r '.traffic_limit')
    local traffic_mode=$(echo "$config" | jq -r '.traffic_mode')
    local limit_mode=$(echo "$config" | jq -r '.limit_mode')
    local limit_speed=$(echo "$config" | jq -r '.limit_speed')
    
    local current_usage=$(get_port_traffic_gb "$port" "$traffic_mode")
    local percentage=$(calculate_percentage "$current_usage" "$traffic_limit")
    local status_icon=$(get_status_icon "$percentage")
    local color=$(get_status_color "$percentage")
    
    echo ""
    echo "${status_icon} ${CYAN}端口 $port${NC} - $description"
    echo "   已用: ${color}${current_usage} GB${NC} / ${traffic_limit} GB (${percentage}%)"
    echo -n "   "
    show_progress_bar "$percentage"
    
    if [ "$limit_mode" = "tc" ]; then
        echo "   限速: ${limit_speed} kbit/s"
    else
        echo "   模式: 阻断"
    fi
}

# 显示所有端口流量
show_all_ports() {
    if [ ! -f "$PORTS_CONFIG_FILE" ]; then
        echo "未找到端口配置文件"
        return 1
    fi
    
    local port_count=$(cat "$PORTS_CONFIG_FILE" 2>/dev/null | jq -r '.ports | length')
    
    if [ "$port_count" -eq 0 ]; then
        echo "尚无端口配置"
        return 0
    fi
    
    echo "════════════════════════════════════════════════════════════"
    echo "         端口流量监控 - $(date '+%Y-%m-%d %H:%M:%S')"
    echo "════════════════════════════════════════════════════════════"
    
    local i=0
    local total_usage=0
    local total_limit=0
    
    while [ $i -lt $port_count ]; do
        local port=$(cat "$PORTS_CONFIG_FILE" | jq -r ".ports[$i].port")
        show_port_details "$port"
        
        local config=$(cat "$PORTS_CONFIG_FILE" | jq -r ".ports[$i]")
        local traffic_limit=$(echo "$config" | jq -r '.traffic_limit')
        local traffic_mode=$(echo "$config" | jq -r '.traffic_mode')
        local current_usage=$(get_port_traffic_gb "$port" "$traffic_mode")
        
        total_usage=$(awk "BEGIN {printf \"%.3f\", $total_usage + $current_usage}")
        total_limit=$(awk "BEGIN {printf \"%.1f\", $total_limit + $traffic_limit}")
        
        i=$((i + 1))
    done
    
    echo ""
    echo "════════════════════════════════════════════════════════════"
    echo "总计: ${port_count}个端口 | 总用量: ${total_usage} GB | 总限制: ${total_limit} GB"
    echo "════════════════════════════════════════════════════════════"
}

# 实时监控模式
realtime_monitor() {
    local interval=${1:-5}
    
    while true; do
        clear
        show_all_ports
        echo ""
        echo "每 ${interval} 秒刷新... (Ctrl+C 退出)"
        sleep $interval
    done
}

# JSON输出
json_output() {
    if [ ! -f "$PORTS_CONFIG_FILE" ]; then
        echo '{"ports":[]}'
        return
    fi
    
    local port_count=$(cat "$PORTS_CONFIG_FILE" 2>/dev/null | jq -r '.ports | length')
    local output='{"ports":['
    
    local i=0
    while [ $i -lt $port_count ]; do
        local config=$(cat "$PORTS_CONFIG_FILE" | jq -r ".ports[$i]")
        local port=$(echo "$config" | jq -r '.port')
        local description=$(echo "$config" | jq -r '.description')
        local traffic_limit=$(echo "$config" | jq -r '.traffic_limit')
        local traffic_mode=$(echo "$config" | jq -r '.traffic_mode')
        
        local current_usage=$(get_port_traffic_gb "$port" "$traffic_mode")
        local percentage=$(calculate_percentage "$current_usage" "$traffic_limit")
        
        [ $i -gt 0 ] && output="${output},"
        output="${output}{\"port\":$port,\"description\":\"$description\",\"usage\":$current_usage,\"limit\":$traffic_limit,\"percentage\":$percentage}"
        
        i=$((i + 1))
    done
    
    output="${output}]}"
    echo "$output"
}

# 主程序
case "$1" in
    --realtime)
        realtime_monitor "${2:-5}"
        ;;
    --json)
        json_output
        ;;
    --port)
        if [ -n "$2" ]; then
            show_port_details "$2"
        else
            echo "用法: $0 --port <端口号>"
        fi
        ;;
    --export)
        json_output > /tmp/port_traffic_report.json
        echo "报告已导出到: /tmp/port_traffic_report.json"
        ;;
    *)
        show_all_ports
        ;;
esac
