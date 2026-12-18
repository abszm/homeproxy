#!/bin/sh
# HomeProxy 官方原版：自定义路由（custom）全部选项配置脚本
#
# 只做一件事：把自定义路由的全部选项一次写好。节点不归脚本管：
# 脚本不添加、不删除、不选择任何节点。四个分组 ai / social / media / proxy
# 的路由节点会建好并留空，运行后去 LuCI「路由节点」页给每个分组各选一个
# 你自己的节点，保存并应用即可（四个分组不能选同一个节点，界面也不允许重复）。
# 重跑脚本时，已选好的节点绑定会保留，不会被清掉。
#
# 写好的选项：
#   路由设置：custom 模式、全端口、Redirect TCP + TProxy UDP、IPv6 关、
#             国内流量防火墙绕过、UDP 超时 300 秒、默认出站 proxy、
#             节点地址用 WAN DNS 解析（防 DNS 死循环）
#   路由节点：ai / social / media / proxy 四个，全部启用，节点留空待选，
#             域名解析 default-dns + 优先 IPv4，上游出站直连
#   路由规则（按顺序匹配）：
#     1. 系统进程 NetworkManager / systemd-resolved / dnsmasq -> 直连
#     2. 私有地址 -> 直连
#     3. geosite:cn 国内域名 -> 直连
#     4. AI 域名 -> ai
#     5. 社交域名（含 Telegram IP 段）-> social
#     6. 流媒体域名 -> media
#     7. UHD / GitHub 域名 -> proxy
#     8. 兜底 -> proxy
#   DNS 设置：优先 IPv4、默认 DNS 走 proxy 分组的 DoH、缓存开
#   DNS 服务器：china-dns（223.5.5.5 UDP 直连）、
#               proxy-dns（8.8.8.8 DoH，经 proxy 分组）
#   DNS 规则：geosite:cn -> china-dns，其余 -> proxy-dns
#   规则集：geosite-cn 远程二进制规则集，经 proxy 分组下载，每天更新
#
# 用法（路由器上，官方 HomeProxy 已装好）：
#   wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh
#   或下载后： sh homeproxy-custom-routing.sh
#   HP_NO_RESTART=1 sh homeproxy-custom-routing.sh
#     只写配置不重启。
#
# 重启行为：四个分组都已选好节点时，脚本写完会自动重启并自检，失败回滚；
# 还有分组没选节点时不重启（空节点重启服务起不来），等你在 LuCI 选好
# 节点保存应用后服务自动重启。
#
# 注意：
#   - 会清掉旧的 routing_node / ruleset / routing_rule / dns_server / dns_rule
#     并按上面重建（已选的节点绑定保留）；节点本身、访问控制不动。
#     写之前自动备份 /etc/config/homeproxy。
#   - 进程名规则在路由器上只对本机进程有效，局域网设备的进程名看不到；
#     NetworkManager / systemd-resolved 在 OpenWrt 上通常不存在，留着无害。
#   - AI 组包含 google.com，Google 大部分服务都会进 ai；只想让 Gemini
#     进 ai 的话删掉下面 rr_04_ai 里的 google.com 一行再跑。
set -u

CFG="${HP_CFG:-/etc/config/homeproxy}"
INIT="${HP_INIT:-/etc/init.d/homeproxy}"

say() { echo "$1"; }
die() { echo "[FAIL] $1" >&2; exit 1; }

case "${1:-}" in
	-h|--help)
		sed -n '2,52p' "$0"
		exit 0
		;;
esac

[ -f "$CFG" ] || die "找不到 $CFG，官方 HomeProxy 还没装好"
command -v uci >/dev/null 2>&1 || die "找不到 uci，这不是 OpenWrt/ImmortalWrt"
[ -x "$INIT" ] || die "找不到 $INIT，插件没装好"

# ---- 保留已选好的节点绑定（重跑不丢），其余选项全部重写 ----
# 节点 section 列表，仅用来校验旧绑定指向的节点是否还存在，不做任何选择。
NODES=""
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=node$/ {print $2}'); do
	NODES="$NODES $s"
done

