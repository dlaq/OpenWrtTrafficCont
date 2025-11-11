#!/bin/sh

SCRIPT_VERSION="1.0.0-openwrt"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="$SCRIPT_DIR"

check_root() { [ "$(id -u)" -eq 0 ] || { echo "错误：需root权限"; exit 1; }; }
create_work_dir() { mkdir -p "$WORK_DIR" /var/log; }

stop_all_services() {
    echo ""; echo "正在停止所有TrafficCop服务..."
    killall trafficcop-openwrt.sh 2>/dev/null
    killall port_traffic_limit.sh 2>/dev/null
    if [ -f /etc/crontabs/root ]; then
        sed -i '/trafficcop-openwrt.sh --run/d; /port_traffic_limit.sh --cron/d' /etc/crontabs/root
        /etc/init.d/cron restart >/dev/null 2>&1
    fi
    if [ -f "$WORK_DIR/config.txt" ]; then . "$WORK_DIR/config.txt"; [ -n "$MAIN_INTERFACE" ] && tc qdisc del dev "$MAIN_INTERFACE" root 2>/dev/null; fi
    echo "✓ 所有服务已停止"; read -p "按回车键继续..." dummy
}

start_all_services() {
    echo ""
    echo "正在启动所有TrafficCop服务..."
    echo ""
    
    # 检查配置文件
    if [ ! -f "$WORK_DIR/config.txt" ]; then
        echo "× 配置文件不存在，请先运行配置向导（菜单选项1）"
        echo ""
        read -p "按回车键继续..." dummy
        return 1
    fi
    
    # 启动cron服务
    /etc/init.d/cron enable >/dev/null 2>&1
    /etc/init.d/cron start >/dev/null 2>&1

    # 先清理旧的定时任务（包括/etc/trafficcop路径和其他路径）
    if [ -f /etc/crontabs/root ]; then
        sed -i '/trafficcop-openwrt.sh/d' /etc/crontabs/root
        sed -i '/port_traffic_limit.sh/d' /etc/crontabs/root
    fi

    # 添加新的定时任务（使用当前目录）
    if [ -x "$WORK_DIR/trafficcop-openwrt.sh" ]; then
        echo "* * * * * $WORK_DIR/trafficcop-openwrt.sh --run" >> /etc/crontabs/root
        echo "✓ 已添加主监控定时任务"
        echo "  路径: $WORK_DIR/trafficcop-openwrt.sh"
    else
        echo "× 未找到 $WORK_DIR/trafficcop-openwrt.sh"
    fi
    
    if [ -x "$WORK_DIR/port_traffic_limit.sh" ]; then
        echo "* * * * * $WORK_DIR/port_traffic_limit.sh --cron" >> /etc/crontabs/root
        echo "✓ 已添加端口流量定时任务"
    fi
    
    /etc/init.d/cron restart >/dev/null 2>&1
    echo ""
    echo "✓ 服务启动完成"
    echo "  • 监控已配置，每分钟自动运行一次"
    echo "  • 监控进程为非常驻模式（通过cron触发）"
    echo "  • 查看运行状态请选择菜单选项5"
    echo ""
    read -p "按回车键继续..." dummy
}

