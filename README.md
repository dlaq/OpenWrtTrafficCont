TrafficCop-OpenWrt

概述
- OpenWrt 路由上的流量监控与限速脚本集合（非常驻，cron 每分钟运行）
- 支持按网卡总流量统计/限速和按端口流量统计/限速
- 支持 PushDeer 与 Bark 推送（含标题/铃声/分组/图标个性化）
- 日志写入当前目录：trafficcop.log（主流程），trafficcop_port.log（端口）并自动限制最大约1MB

仓库结构与职责
- trafficcop-openwrt.sh：核心监控与限速
  - 读取 config.txt，使用 vnstat 统计接口流量（支持 outbound/inbound/total/max）
  - 按 TRAFFIC_LIMIT 与 TRAFFIC_TOLERANCE 判定 30/50/70/90% 阈值，触发推送
  - LIMIT_MODE=tc 时应用 tbf/htb 限速；支持 --reset-alerts 重置阈值标记（不改限速）
  - 每日报告（DAILY_REPORT_ENABLED/DAILY_REPORT_TIME）并可合并端口流量详情
- manager-openwrt.sh：交互式主菜单
  - 安装依赖、配置、查看状态/日志/配置、启停服务、重置已推送标记
  - 运行状态页的“已用”值与核心脚本保持一致算法（按 PERIOD_START_DAY 聚合）
- port_traffic_limit.sh：端口流量监控/阈值告警/限速
  - 使用 iptables 累计端口流量，按 JSON 配置（ports_config.json）独立阈值与限速
  - 周期切换时自动清零 iptables 计数并重建规则，.state 目录保存去抖标记
- view_port_traffic.sh：端口流量查看（含进度条/JSON 输出）
- port_traffic_helper.sh：为主脚本/日报准备端口摘要与详情
- push_config.txt：Bark 个性化配置（可选）

数据流与依赖
- 主流量：vnstat（/var/lib/vnstat/<IF>）按 PERIOD_START_DAY 聚合；cron 每分钟运行
- 端口流量：iptables 计数器；port_traffic_limit.sh 每分钟运行
- 推送：send_webhook（核心）与 send_webhook_port（端口）统一封装
- 限速：tc tbf/htb；端口限速按 class 1:<port后三位>
- 依赖：opkg install vnstat jq tc-bpf 或 tc-tiny iptables-nft（视机型）

安装与启动
- 将整个目录放到路由：/root/TrafficCop-OpenWrt 并 chmod +x *.sh
- 运行 ./manager-openwrt.sh
  - 1 安装+配置向导（选择 MAIN_INTERFACE、TRAFFIC_MODE、TRAFFIC_LIMIT 等）
  - 2 配置推送（PushDeer/Bark；可启用每日推送）
  - 9 启动所有服务（写入 crontab）：
    * * * * * /root/TrafficCop-OpenWrt/trafficcop-openwrt.sh --run
    * * * * * /root/TrafficCop-OpenWrt/port_traffic_limit.sh --cron
- 确保 vnstatd 运行：/etc/init.d/vnstat enable && /etc/init.d/vnstat start

配置文件（config.txt）字段说明
- TRAFFIC_MODE=outbound|inbound|total|max 流量统计模式
- TRAFFIC_PERIOD=monthly|quarterly|yearly 统计周期
- PERIOD_START_DAY=1..28 周期起算日（非1号起算用此对齐）
- TRAFFIC_LIMIT=数字 GB 总限额
- TRAFFIC_TOLERANCE=数字 GB 容错（提前预警/触发行为的阈值 = 限额-容错）
- LIMIT_SPEED=数字 kbit/s 限速值（LIMIT_MODE=tc 时生效）
- MAIN_INTERFACE=br-lan/pppoe-wan 等 主统计接口（与出网口一致）
- LIMIT_MODE=tc|shutdown 限速/关机模式
- WEBHOOK_TYPE=pushdeer|bark|none 推送类型
- WEBHOOK_URL=推送服务地址（PushDeer/Bark 自定义）
- WEBHOOK_KEY=PushDeer pushkey 或 Bark 设备 key
- WEBHOOK_ENABLED=true|false 是否启用推送
- BARK_DEVICE_KEY=Bark 设备 key（等同 WEBHOOK_KEY，可二选一）
- DAILY_REPORT_ENABLED=true|false 每日报告开关
- DAILY_REPORT_TIME=HH:MM 每日报告时间
- ALERT_30_SENT/50_SENT/70_SENT/90_SENT=true|false 阈值已推送标志
- LIMIT_ACTIVE=true|false 当前限速状态标记
- LAST_PERIOD_ID=周期标识（脚本维护）
- MSG_PREFIX_INFO/…/DAILY 消息前缀，留空则按默认：[流量提醒] / [流量警告] / [流量严重警告] / [流量] / [流量每日报告]
- TIMEZONE=Asia/Shanghai（可选；缺省跟随系统）

Bark 个性化（push_config.txt）
- BARK_TITLE=标题（默认：流量）
- BARK_SOUND=铃声（如 alarm）
- BARK_GROUP=分组（默认：流量）
- BARK_ICON=自定义图标 URL

端口配置（ports_config.json）示例
{
  "ports": [
    {
      "port": 80,
      "description": "http",
      "traffic_limit": 0.09,
      "traffic_tolerance": 0.00,
      "traffic_mode": "total",
      "traffic_period": "monthly",
      "period_start_day": 1,
      "limit_speed": 20,
      "main_interface": "br-lan",
      "limit_mode": "tc"
    }
  ]
}

常用命令
- 立即运行一次：./trafficcop-openwrt.sh --run
- 重置阈值标记（不改变限速）：./trafficcop-openwrt.sh --reset-alerts
- 端口查看：./view_port_traffic.sh（或 --json 输出）
- 端口监控手动运行：./port_traffic_limit.sh --cron
- vnstat 自检：vnstat --iflist; vnstat -i br-lan -s/-d/-m; vnstat -i br-lan --json d

注意事项 / 已知问题
- 手动修改系统时间会破坏 vnstat 数据库时间序列；若报 Invalid database daily date order，需重建数据库：
  /etc/init.d/vnstat stop && rm -f /var/lib/vnstat/br-lan /var/lib/vnstat/.br-lan && vnstat -u -i br-lan && /etc/init.d/vnstat start
- MAIN_INTERFACE 必须为实际出网接口，否则主流量统计为0；端口统计不依赖 vnstat
- 每日报告与阈值推送遵循相同用量算法（与状态页一致）

变更日志
- 统一默认消息前缀为“流量*”，Bark 换行编码修复，多行日报格式优化
- 运行状态页“已用”与主脚本算法统一
- 端口周期切换自动清零 iptables 计数
- 日志写入当前目录并限制大小

时间
- 生成时间: 2025-11-06T15:50:29.874Z