node_exists() {
	for n in $NODES; do
		[ "$n" = "$1" ] && return 0
	done
	return 1
}

# 读旧绑定：节点已被删的绑定作废，留空待重新选。
old_binding() { # $1 = routing_node section
	v=$(uci -q get "homeproxy.$1.node" 2>/dev/null)
	if [ -n "$v" ] && [ "$v" != "urltest" ] && ! node_exists "$v"; then
		echo "提醒: $1 原来选的节点 $v 已不存在，绑定留空，请重新选。" >&2
		v=""
	fi
	echo "$v"
}

AI_NODE_OLD=$(old_binding rn_ai)
SOCIAL_NODE_OLD=$(old_binding rn_social)
MEDIA_NODE_OLD=$(old_binding rn_media)
PROXY_NODE_OLD=$(old_binding rn_proxy)

# URLTest 绑定的附带选项一并保留
preserve_urltest() { # $1 = routing_node section，输出 "nodes|url|interval|tolerance|idle|interrupt"
	nodes=$(uci -q get "homeproxy.$1.urltest_nodes" 2>/dev/null)
	url=$(uci -q get "homeproxy.$1.urltest_url" 2>/dev/null)
	interval=$(uci -q get "homeproxy.$1.urltest_interval" 2>/dev/null)
	tolerance=$(uci -q get "homeproxy.$1.urltest_tolerance" 2>/dev/null)
	idle=$(uci -q get "homeproxy.$1.urltest_idle_timeout" 2>/dev/null)
	interrupt=$(uci -q get "homeproxy.$1.urltest_interrupt_exist_connections" 2>/dev/null)
	echo "$nodes|${url:-https://www.gstatic.com/generate_204}|${interval:-180}|${tolerance:-50}|${idle:-1800}|${interrupt:-0}"
}

AI_UT=$(preserve_urltest rn_ai)
SOCIAL_UT=$(preserve_urltest rn_social)
MEDIA_UT=$(preserve_urltest rn_media)
PROXY_UT=$(preserve_urltest rn_proxy)

# ---- 备份与回滚 ----
TS=$(date +%Y%m%d%H%M%S)
BAK="$CFG.bak.$TS"
cp "$CFG" "$BAK" || die "备份失败"
say "已备份: $BAK"

rollback() {
	say "部署失败，回滚到 $BAK"
	cp "$BAK" "$CFG"
	"$INIT" restart >/dev/null 2>&1
	exit 1
}

# 清掉旧的自定义路由条目（节点本身、访问控制不动）
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=(routing_node|ruleset|routing_rule|dns_server|dns_rule)$/ {print $2}'); do
	uci -q delete "homeproxy.$s"
done