view_status() {
    clear
    echo "=================================="
    echo "  TrafficCop 运行状态"
    echo "=================================="
    echo ""
    
    # 检查定时任务（支持任意路径）
    if grep -q "trafficcop-openwrt.sh --run" /etc/crontabs/root 2>/dev/null; then
        echo "✓ 定时任务已配置"
        grep "trafficcop-openwrt.sh --run" /etc/crontabs/root | head -1
    else
        echo "✗ 定时任务未配置"
        echo "  提示: 选择菜单选项9启动服务"
    fi
    
    # 检查进程（排除cron）
    echo ""
    if ps | grep -v grep | grep -v '/etc/crontabs' | grep -q "trafficcop-openwrt.sh --run"; then
        echo "✓ 监控进程正在运行（检查中...）"
    else
        # 检查定时任务是否配置
        if grep -q "trafficcop-openwrt.sh --run" /etc/crontabs/root 2>/dev/null; then
            echo "✓ 服务正常（通过cron定时运行）"
            echo "  监控进程在每分钟自动运行，非常驻后台"
        else
            echo "✗ 监控进程未运行"
            echo "  提示: 选择菜单选项9启动服务"
        fi
    fi
    
    # 显示配置
    echo ""
    if [ -f "$WORK_DIR/config.txt" ]; then
        echo "✓ 配置文件存在"
        . "$WORK_DIR/config.txt"
        echo ""
        echo "统计模式: ${TRAFFIC_MODE}"
        echo "统计周期: ${TRAFFIC_PERIOD}"
        echo "流量限制: ${TRAFFIC_LIMIT} GB"
        echo "网络接口: ${MAIN_INTERFACE}"
        echo "限制模式: ${LIMIT_MODE}"
        echo "推送类型: ${WEBHOOK_TYPE:-pushdeer}"
        echo "推送启用: ${WEBHOOK_ENABLED:-false}"
        echo ""
        
        # 显示流量统计（与主脚本一致的实际用量计算，按 PERIOD_START_DAY 聚合）
        if command -v vnstat >/dev/null 2>&1 && [ -n "${MAIN_INTERFACE}" ]; then
            echo "当前流量统计:"
            # 今日/本月原样展示便于参考
            if command -v jq >/dev/null 2>&1; then
                # 以与日志一致的口径展示“今日/本月”（按 PERIOD_START_DAY 与 TRAFFIC_MODE 聚合）
                y=$(date +%Y); m=$(date +%m | sed 's/^0*//'); d=$(date +%d | sed 's/^0*//')
                sd=${PERIOD_START_DAY:-1}
                py=$y; pm=$m
                if [ "$d" -lt "$sd" ]; then
                    if [ "$m" -eq 1 ]; then py=$((y-1)); pm=12; else pm=$((m-1)); fi
                fi
                vnstat_json=$(vnstat -i "$MAIN_INTERFACE" --json d 2>/dev/null)
                # 若JSON为空或解析失败，回退到0
                if ! echo "$vnstat_json" | jq -e '.interfaces[0].traffic.days' >/dev/null 2>&1; then
                    rx_today=0; tx_today=0; rx_month=0; tx_month=0
                else
                    rx_today=$(echo "$vnstat_json" | jq -r --argjson y "$y" --argjson m "$m" --argjson d "$d" '[.interfaces[0].traffic.days[] | select(.date.year==$y and .date.month==$m and .date.day==$d) | .rx] | add // 0')
                    tx_today=$(echo "$vnstat_json" | jq -r --argjson y "$y" --argjson m "$m" --argjson d "$d" '[.interfaces[0].traffic.days[] | select(.date.year==$y and .date.month==$m and .date.day==$d) | .tx] | add // 0')
                    rx_month=$(echo "$vnstat_json" | jq -r --argjson sy "$py" --argjson sm "$pm" --argjson sd "$sd" '[.interfaces[0].traffic.days[] | select((.date.year > $sy) or (.date.year == $sy and .date.month > $sm) or (.date.year == $sy and .date.month == $sm and .date.day >= $sd)) | .rx] | add // 0')
                    tx_month=$(echo "$vnstat_json" | jq -r --argjson sy "$py" --argjson sm "$pm" --argjson sd "$sd" '[.interfaces[0].traffic.days[] | select((.date.year > $sy) or (.date.year == $sy and .date.month > $sm) or (.date.year == $sy and .date.month == $sm and .date.day >= $sd)) | .tx] | add // 0')
                fi
                mode=${TRAFFIC_MODE:-total}
                case $mode in
                    outbound) day_bytes=$tx_today; month_bytes=$tx_month ;;
                    inbound)  day_bytes=$rx_today; month_bytes=$rx_month ;;
                    max)      day_bytes=$(awk "BEGIN{print ($rx_today>$tx_today)?$rx_today:$tx_today}"); month_bytes=$(awk "BEGIN{print ($rx_month>$tx_month)?$rx_month:$tx_month}");;
                    *)        day_bytes=$(awk "BEGIN{print $rx_today+$tx_today}"); month_bytes=$(awk "BEGIN{print $rx_month+$tx_month}");;
                esac
                day_mib=$(awk "BEGIN {printf \"%.2f\", $day_bytes/1024}")
                month_mib=$(awk "BEGIN {printf \"%.2f\", $month_bytes/1024}")
                echo "今日: ${day_mib} MiB | 本月: ${month_mib} MiB"
            else
                mon_line=$(vnstat -i "${MAIN_INTERFACE}" --oneline 2>/dev/null)
                echo "$mon_line" | awk -F';' '{print "今日: "$4" | 本月: "$9}'
            fi

            if command -v jq >/dev/null 2>&1; then
                # 计算与日志一致的“已用”实际值
                current_day=$(date +%d | sed 's/^0*//')
                sd=${PERIOD_START_DAY:-1}
                y=$(date +%Y)
                m=$(date +%m | sed 's/^0*//')
                py=$y; pm=$m
                if [ "$current_day" -lt "$sd" ]; then
                    if [ "$m" -eq 1 ]; then py=$((y-1)); pm=12; else pm=$((m-1)); fi
                fi
                vnstat_json=$(vnstat -i "$MAIN_INTERFACE" --json d 2>/dev/null)
                rx=$(echo "$vnstat_json" | jq -r --argjson sy "$py" --argjson sm "$pm" --argjson sd "$sd" '[ .interfaces[0].traffic.days[] | select((.date.year > $sy) or (.date.year == $sy and .date.month > $sm) or (.date.year == $sy and .date.month == $sm and .date.day >= $sd)) | .rx ] | add // 0')
                tx=$(echo "$vnstat_json" | jq -r --argjson sy "$py" --argjson sm "$pm" --argjson sd "$sd" '[ .interfaces[0].traffic.days[] | select((.date.year > $sy) or (.date.year == $sy and .date.month > $sm) or (.date.year == $sy and .date.month == $sm and .date.day >= $sd)) | .tx ] | add // 0')
                rx_gb=$(awk "BEGIN {printf \"%.6f\", $rx/1048576}")
                tx_gb=$(awk "BEGIN {printf \"%.6f\", $tx/1048576}")
                mode=${TRAFFIC_MODE:-total}
                case $mode in
                    outbound) used_gb=$tx_gb ;;
                    inbound) used_gb=$rx_gb ;;
                    max) used_gb=$(awk "BEGIN { if ($rx_gb>$tx_gb) printf \"%.6f\", $rx_gb; else printf \"%.6f\", $tx_gb }") ;;
                    *) used_gb=$(awk "BEGIN {printf \"%.6f\", $rx_gb + $tx_gb}") ;;
                esac
            else
                # 回退：无jq时使用oneline的本月值（可能与日志略有差异）
                mon_used=$(echo "$mon_line" | awk -F';' '{print $9}')
                used_val=$(echo "$mon_used" | awk '{print $1+0}')
                used_unit=$(echo "$mon_used" | awk '{print $2}')
                case "$used_unit" in
                    GiB|GB) used_gb=$used_val ;;
                    MiB|MB) used_gb=$(awk "BEGIN {printf \"%.3f\", $used_val/1024}") ;;
                    KiB|KB) used_gb=$(awk "BEGIN {printf \"%.6f\", $used_val/1048576}") ;;
                    *) used_gb=$(awk "BEGIN {printf \"%.3f\", $used_val}") ;;
                esac
            fi

            # 百分比与进度条
            if [ $(awk "BEGIN {print (${TRAFFIC_LIMIT}+0 > 0) ? 1 : 0}") -eq 1 ]; then
                percentage=$(awk "BEGIN {printf \"%.2f\", ($used_gb / ${TRAFFIC_LIMIT}) * 100}")
            else
                percentage=0
            fi
            echo ""
            echo "当月输入流量限制: ${TRAFFIC_LIMIT} GB | 容错范围: ${TRAFFIC_TOLERANCE} GB"
            echo "已用: ${used_gb} GB / ${TRAFFIC_LIMIT} GB (${percentage}%)"
            width=30
            filled=$(awk "BEGIN {v=$percentage; if (v<0) v=0; if (v>100) v=100; printf \"%d\", (v*$width)/100}")
            i=0; printf "   ["
            while [ $i -lt $filled ]; do printf "█"; i=$((i+1)); done
            while [ $i -lt $width ]; do printf " "; i=$((i+1)); done
            echo "]"
        fi
        
        # 显示告警状态
        echo ""
        echo "告警状态:"
        echo "  30%: ${ALERT_30_SENT:-false}"
        echo "  50%: ${ALERT_50_SENT:-false}"
        echo "  70%: ${ALERT_70_SENT:-false}"
        echo "  90%: ${ALERT_90_SENT:-false}"
        echo "  限速: ${LIMIT_ACTIVE:-false}"
    else
        echo "✗ 配置文件不存在"
        echo "  提示: 选择菜单选项1运行向导"
    fi
    echo ""; echo "=================================="; read -p "按回车键继续..." dummy
}

