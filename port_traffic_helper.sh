#!/bin/sh

# Port Traffic Helper Functions for OpenWrt
# 用于通知脚本获取端口流量信息的通用函数

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="$SCRIPT_DIR"
PORTS_CONFIG_FILE="$WORK_DIR/ports_config.json"

# 获取端口流量摘要（简短版本，用于警告通知）
get_port_traffic_summary() {
    local max_ports=${1:-5}
    local summary=""
    
    if [ ! -f "$PORTS_CONFIG_FILE" ] || [ ! -f "$WORK_DIR/view_port_traffic.sh" ]; then
        echo ""
        return
    fi
    
    local port_data=$(sh "$WORK_DIR/view_port_traffic.sh" --json 2>/dev/null)
    
    if [ -z "$port_data" ]; then
        echo ""
        return
    fi
    
    local port_count=$(echo "$port_data" | jq -r '.ports | length' 2>/dev/null)
    
    if [ "$port_count" -eq 0 ]; then
        echo ""
        return
    fi
    
    summary="端口流量:"
    
    local i=0
    while [ $i -lt $port_count ] && [ $i -lt $max_ports ]; do
        local port=$(echo "$port_data" | jq -r ".ports[$i].port" 2>/dev/null)
        local port_usage=$(echo "$port_data" | jq -r ".ports[$i].usage" 2>/dev/null)
        local port_limit=$(echo "$port_data" | jq -r ".ports[$i].limit" 2>/dev/null)
        
        if [ -n "$port" ] && [ "$port" != "null" ]; then
            local port_percentage=0
            if [ $(awk "BEGIN {print ($port_limit > 0) ? 1 : 0}") -eq 1 ]; then
                port_percentage=$(awk "BEGIN {printf \"%.0f\", ($port_usage / $port_limit) * 100}")
            fi
            local pu2=$(awk "BEGIN {printf \"%.2f\", $port_usage}")
            local pl2=$(awk "BEGIN {printf \"%.2f\", $port_limit}")
            summary="${summary}
端口${port}: ${pu2}GB/${pl2}GB (${port_percentage}%)"
        fi
        
        i=$((i + 1))
    done
    
    if [ "$port_count" -gt $max_ports ]; then
        summary="${summary}\n...及其他$((port_count - max_ports))个端口"
    fi
    
    echo "$summary"
}

# 获取端口流量详情（详细版本，用于每日报告）
get_port_traffic_details() {
    local details=""
    
    if [ ! -f "$PORTS_CONFIG_FILE" ] || [ ! -f "$WORK_DIR/view_port_traffic.sh" ]; then
        echo ""
        return
    fi
    
    local port_data=$(sh "$WORK_DIR/view_port_traffic.sh" --json 2>/dev/null)
    
    if [ -z "$port_data" ]; then
        echo ""
        return
    fi
    
    local port_count=$(echo "$port_data" | jq -r '.ports | length' 2>/dev/null)
    
    if [ "$port_count" -eq 0 ]; then
        echo ""
        return
    fi
    
    details="端口流量:"
    
    local i=0
    while [ $i -lt $port_count ]; do
        local port=$(echo "$port_data" | jq -r ".ports[$i].port" 2>/dev/null)
        local port_desc=$(echo "$port_data" | jq -r ".ports[$i].description" 2>/dev/null)
        local port_usage=$(echo "$port_data" | jq -r ".ports[$i].usage" 2>/dev/null)
        local port_limit=$(echo "$port_data" | jq -r ".ports[$i].limit" 2>/dev/null)
        local port_percentage=$(echo "$port_data" | jq -r ".ports[$i].percentage" 2>/dev/null)
        
        if [ -n "$port" ] && [ "$port" != "null" ]; then
            # 根据使用率选择状态图标
            local pu2=$(awk "BEGIN {printf \"%.2f\", $port_usage}")
            local pl2=$(awk "BEGIN {printf \"%.2f\", $port_limit}")
            details="${details}
端口 ${port} (${port_desc}): ${pu2}GB/${pl2}GB (${port_percentage}%)"
        fi
        
        i=$((i + 1))
    done
    
    echo "$details"
}

# 检查是否有端口流量配置
has_port_config() {
    if [ -f "$PORTS_CONFIG_FILE" ]; then
        local port_count=$(cat "$PORTS_CONFIG_FILE" 2>/dev/null | jq -r '.ports | length' 2>/dev/null)
        [ "$port_count" -gt 0 ]
        return $?
    fi
    return 1
}

# 获取端口总数
get_port_count() {
    if [ -f "$PORTS_CONFIG_FILE" ]; then
        cat "$PORTS_CONFIG_FILE" 2>/dev/null | jq -r '.ports | length' 2>/dev/null
    else
        echo "0"
    fi
}

# CLI 入口：支持 summary/details
if [ "$1" = "summary" ]; then
    get_port_traffic_summary "${2:-5}"
elif [ "$1" = "details" ]; then
    get_port_traffic_details
fi