uci batch <<UCI_BATCH
set homeproxy.config.main_node='nil'
set homeproxy.config.routing_mode='custom'
set homeproxy.config.routing_port=''
set homeproxy.config.proxy_mode='redirect_tproxy'
set homeproxy.config.ipv6_support='0'
set homeproxy.routing.tcpip_stack='system'
set homeproxy.routing.endpoint_independent_nat='1'
set homeproxy.routing.udp_timeout='300'
set homeproxy.routing.bypass_cn_traffic='1'
set homeproxy.routing.domain_strategy=''
set homeproxy.routing.default_outbound='rn_proxy'
set homeproxy.routing.default_outbound_dns='default-dns'
set homeproxy.dns.default_strategy='prefer_ipv4'
set homeproxy.dns.default_server='dns_proxy'
set homeproxy.dns.disable_cache='0'
set homeproxy.dns.disable_cache_expire='0'
set homeproxy.dns.client_subnet=''
set homeproxy.dns.cache_file_store_rdrc='0'
set homeproxy.dns.cache_file_rdrc_timeout=''
set homeproxy.rn_ai='routing_node'
set homeproxy.rn_ai.label='ai'
set homeproxy.rn_ai.enabled='1'
set homeproxy.rn_ai.node='$AI_NODE_OLD'
set homeproxy.rn_ai.domain_resolver='default-dns'
set homeproxy.rn_ai.domain_strategy='prefer_ipv4'
set homeproxy.rn_ai.outbound=''
set homeproxy.rn_social='routing_node'
set homeproxy.rn_social.label='social'
set homeproxy.rn_social.enabled='1'
set homeproxy.rn_social.node='$SOCIAL_NODE_OLD'
set homeproxy.rn_social.domain_resolver='default-dns'
set homeproxy.rn_social.domain_strategy='prefer_ipv4'
set homeproxy.rn_social.outbound=''
set homeproxy.rn_media='routing_node'
set homeproxy.rn_media.label='media'
set homeproxy.rn_media.enabled='1'
set homeproxy.rn_media.node='$MEDIA_NODE_OLD'
set homeproxy.rn_media.domain_resolver='default-dns'
set homeproxy.rn_media.domain_strategy='prefer_ipv4'
set homeproxy.rn_media.outbound=''
set homeproxy.rn_proxy='routing_node'
set homeproxy.rn_proxy.label='proxy'
set homeproxy.rn_proxy.enabled='1'
set homeproxy.rn_proxy.node='$PROXY_NODE_OLD'
set homeproxy.rn_proxy.domain_resolver='default-dns'
set homeproxy.rn_proxy.domain_strategy='prefer_ipv4'
set homeproxy.rn_proxy.outbound=''
set homeproxy.rs_geosite_cn='ruleset'
set homeproxy.rs_geosite_cn.label='geosite-cn'
set homeproxy.rs_geosite_cn.enabled='1'
set homeproxy.rs_geosite_cn.type='remote'
set homeproxy.rs_geosite_cn.format='binary'
set homeproxy.rs_geosite_cn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-geolocation-cn.srs'
set homeproxy.rs_geosite_cn.outbound='rn_proxy'
set homeproxy.rs_geosite_cn.update_interval='1d'
set homeproxy.dns_china='dns_server'
set homeproxy.dns_china.label='china-dns'
set homeproxy.dns_china.enabled='1'
set homeproxy.dns_china.type='udp'
set homeproxy.dns_china.server='223.5.5.5'
set homeproxy.dns_china.server_port='53'
set homeproxy.dns_china.outbound='direct-out'
set homeproxy.dns_china.address_resolver='default-dns'
set homeproxy.dns_china.address_strategy='prefer_ipv4'
set homeproxy.dns_proxy='dns_server'
set homeproxy.dns_proxy.label='proxy-dns'
set homeproxy.dns_proxy.enabled='1'
set homeproxy.dns_proxy.type='https'
set homeproxy.dns_proxy.server='8.8.8.8'
set homeproxy.dns_proxy.server_port='443'
set homeproxy.dns_proxy.path='/dns-query'
set homeproxy.dns_proxy.tls_sni='dns.google'
set homeproxy.dns_proxy.outbound='rn_proxy'
set homeproxy.dns_proxy.address_resolver='default-dns'
set homeproxy.dns_proxy.address_strategy='prefer_ipv4'
set homeproxy.dr_01_geosite_cn='dns_rule'
set homeproxy.dr_01_geosite_cn.label='direct-geosite-cn'
set homeproxy.dr_01_geosite_cn.enabled='1'
set homeproxy.dr_01_geosite_cn.mode='default'
add_list homeproxy.dr_01_geosite_cn.rule_set='rs_geosite_cn'
set homeproxy.dr_01_geosite_cn.action='route'
set homeproxy.dr_01_geosite_cn.server='dns_china'
set homeproxy.dr_01_geosite_cn.domain_strategy='prefer_ipv4'
set homeproxy.dr_01_geosite_cn.dns_disable_cache='0'
set homeproxy.rr_01_process='routing_rule'
set homeproxy.rr_01_process.label='must_direct-系统进程'
set homeproxy.rr_01_process.enabled='1'
set homeproxy.rr_01_process.mode='default'
add_list homeproxy.rr_01_process.process_name='NetworkManager'
add_list homeproxy.rr_01_process.process_name='systemd-resolved'
add_list homeproxy.rr_01_process.process_name='dnsmasq'
set homeproxy.rr_01_process.action='route'
set homeproxy.rr_01_process.outbound='direct-out'
set homeproxy.rr_02_private='routing_rule'
set homeproxy.rr_02_private.label='direct-私有地址'
set homeproxy.rr_02_private.enabled='1'
set homeproxy.rr_02_private.mode='default'
set homeproxy.rr_02_private.ip_is_private='1'
set homeproxy.rr_02_private.action='route'
set homeproxy.rr_02_private.outbound='direct-out'
set homeproxy.rr_03_geosite_cn='routing_rule'
set homeproxy.rr_03_geosite_cn.label='direct-geosite-cn'
set homeproxy.rr_03_geosite_cn.enabled='1'
set homeproxy.rr_03_geosite_cn.mode='default'
add_list homeproxy.rr_03_geosite_cn.rule_set='rs_geosite_cn'
set homeproxy.rr_03_geosite_cn.action='route'
set homeproxy.rr_03_geosite_cn.outbound='direct-out'
set homeproxy.rr_04_ai='routing_rule'
set homeproxy.rr_04_ai.label='ai'
set homeproxy.rr_04_ai.enabled='1'
set homeproxy.rr_04_ai.mode='default'
add_list homeproxy.rr_04_ai.domain_suffix='gemini.google.com'
add_list homeproxy.rr_04_ai.domain_suffix='google.com'
add_list homeproxy.rr_04_ai.domain_suffix='chatgpt.com'
add_list homeproxy.rr_04_ai.domain_suffix='openai.com'
add_list homeproxy.rr_04_ai.domain_suffix='oaistatic.com'
add_list homeproxy.rr_04_ai.domain_suffix='oaiusercontent.com'
add_list homeproxy.rr_04_ai.domain_suffix='grok.com'
add_list homeproxy.rr_04_ai.domain_suffix='x.ai'
set homeproxy.rr_04_ai.action='route'
set homeproxy.rr_04_ai.outbound='rn_ai'
set homeproxy.rr_05_social='routing_rule'
set homeproxy.rr_05_social.label='social'
set homeproxy.rr_05_social.enabled='1'
set homeproxy.rr_05_social.mode='default'
add_list homeproxy.rr_05_social.domain_suffix='x.com'
add_list homeproxy.rr_05_social.domain_suffix='twitter.com'
add_list homeproxy.rr_05_social.domain_suffix='twimg.com'
add_list homeproxy.rr_05_social.domain_suffix='t.co'
add_list homeproxy.rr_05_social.domain_suffix='tiktok.com'
add_list homeproxy.rr_05_social.domain_suffix='tiktokv.com'
add_list homeproxy.rr_05_social.domain_suffix='tiktokcdn.com'
add_list homeproxy.rr_05_social.domain_suffix='byteoversea.com'
add_list homeproxy.rr_05_social.domain_suffix='ibyteimg.com'
add_list homeproxy.rr_05_social.domain_suffix='muscdn.com'
add_list homeproxy.rr_05_social.domain_suffix='telegram.org'
add_list homeproxy.rr_05_social.domain_suffix='telegram.me'
add_list homeproxy.rr_05_social.domain_suffix='t.me'
add_list homeproxy.rr_05_social.domain_suffix='tdesktop.com'
add_list homeproxy.rr_05_social.domain_suffix='telegra.ph'
add_list homeproxy.rr_05_social.domain_suffix='telesco.pe'
set homeproxy.rr_05_social.action='route'
set homeproxy.rr_05_social.outbound='rn_social'
set homeproxy.rr_06_social_tg_ip='routing_rule'
set homeproxy.rr_06_social_tg_ip.label='social-Telegram-IP'
set homeproxy.rr_06_social_tg_ip.enabled='1'
set homeproxy.rr_06_social_tg_ip.mode='default'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='91.105.192.0/23'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='91.108.4.0/22'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='91.108.8.0/22'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='91.108.16.0/22'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='91.108.12.0/22'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='91.108.20.0/22'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='91.108.56.0/22'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='149.154.160.0/20'
add_list homeproxy.rr_06_social_tg_ip.ip_cidr='185.76.151.0/24'
set homeproxy.rr_06_social_tg_ip.action='route'
set homeproxy.rr_06_social_tg_ip.outbound='rn_social'
set homeproxy.rr_07_media='routing_rule'
set homeproxy.rr_07_media.label='media'
set homeproxy.rr_07_media.enabled='1'
set homeproxy.rr_07_media.mode='default'
add_list homeproxy.rr_07_media.domain_suffix='netflix.com'
add_list homeproxy.rr_07_media.domain_suffix='netflix.net'
add_list homeproxy.rr_07_media.domain_suffix='nflxext.com'
add_list homeproxy.rr_07_media.domain_suffix='nflximg.com'
add_list homeproxy.rr_07_media.domain_suffix='nflximg.net'
add_list homeproxy.rr_07_media.domain_suffix='nflxso.net'
add_list homeproxy.rr_07_media.domain_suffix='nflxvideo.net'
add_list homeproxy.rr_07_media.domain_suffix='youtube.com'
add_list homeproxy.rr_07_media.domain_suffix='youtu.be'
add_list homeproxy.rr_07_media.domain_suffix='googlevideo.com'
add_list homeproxy.rr_07_media.domain_suffix='ytimg.com'
add_list homeproxy.rr_07_media.domain_suffix='disneyplus.com'
add_list homeproxy.rr_07_media.domain_suffix='disney-plus.net'
add_list homeproxy.rr_07_media.domain_suffix='dssott.com'
add_list homeproxy.rr_07_media.domain_suffix='bamgrid.com'
add_list homeproxy.rr_07_media.domain_suffix='primevideo.com'
add_list homeproxy.rr_07_media.domain_suffix='amazonvideo.com'
add_list homeproxy.rr_07_media.domain_suffix='media-amazon.com'
add_list homeproxy.rr_07_media.domain_suffix='aiv-cdn.net'
add_list homeproxy.rr_07_media.domain_suffix='spotify.com'
add_list homeproxy.rr_07_media.domain_suffix='spotifycdn.com'
add_list homeproxy.rr_07_media.domain_suffix='scdn.co'
add_list homeproxy.rr_07_media.domain_suffix='max.com'
add_list homeproxy.rr_07_media.domain_suffix='hbomax.com'
add_list homeproxy.rr_07_media.domain_suffix='api.hbo.com'
add_list homeproxy.rr_07_media.domain_suffix='tv.apple.com'
add_list homeproxy.rr_07_media.domain_suffix='tidal.com'
add_list homeproxy.rr_07_media.domain_suffix='deezer.com'
add_list homeproxy.rr_07_media.domain_suffix='dzcdn.net'
add_list homeproxy.rr_07_media.domain_suffix='audible.com'
set homeproxy.rr_07_media.action='route'
set homeproxy.rr_07_media.outbound='rn_media'
set homeproxy.rr_08_proxy='routing_rule'
set homeproxy.rr_08_proxy.label='proxy'
set homeproxy.rr_08_proxy.enabled='1'
set homeproxy.rr_08_proxy.mode='default'
add_list homeproxy.rr_08_proxy.domain_suffix='uhdnow.com'
add_list homeproxy.rr_08_proxy.domain_suffix='uhdgo.com'
add_list homeproxy.rr_08_proxy.domain_suffix='github.com'
add_list homeproxy.rr_08_proxy.domain_suffix='github.io'
add_list homeproxy.rr_08_proxy.domain_suffix='githubusercontent.com'
add_list homeproxy.rr_08_proxy.domain_suffix='githubassets.com'
add_list homeproxy.rr_08_proxy.domain_suffix='ghcr.io'
set homeproxy.rr_08_proxy.action='route'
set homeproxy.rr_08_proxy.outbound='rn_proxy'
UCI_BATCH
[ $? -eq 0 ] || rollback