view_logs() {
    clear; echo "=================================="; echo "  TrafficCop 日志（前100行）"; echo "=================================="; echo "";
    if [ -f "$WORK_DIR/trafficcop.log" ]; then
        tail -n 100 "$WORK_DIR/trafficcop.log"
    else
        echo "日志文件不存在"
    fi
    echo ""; echo "=================================="; read -p "按回车键继续..." dummy
}

view_config() {
    clear; echo "=================================="; echo "  TrafficCop 配置"; echo "=================================="; echo ""; [ -f "$WORK_DIR/config.txt" ] && cat "$WORK_DIR/config.txt" || echo "配置文件不存在"; echo ""; echo "=================================="; read -p "按回车键继续..." dummy
}

update_scripts() {
    echo ""; echo "正在从本地目录更新脚本到 $WORK_DIR ..."
    mkdir -p "$WORK_DIR"
    if [ "$SCRIPT_DIR" = "$WORK_DIR" ]; then echo "当前已在工作目录，无需更新"; read -p "按回车键继续..." dummy; return; fi
    for f in manager-openwrt.sh trafficcop-openwrt.sh port_traffic_limit.sh view_port_traffic.sh port_traffic_helper.sh; do
        if [ -f "$SCRIPT_DIR/$f" ]; then
            cp "$SCRIPT_DIR/$f" "$WORK_DIR/$f"
        fi
    done
    chmod +x "$WORK_DIR"/*.sh 2>/dev/null
    echo "✓ 已更新脚本到 $WORK_DIR"
    read -p "按回车键继续..." dummy
}

show_menu() {
    clear; echo "=================================="; echo "  TrafficCop for OpenWrt"; echo "  版本: $SCRIPT_VERSION"; echo "=================================="; echo "";
    echo "1. 安装+配置向导"; echo "2. 配置推送通知"; echo "3. 端口流量管理"; echo "4. 查看端口流量"; echo "5. 查看运行状态"; echo "6. 查看日志"; echo "7. 查看配置"; echo "8. 停止所有服务"; echo "9. 启动所有服务"; echo "10. 完全卸载"; echo "11. 重置已推送标记"; echo "0. 退出"; echo "";
}

configure_webhook() {
    while true; do
        clear
        echo "=================================="
        echo "  配置推送通知"
        echo "=================================="
        echo ""
        
        mkdir -p "$WORK_DIR"
        [ -f "$WORK_DIR/config.txt" ] && . "$WORK_DIR/config.txt"
        
        # 显示当前配置
        if [ -n "$WEBHOOK_TYPE" ]; then
            echo "当前推送类型: $WEBHOOK_TYPE"
            echo "推送启用: $WEBHOOK_ENABLED"
            echo ""
        fi
        
        # 选择推送类型
        echo "请选择推送服务类型:"
        echo "1) PushDeer"
        echo "2) Bark (iOS)"
        echo "3) Bark (自定义服务器)"
        echo "4) 测试推送"
        echo "5) 禁用推送"
        echo "6) 启用推送"
        echo "0) 返回主菜单"
        echo ""
        printf "请选择 [0-5]: "
        read choice
        
        case "$choice" in
            0)
                return
                ;;
            1)
                WEBHOOK_TYPE="pushdeer"
                echo ""
                echo "--- 配置 PushDeer 推送 ---"
                echo "获取pushkey: 登录 https://www.pushdeer.com 获取"
                echo ""
                printf "PushDeer URL (默认: https://api2.pushdeer.com): "
                read WEBHOOK_URL
                WEBHOOK_URL=${WEBHOOK_URL:-https://api2.pushdeer.com}
                printf "PushDeer PushKey: "
                read WEBHOOK_KEY
                if [ -z "$WEBHOOK_KEY" ]; then
                    echo "错误: PushKey不能为空"
                    read -p "按回车键返回..." dummy
                    continue
                fi
                WEBHOOK_ENABLED="true"
                ;;
            2)
                WEBHOOK_TYPE="bark"
                echo ""
                echo "--- 配置 Bark 推送 (官方服务器) ---"
                echo "获取Device Key: 打开Bark App > 复制Device Key"
                echo ""
                printf "Bark Device Key: "
                read BARK_DEVICE_KEY
                if [ -z "$BARK_DEVICE_KEY" ]; then
                    echo "错误: Device Key不能为空"
                    read -p "按回车键返回..." dummy
                    continue
                fi
                WEBHOOK_URL="https://api.day.app"
                WEBHOOK_KEY="$BARK_DEVICE_KEY"
                WEBHOOK_ENABLED="true"
                ;;
            3)
                WEBHOOK_TYPE="bark"
                echo ""
                echo "--- 配置 Bark 推送 (自定义服务器) ---"
                echo ""
                printf "Bark服务器URL (如: http://193.122.116.100:38080): "
                read WEBHOOK_URL
                if [ -z "$WEBHOOK_URL" ]; then
                    echo "错误: 服务器URL不能为空"
                    read -p "按回车键返回..." dummy
                    continue
                fi
                printf "Bark Device Key: "
                read BARK_DEVICE_KEY
                if [ -z "$BARK_DEVICE_KEY" ]; then
                    echo "错误: Device Key不能为空"
                    read -p "按回车键返回..." dummy
                    continue
                fi
                WEBHOOK_KEY="$BARK_DEVICE_KEY"
                WEBHOOK_ENABLED="true"
                ;;
            4)
                # 测试推送
                echo ""
                if [ "$WEBHOOK_ENABLED" != "true" ]; then
                    echo "× 推送未启用，请先配置推送服务"
                else
                    echo "正在发送测试消息..."
                    "$WORK_DIR/trafficcop-openwrt.sh" --test-webhook
                fi
                read -p "按回车键继续..." dummy
                continue
                ;;
            5)
                WEBHOOK_TYPE="none"
                WEBHOOK_ENABLED="false"
                WEBHOOK_URL=""
                WEBHOOK_KEY=""
                BARK_DEVICE_KEY=""
                echo ""
                echo "推送通知已禁用"
                ;;
            6)
                WEBHOOK_ENABLED="true"
                echo ""
                echo "推送通知已启用（保留原有配置）"
                ;;
            *)
                echo "无效选择"
                read -p "按回车键继续..." dummy
                continue
                ;;
        esac
        
        # 其他配置 (仅在非测试操作时)
        if [ "$choice" != "4" ] && [ "$WEBHOOK_ENABLED" = "true" ]; then
            echo ""
            printf "启用每日报告? (true/false) [false]: "
            read DAILY_REPORT_ENABLED
            DAILY_REPORT_ENABLED=${DAILY_REPORT_ENABLED:-false}
            
            if [ "$DAILY_REPORT_ENABLED" = "true" ]; then
                printf "每日报告时间 (HH:MM) [08:00]: "
                read DAILY_REPORT_TIME
                DAILY_REPORT_TIME=${DAILY_REPORT_TIME:-08:00}
            fi
        fi
        
        # 保存配置 - 使用更可靠的方法 (仅在非测试操作时)
        if [ "$choice" != "4" ]; then
            if [ -f "$WORK_DIR/config.txt" ]; then
                # 读取现有配置，更新webhook相关项
                local tmp_file="$WORK_DIR/config.txt.tmp"
                
                # 复制非webhook配置
                grep -v '^WEBHOOK_TYPE=' "$WORK_DIR/config.txt" | \
                grep -v '^WEBHOOK_URL=' | \
                grep -v '^WEBHOOK_KEY=' | \
                grep -v '^WEBHOOK_ENABLED=' | \
                grep -v '^BARK_DEVICE_KEY=' | \
                grep -v '^DAILY_REPORT_ENABLED=' | \
                grep -v '^DAILY_REPORT_TIME=' > "$tmp_file"
                
                # 追加新的webhook配置
                cat >> "$tmp_file" << EOF
WEBHOOK_TYPE=$WEBHOOK_TYPE
WEBHOOK_URL=$WEBHOOK_URL
WEBHOOK_KEY=$WEBHOOK_KEY
WEBHOOK_ENABLED=$WEBHOOK_ENABLED
BARK_DEVICE_KEY=$BARK_DEVICE_KEY
DAILY_REPORT_ENABLED=$DAILY_REPORT_ENABLED
DAILY_REPORT_TIME=$DAILY_REPORT_TIME
EOF
# 清理孤立布尔行
sed -i '/^true$/d;/^false$/d' "$WORK_DIR/config.txt"
                
                # 原子替换
                mv "$tmp_file" "$WORK_DIR/config.txt"
            else
                # 配置文件不存在，创建新的
                cat > "$WORK_DIR/config.txt" << EOF
WEBHOOK_TYPE=$WEBHOOK_TYPE
WEBHOOK_URL=$WEBHOOK_URL
WEBHOOK_KEY=$WEBHOOK_KEY
WEBHOOK_ENABLED=$WEBHOOK_ENABLED
BARK_DEVICE_KEY=$BARK_DEVICE_KEY
DAILY_REPORT_ENABLED=$DAILY_REPORT_ENABLED
DAILY_REPORT_TIME=$DAILY_REPORT_TIME
EOF
            fi
            
            echo ""
            echo "✓ 推送配置已更新"
            
            # 测试推送功能
            if [ "$WEBHOOK_ENABLED" = "true" ]; then
                echo ""
                printf "是否发送测试消息? (y/n) [y]: "
                read test_push
                if [ "$test_push" != "n" ] && [ "$test_push" != "N" ]; then
                    echo ""
                    echo "正在发送测试消息..."
                    "$WORK_DIR/trafficcop-openwrt.sh" --test-webhook
                    echo "请检查是否收到推送通知"
                fi
            fi
            
            echo ""
            printf "按回车键继续..."
            read dummy
        fi
    done
}

uninstall() {
    clear; echo "=================================="; echo "  警告：完全卸载"; echo "=================================="; echo ""; read -p "确定要继续吗？(yes/no): " confirm; if [ "$confirm" = "yes" ]; then stop_all_services; rm -rf "$WORK_DIR"; rm -f /var/log/trafficcop*.log; echo "✓ TrafficCop已完全卸载"; else echo "取消卸载"; fi; echo ""; read -p "按回车键继续..." dummy
}

main() {
    check_root; create_work_dir
    while true; do
        show_menu; read -p "请选择操作 [0-11]: " choice
        case $choice in
            1) 
                # 只在首次运行时安装依赖
                if [ ! -f "$WORK_DIR/.installed" ]; then
                    "$WORK_DIR/trafficcop-openwrt.sh" --install
                    touch "$WORK_DIR/.installed"
                else
                    # 已安装，跳过依赖检查
                    echo "依赖已安装，跳过检查..."
                fi
                "$WORK_DIR/trafficcop-openwrt.sh" --config
                read -p "按回车键继续..." dummy
                ;;
            2) configure_webhook ;;
            3) [ -x "$WORK_DIR/port_traffic_limit.sh" ] && "$WORK_DIR/port_traffic_limit.sh" || echo "未找到端口管理脚本"; read -p "按回车键继续..." dummy ;;
            4) [ -x "$WORK_DIR/view_port_traffic.sh" ] && "$WORK_DIR/view_port_traffic.sh" || echo "未找到端口查看脚本"; read -p "按回车键继续..." dummy ;;
            5) view_status ;;
            6) view_logs ;;
            7) view_config ;;
            8) stop_all_services ;;
            9) start_all_services ;;
            10) uninstall; break ;;
            11) "$WORK_DIR/trafficcop-openwrt.sh" --reset-alerts; read -p "按回车键继续..." dummy ;;
            0) echo "退出"; break ;;
            *) echo "无效选择"; sleep 1 ;;
        esac
    done
}

main "$@"