# 恢复 URLTest 附带选项
restore_urltest() { # $1 = section，$2 = 绑定值，$3 = preserve_urltest 输出
	[ "$2" = "urltest" ] || return 0
	nodes=$(echo "$3" | cut -d'|' -f1)
	for n in $nodes; do
		uci add_list "homeproxy.$1.urltest_nodes=$n"
	done
	uci set "homeproxy.$1.urltest_url=$(echo "$3" | cut -d'|' -f2)"
	uci set "homeproxy.$1.urltest_interval=$(echo "$3" | cut -d'|' -f3)"
	uci set "homeproxy.$1.urltest_tolerance=$(echo "$3" | cut -d'|' -f4)"
	uci set "homeproxy.$1.urltest_idle_timeout=$(echo "$3" | cut -d'|' -f5)"
	uci set "homeproxy.$1.urltest_interrupt_exist_connections=$(echo "$3" | cut -d'|' -f6)"
}

restore_urltest rn_ai "$AI_NODE_OLD" "$AI_UT"
restore_urltest rn_social "$SOCIAL_NODE_OLD" "$SOCIAL_UT"
restore_urltest rn_media "$MEDIA_NODE_OLD" "$MEDIA_UT"
restore_urltest rn_proxy "$PROXY_NODE_OLD" "$PROXY_UT"

uci commit homeproxy || rollback
say "自定义路由全部选项已写入。"
say "  ai     -> ${AI_NODE_OLD:-（未选节点）}"
say "  social -> ${SOCIAL_NODE_OLD:-（未选节点）}"
say "  media  -> ${MEDIA_NODE_OLD:-（未选节点）}"
say "  proxy  -> ${PROXY_NODE_OLD:-（未选节点）}"

# 检查绑定是否齐全且不重复
MISSING=""
[ -z "$AI_NODE_OLD" ] && MISSING="$MISSING ai"
[ -z "$SOCIAL_NODE_OLD" ] && MISSING="$MISSING social"
[ -z "$MEDIA_NODE_OLD" ] && MISSING="$MISSING media"
[ -z "$PROXY_NODE_OLD" ] && MISSING="$MISSING proxy"

DUP=""
for a in "$AI_NODE_OLD" "$SOCIAL_NODE_OLD" "$MEDIA_NODE_OLD" "$PROXY_NODE_OLD"; do
	[ -n "$a" ] || continue
	count=0
	for b in "$AI_NODE_OLD" "$SOCIAL_NODE_OLD" "$MEDIA_NODE_OLD" "$PROXY_NODE_OLD"; do
		[ "$a" = "$b" ] && count=$((count + 1))
	done
	[ "$count" -gt 1 ] && DUP="$a"
done

if [ -n "$DUP" ]; then
	say "[注意] 多个分组选了同一个节点（$DUP），这样服务起不来，脚本没有重启。"
	say "去 LuCI「路由节点」页把四个分组改成各选一个不同的节点，保存并应用。"
	say "回滚: cp $BAK $CFG && $INIT restart"
	exit 0
fi

if [ -n "$MISSING" ]; then
	say "[下一步] 还有分组没选节点:$MISSING。脚本没有重启服务（空节点重启起不来）。"
	say "去 LuCI「路由节点」页给每个分组各选一个你自己的节点（四个不能选同一个），保存并应用后服务自动重启。"
	say "回滚: cp $BAK $CFG && $INIT restart"
	exit 0
fi

if [ "${HP_NO_RESTART:-0}" = "1" ]; then
	say "[OK] 四个分组节点都已选好，已按 HP_NO_RESTART=1 跳过重启，手动执行 $INIT restart 生效。"
	say "回滚: cp $BAK $CFG && $INIT restart"
	exit 0
fi

say "四个分组节点都已选好，重启 HomeProxy..."
"$INIT" restart >/dev/null 2>&1
sleep 6
if pidof sing-box >/dev/null 2>&1; then
	say "[OK] sing-box 已运行，自定义路由生效。"
	say "提醒: 旁路由用法下，测试电脑的网关和 DNS 都要指向这台 OpenWrt，浏览器 DoH 要关。"
	say "回滚: cp $BAK $CFG && $INIT restart"
else
	say "[FAIL] sing-box 没起来，最近日志:"
	tail -20 /var/run/homeproxy/homeproxy.log 2>/dev/null
	tail -20 /var/run/homeproxy/sing-box-c.log 2>/dev/null
	rollback
fi
