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
#   DNS 规则：系统进程、geosite:cn -> china-dns；
#             ai / social / media / proxy 域名 -> proxy-dns；其余 -> proxy-dns
#   规则集：26 个远程二进制规则集（以前的 25 个 + geosite-cn），
#             经 proxy 分组下载，每天更新，全部已分配到上面的路由/DNS 规则
#
# 命令（路由器上，官方 HomeProxy 已装好）：
#   安装/重配：
#     wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh
#     或下载后： sh homeproxy-custom-routing.sh [install]
#   更新（拉最新版脚本并重新配置，已选节点保留）：
#     wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh -s -- update
#     或： sh homeproxy-custom-routing.sh update
#   卸载（清掉自定义路由全部选项，恢复官方默认，节点保留）：
#     wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh -s -- uninstall
#     或： sh homeproxy-custom-routing.sh uninstall
#   HP_NO_RESTART=1 加在命令前：只写配置不重启。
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
#     进 ai 的话删掉下面 rr_06_ai 里的 google.com 一行再跑。
set -u

SCRIPT_VERSION="2026.12.18-3"
CFG="${HP_CFG:-/etc/config/homeproxy}"
INIT="${HP_INIT:-/etc/init.d/homeproxy}"

say() { echo "$1"; }
die() { echo "[FAIL] $1" >&2; exit 1; }

case "${1:-}" in
	-h|--help|help)
		sed -n '2,60p' "$0"
		exit 0
		;;
esac

[ -f "$CFG" ] || die "找不到 $CFG，官方 HomeProxy 还没装好"
command -v uci >/dev/null 2>&1 || die "找不到 uci，这不是 OpenWrt/ImmortalWrt"
[ -x "$INIT" ] || die "找不到 $INIT，插件没装好"

# ---- 更新：拉最新版脚本并重新配置（已选节点绑定在安装流程里保留） ----
do_update() {
	tmp="/tmp/homeproxy-custom-routing.update.sh"
	url="${HP_UPDATE_URL:-https://raw.githubusercontent.com/abszm/homeproxy/main/homeproxy-custom-routing.sh?t=$(date +%s)}"
	fallback="https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh"
	say "当前版本 $SCRIPT_VERSION，正在拉取最新版..."
	download() { # $1 = url
		if command -v wget >/dev/null 2>&1; then
			wget -qO "$tmp" "$1"
		elif command -v curl >/dev/null 2>&1; then
			curl -fsSL -o "$tmp" "$1"
		else
			die "找不到 wget 或 curl，没法下载更新"
		fi
	}
	if ! download "$url"; then
		say "raw 地址拉取失败，改用 jsDelivr..."
		download "$fallback" || die "下载更新失败，配置未改动"
	fi
	[ "$(head -n 1 "$tmp" 2>/dev/null)" = "#!/bin/sh" ] || die "下载到的不是脚本文件，配置未改动"
	sh -n "$tmp" || die "下载到的脚本语法不对，配置未改动"
	new_version=$(grep -m1 '^SCRIPT_VERSION=' "$tmp" | cut -d'"' -f2)
	say "最新版本 ${new_version:-未知}，开始重新配置..."
	exec sh "$tmp" install
}

# ---- 卸载：清掉自定义路由全部选项，恢复官方默认，节点保留 ----
do_uninstall() {
	ts=$(date +%Y%m%d%H%M%S)
	bak="$CFG.bak.uninstall.$ts"
	cp "$CFG" "$bak" || die "备份失败"
	say "已备份: $bak"

	for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=(routing_node|ruleset|routing_rule|dns_server|dns_rule)$/ {print $2}'); do
		uci -q delete "homeproxy.$s"
	done

	uci batch <<'UCI_BATCH'
set homeproxy.config.main_node='nil'
set homeproxy.config.main_udp_node='same'
set homeproxy.config.dns_server='8.8.8.8'
set homeproxy.config.china_dns_server='223.5.5.5'
set homeproxy.config.routing_mode='bypass_mainland_china'
set homeproxy.config.routing_port='common'
set homeproxy.config.proxy_mode='redirect_tproxy'
set homeproxy.config.ipv6_support='1'
set homeproxy.routing.tcpip_stack='system'
set homeproxy.routing.endpoint_independent_nat='1'
set homeproxy.routing.udp_timeout=''
set homeproxy.routing.bypass_cn_traffic='0'
set homeproxy.routing.domain_strategy=''
set homeproxy.routing.default_outbound='direct-out'
set homeproxy.routing.default_outbound_dns='default-dns'
set homeproxy.dns.default_strategy='prefer_ipv4'
set homeproxy.dns.default_server='default-dns'
set homeproxy.dns.disable_cache='0'
set homeproxy.dns.disable_cache_expire='0'
set homeproxy.dns.client_subnet=''
set homeproxy.dns.cache_file_store_rdrc='0'
set homeproxy.dns.cache_file_rdrc_timeout=''
UCI_BATCH
	if [ $? -ne 0 ]; then
		say "卸载失败，回滚到 $bak"
		cp "$bak" "$CFG"
		"$INIT" restart >/dev/null 2>&1
		exit 1
	fi
	uci commit homeproxy || die "uci commit 失败"

	if [ "${HP_NO_RESTART:-0}" = "1" ]; then
		say "[OK] 自定义路由已卸载，已按 HP_NO_RESTART=1 跳过重启。"
	else
		# 主节点为 nil 时服务本就不启动，restart 返回非零是预期状态
		"$INIT" restart >/dev/null 2>&1
		say "[OK] 自定义路由已卸载，恢复官方默认（绕过大陆模式、主节点未选，代理已停）。"
	fi
	say "你的节点都保留着。想重新用代理：LuCI 里选主节点，或重跑安装命令。"
	say "恢复卸载前配置: cp $bak $CFG && $INIT restart"
	exit 0
}

case "${1:-install}" in
	install) ;;
	update) do_update ;;
	uninstall|remove) do_uninstall ;;
	*) die "未知命令: $1（可用: install / update / uninstall）" ;;
esac

say "HomeProxy 自定义路由配置脚本 $SCRIPT_VERSION"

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
set homeproxy.hp_rs_gs_private='ruleset'
set homeproxy.hp_rs_gs_private.label='geosite-private'
set homeproxy.hp_rs_gs_private.enabled='1'
set homeproxy.hp_rs_gs_private.type='remote'
set homeproxy.hp_rs_gs_private.format='binary'
set homeproxy.hp_rs_gs_private.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-private.srs'
set homeproxy.hp_rs_gs_private.outbound='rn_proxy'
set homeproxy.hp_rs_gs_private.update_interval='1d'
set homeproxy.hp_rs_gi_private='ruleset'
set homeproxy.hp_rs_gi_private.label='geoip-private'
set homeproxy.hp_rs_gi_private.enabled='1'
set homeproxy.hp_rs_gi_private.type='remote'
set homeproxy.hp_rs_gi_private.format='binary'
set homeproxy.hp_rs_gi_private.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geoip@rule-set/geoip-private.srs'
set homeproxy.hp_rs_gi_private.outbound='rn_proxy'
set homeproxy.hp_rs_gi_private.update_interval='1d'
set homeproxy.hp_rs_gs_cat_games_cn='ruleset'
set homeproxy.hp_rs_gs_cat_games_cn.label='geosite-category-games@cn'
set homeproxy.hp_rs_gs_cat_games_cn.enabled='1'
set homeproxy.hp_rs_gs_cat_games_cn.type='remote'
set homeproxy.hp_rs_gs_cat_games_cn.format='binary'
set homeproxy.hp_rs_gs_cat_games_cn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-games%40cn.srs'
set homeproxy.hp_rs_gs_cat_games_cn.outbound='rn_proxy'
set homeproxy.hp_rs_gs_cat_games_cn.update_interval='1d'
set homeproxy.hp_rs_gs_cat_game_dl='ruleset'
set homeproxy.hp_rs_gs_cat_game_dl.label='geosite-category-game-platforms-download'
set homeproxy.hp_rs_gs_cat_game_dl.enabled='1'
set homeproxy.hp_rs_gs_cat_game_dl.type='remote'
set homeproxy.hp_rs_gs_cat_game_dl.format='binary'
set homeproxy.hp_rs_gs_cat_game_dl.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-game-platforms-download.srs'
set homeproxy.hp_rs_gs_cat_game_dl.outbound='rn_proxy'
set homeproxy.hp_rs_gs_cat_game_dl.update_interval='1d'
set homeproxy.hp_rs_gs_cat_public_tracker='ruleset'
set homeproxy.hp_rs_gs_cat_public_tracker.label='geosite-category-public-tracker'
set homeproxy.hp_rs_gs_cat_public_tracker.enabled='1'
set homeproxy.hp_rs_gs_cat_public_tracker.type='remote'
set homeproxy.hp_rs_gs_cat_public_tracker.format='binary'
set homeproxy.hp_rs_gs_cat_public_tracker.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-public-tracker.srs'
set homeproxy.hp_rs_gs_cat_public_tracker.outbound='rn_proxy'
set homeproxy.hp_rs_gs_cat_public_tracker.update_interval='1d'
set homeproxy.hp_rs_gs_cat_ai_cn='ruleset'
set homeproxy.hp_rs_gs_cat_ai_cn.label='geosite-category-ai-cn'
set homeproxy.hp_rs_gs_cat_ai_cn.enabled='1'
set homeproxy.hp_rs_gs_cat_ai_cn.type='remote'
set homeproxy.hp_rs_gs_cat_ai_cn.format='binary'
set homeproxy.hp_rs_gs_cat_ai_cn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-ai-cn.srs'
set homeproxy.hp_rs_gs_cat_ai_cn.outbound='rn_proxy'
set homeproxy.hp_rs_gs_cat_ai_cn.update_interval='1d'
set homeproxy.hp_rs_gs_xai='ruleset'
set homeproxy.hp_rs_gs_xai.label='geosite-xai'
set homeproxy.hp_rs_gs_xai.enabled='1'
set homeproxy.hp_rs_gs_xai.type='remote'
set homeproxy.hp_rs_gs_xai.format='binary'
set homeproxy.hp_rs_gs_xai.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-xai.srs'
set homeproxy.hp_rs_gs_xai.outbound='rn_proxy'
set homeproxy.hp_rs_gs_xai.update_interval='1d'
set homeproxy.hp_rs_gs_openai='ruleset'
set homeproxy.hp_rs_gs_openai.label='geosite-openai'
set homeproxy.hp_rs_gs_openai.enabled='1'
set homeproxy.hp_rs_gs_openai.type='remote'
set homeproxy.hp_rs_gs_openai.format='binary'
set homeproxy.hp_rs_gs_openai.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-openai.srs'
set homeproxy.hp_rs_gs_openai.outbound='rn_proxy'
set homeproxy.hp_rs_gs_openai.update_interval='1d'
set homeproxy.hp_rs_gs_bing='ruleset'
set homeproxy.hp_rs_gs_bing.label='geosite-bing'
set homeproxy.hp_rs_gs_bing.enabled='1'
set homeproxy.hp_rs_gs_bing.type='remote'
set homeproxy.hp_rs_gs_bing.format='binary'
set homeproxy.hp_rs_gs_bing.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-bing.srs'
set homeproxy.hp_rs_gs_bing.outbound='rn_proxy'
set homeproxy.hp_rs_gs_bing.update_interval='1d'
set homeproxy.hp_rs_gs_anthropic='ruleset'
set homeproxy.hp_rs_gs_anthropic.label='geosite-anthropic'
set homeproxy.hp_rs_gs_anthropic.enabled='1'
set homeproxy.hp_rs_gs_anthropic.type='remote'
set homeproxy.hp_rs_gs_anthropic.format='binary'
set homeproxy.hp_rs_gs_anthropic.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-anthropic.srs'
set homeproxy.hp_rs_gs_anthropic.outbound='rn_proxy'
set homeproxy.hp_rs_gs_anthropic.update_interval='1d'
set homeproxy.hp_rs_gs_gemini='ruleset'
set homeproxy.hp_rs_gs_gemini.label='geosite-google-gemini'
set homeproxy.hp_rs_gs_gemini.enabled='1'
set homeproxy.hp_rs_gs_gemini.type='remote'
set homeproxy.hp_rs_gs_gemini.format='binary'
set homeproxy.hp_rs_gs_gemini.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-google-gemini.srs'
set homeproxy.hp_rs_gs_gemini.outbound='rn_proxy'
set homeproxy.hp_rs_gs_gemini.update_interval='1d'
set homeproxy.hp_rs_gs_cat_ai_notcn='ruleset'
set homeproxy.hp_rs_gs_cat_ai_notcn.label='geosite-category-ai-!cn'
set homeproxy.hp_rs_gs_cat_ai_notcn.enabled='1'
set homeproxy.hp_rs_gs_cat_ai_notcn.type='remote'
set homeproxy.hp_rs_gs_cat_ai_notcn.format='binary'
set homeproxy.hp_rs_gs_cat_ai_notcn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-ai-%21cn.srs'
set homeproxy.hp_rs_gs_cat_ai_notcn.outbound='rn_proxy'
set homeproxy.hp_rs_gs_cat_ai_notcn.update_interval='1d'
set homeproxy.hp_rs_gs_steam='ruleset'
set homeproxy.hp_rs_gs_steam.label='geosite-steam'
set homeproxy.hp_rs_gs_steam.enabled='1'
set homeproxy.hp_rs_gs_steam.type='remote'
set homeproxy.hp_rs_gs_steam.format='binary'
set homeproxy.hp_rs_gs_steam.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-steam.srs'
set homeproxy.hp_rs_gs_steam.outbound='rn_proxy'
set homeproxy.hp_rs_gs_steam.update_interval='1d'
set homeproxy.hp_rs_gs_cat_games='ruleset'
set homeproxy.hp_rs_gs_cat_games.label='geosite-category-games'
set homeproxy.hp_rs_gs_cat_games.enabled='1'
set homeproxy.hp_rs_gs_cat_games.type='remote'
set homeproxy.hp_rs_gs_cat_games.format='binary'
set homeproxy.hp_rs_gs_cat_games.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-games.srs'
set homeproxy.hp_rs_gs_cat_games.outbound='rn_proxy'
set homeproxy.hp_rs_gs_cat_games.update_interval='1d'
set homeproxy.hp_rs_gs_youtube='ruleset'
set homeproxy.hp_rs_gs_youtube.label='geosite-youtube'
set homeproxy.hp_rs_gs_youtube.enabled='1'
set homeproxy.hp_rs_gs_youtube.type='remote'
set homeproxy.hp_rs_gs_youtube.format='binary'
set homeproxy.hp_rs_gs_youtube.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-youtube.srs'
set homeproxy.hp_rs_gs_youtube.outbound='rn_proxy'
set homeproxy.hp_rs_gs_youtube.update_interval='1d'
set homeproxy.hp_rs_gs_apple_tvplus='ruleset'
set homeproxy.hp_rs_gs_apple_tvplus.label='geosite-apple-tvplus'
set homeproxy.hp_rs_gs_apple_tvplus.enabled='1'
set homeproxy.hp_rs_gs_apple_tvplus.type='remote'
set homeproxy.hp_rs_gs_apple_tvplus.format='binary'
set homeproxy.hp_rs_gs_apple_tvplus.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-apple-tvplus.srs'
set homeproxy.hp_rs_gs_apple_tvplus.outbound='rn_proxy'
set homeproxy.hp_rs_gs_apple_tvplus.update_interval='1d'
set homeproxy.hp_rs_gs_tiktok='ruleset'
set homeproxy.hp_rs_gs_tiktok.label='geosite-tiktok'
set homeproxy.hp_rs_gs_tiktok.enabled='1'
set homeproxy.hp_rs_gs_tiktok.type='remote'
set homeproxy.hp_rs_gs_tiktok.format='binary'
set homeproxy.hp_rs_gs_tiktok.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-tiktok.srs'
set homeproxy.hp_rs_gs_tiktok.outbound='rn_proxy'
set homeproxy.hp_rs_gs_tiktok.update_interval='1d'
set homeproxy.hp_rs_gs_netflix='ruleset'
set homeproxy.hp_rs_gs_netflix.label='geosite-netflix'
set homeproxy.hp_rs_gs_netflix.enabled='1'
set homeproxy.hp_rs_gs_netflix.type='remote'
set homeproxy.hp_rs_gs_netflix.format='binary'
set homeproxy.hp_rs_gs_netflix.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-netflix.srs'
set homeproxy.hp_rs_gs_netflix.outbound='rn_proxy'
set homeproxy.hp_rs_gs_netflix.update_interval='1d'
set homeproxy.hp_rs_gi_netflix='ruleset'
set homeproxy.hp_rs_gi_netflix.label='geoip-netflix'
set homeproxy.hp_rs_gi_netflix.enabled='1'
set homeproxy.hp_rs_gi_netflix.type='remote'
set homeproxy.hp_rs_gi_netflix.format='binary'
set homeproxy.hp_rs_gi_netflix.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geoip@rule-set/geoip-netflix.srs'
set homeproxy.hp_rs_gi_netflix.outbound='rn_proxy'
set homeproxy.hp_rs_gi_netflix.update_interval='1d'
set homeproxy.hp_rs_gs_disney='ruleset'
set homeproxy.hp_rs_gs_disney.label='geosite-disney'
set homeproxy.hp_rs_gs_disney.enabled='1'
set homeproxy.hp_rs_gs_disney.type='remote'
set homeproxy.hp_rs_gs_disney.format='binary'
set homeproxy.hp_rs_gs_disney.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-disney.srs'
set homeproxy.hp_rs_gs_disney.outbound='rn_proxy'
set homeproxy.hp_rs_gs_disney.update_interval='1d'
set homeproxy.hp_rs_gs_hbo='ruleset'
set homeproxy.hp_rs_gs_hbo.label='geosite-hbo'
set homeproxy.hp_rs_gs_hbo.enabled='1'
set homeproxy.hp_rs_gs_hbo.type='remote'
set homeproxy.hp_rs_gs_hbo.format='binary'
set homeproxy.hp_rs_gs_hbo.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-hbo.srs'
set homeproxy.hp_rs_gs_hbo.outbound='rn_proxy'
set homeproxy.hp_rs_gs_hbo.update_interval='1d'
set homeproxy.hp_rs_gs_primevideo='ruleset'
set homeproxy.hp_rs_gs_primevideo.label='geosite-primevideo'
set homeproxy.hp_rs_gs_primevideo.enabled='1'
set homeproxy.hp_rs_gs_primevideo.type='remote'
set homeproxy.hp_rs_gs_primevideo.format='binary'
set homeproxy.hp_rs_gs_primevideo.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-primevideo.srs'
set homeproxy.hp_rs_gs_primevideo.outbound='rn_proxy'
set homeproxy.hp_rs_gs_primevideo.update_interval='1d'
set homeproxy.hp_rs_gs_spotify='ruleset'
set homeproxy.hp_rs_gs_spotify.label='geosite-spotify'
set homeproxy.hp_rs_gs_spotify.enabled='1'
set homeproxy.hp_rs_gs_spotify.type='remote'
set homeproxy.hp_rs_gs_spotify.format='binary'
set homeproxy.hp_rs_gs_spotify.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-spotify.srs'
set homeproxy.hp_rs_gs_spotify.outbound='rn_proxy'
set homeproxy.hp_rs_gs_spotify.update_interval='1d'
set homeproxy.hp_rs_gs_bahamut='ruleset'
set homeproxy.hp_rs_gs_bahamut.label='geosite-bahamut'
set homeproxy.hp_rs_gs_bahamut.enabled='1'
set homeproxy.hp_rs_gs_bahamut.type='remote'
set homeproxy.hp_rs_gs_bahamut.format='binary'
set homeproxy.hp_rs_gs_bahamut.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-bahamut.srs'
set homeproxy.hp_rs_gs_bahamut.outbound='rn_proxy'
set homeproxy.hp_rs_gs_bahamut.update_interval='1d'
set homeproxy.hp_rs_gs_geolocation_notcn='ruleset'
set homeproxy.hp_rs_gs_geolocation_notcn.label='geosite-geolocation-!cn'
set homeproxy.hp_rs_gs_geolocation_notcn.enabled='1'
set homeproxy.hp_rs_gs_geolocation_notcn.type='remote'
set homeproxy.hp_rs_gs_geolocation_notcn.format='binary'
set homeproxy.hp_rs_gs_geolocation_notcn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-geolocation-%21cn.srs'
set homeproxy.hp_rs_gs_geolocation_notcn.outbound='rn_proxy'
set homeproxy.hp_rs_gs_geolocation_notcn.update_interval='1d'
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
set homeproxy.dr_01_process='dns_rule'
set homeproxy.dr_01_process.label='must_direct-系统进程'
set homeproxy.dr_01_process.enabled='1'
set homeproxy.dr_01_process.mode='default'
add_list homeproxy.dr_01_process.process_name='NetworkManager'
add_list homeproxy.dr_01_process.process_name='systemd-resolved'
add_list homeproxy.dr_01_process.process_name='dnsmasq'
set homeproxy.dr_01_process.action='route'
set homeproxy.dr_01_process.server='dns_china'
set homeproxy.dr_01_process.domain_strategy='prefer_ipv4'
set homeproxy.dr_01_process.dns_disable_cache='0'
set homeproxy.dr_02_direct_rs='dns_rule'
set homeproxy.dr_02_direct_rs.label='direct-国内规则集'
set homeproxy.dr_02_direct_rs.enabled='1'
set homeproxy.dr_02_direct_rs.mode='default'
add_list homeproxy.dr_02_direct_rs.rule_set='hp_rs_gs_private'
add_list homeproxy.dr_02_direct_rs.rule_set='hp_rs_gs_cat_games_cn'
add_list homeproxy.dr_02_direct_rs.rule_set='hp_rs_gs_cat_game_dl'
add_list homeproxy.dr_02_direct_rs.rule_set='hp_rs_gs_cat_public_tracker'
add_list homeproxy.dr_02_direct_rs.rule_set='hp_rs_gs_cat_ai_cn'
add_list homeproxy.dr_02_direct_rs.rule_set='rs_geosite_cn'
set homeproxy.dr_02_direct_rs.action='route'
set homeproxy.dr_02_direct_rs.server='dns_china'
set homeproxy.dr_02_direct_rs.domain_strategy='prefer_ipv4'
set homeproxy.dr_02_direct_rs.dns_disable_cache='0'
set homeproxy.dr_03_ai='dns_rule'
set homeproxy.dr_03_ai.label='ai'
set homeproxy.dr_03_ai.enabled='1'
set homeproxy.dr_03_ai.mode='default'
add_list homeproxy.dr_03_ai.domain_suffix='gemini.google.com'
add_list homeproxy.dr_03_ai.domain_suffix='google.com'
add_list homeproxy.dr_03_ai.domain_suffix='chatgpt.com'
add_list homeproxy.dr_03_ai.domain_suffix='openai.com'
add_list homeproxy.dr_03_ai.domain_suffix='oaistatic.com'
add_list homeproxy.dr_03_ai.domain_suffix='oaiusercontent.com'
add_list homeproxy.dr_03_ai.domain_suffix='grok.com'
add_list homeproxy.dr_03_ai.domain_suffix='x.ai'
set homeproxy.dr_03_ai.action='route'
set homeproxy.dr_03_ai.server='dns_proxy'
set homeproxy.dr_03_ai.domain_strategy='prefer_ipv4'
set homeproxy.dr_03_ai.dns_disable_cache='0'
set homeproxy.dr_04_ai_rs='dns_rule'
set homeproxy.dr_04_ai_rs.label='ai-规则集'
set homeproxy.dr_04_ai_rs.enabled='1'
set homeproxy.dr_04_ai_rs.mode='default'
add_list homeproxy.dr_04_ai_rs.rule_set='hp_rs_gs_xai'
add_list homeproxy.dr_04_ai_rs.rule_set='hp_rs_gs_openai'
add_list homeproxy.dr_04_ai_rs.rule_set='hp_rs_gs_bing'
add_list homeproxy.dr_04_ai_rs.rule_set='hp_rs_gs_anthropic'
add_list homeproxy.dr_04_ai_rs.rule_set='hp_rs_gs_gemini'
add_list homeproxy.dr_04_ai_rs.rule_set='hp_rs_gs_cat_ai_notcn'
set homeproxy.dr_04_ai_rs.action='route'
set homeproxy.dr_04_ai_rs.server='dns_proxy'
set homeproxy.dr_04_ai_rs.domain_strategy='prefer_ipv4'
set homeproxy.dr_04_ai_rs.dns_disable_cache='0'
set homeproxy.dr_05_social='dns_rule'
set homeproxy.dr_05_social.label='social'
set homeproxy.dr_05_social.enabled='1'
set homeproxy.dr_05_social.mode='default'
add_list homeproxy.dr_05_social.domain_suffix='x.com'
add_list homeproxy.dr_05_social.domain_suffix='twitter.com'
add_list homeproxy.dr_05_social.domain_suffix='twimg.com'
add_list homeproxy.dr_05_social.domain_suffix='t.co'
add_list homeproxy.dr_05_social.domain_suffix='tiktok.com'
add_list homeproxy.dr_05_social.domain_suffix='tiktokv.com'
add_list homeproxy.dr_05_social.domain_suffix='tiktokcdn.com'
add_list homeproxy.dr_05_social.domain_suffix='byteoversea.com'
add_list homeproxy.dr_05_social.domain_suffix='ibyteimg.com'
add_list homeproxy.dr_05_social.domain_suffix='muscdn.com'
add_list homeproxy.dr_05_social.domain_suffix='telegram.org'
add_list homeproxy.dr_05_social.domain_suffix='telegram.me'
add_list homeproxy.dr_05_social.domain_suffix='t.me'
add_list homeproxy.dr_05_social.domain_suffix='tdesktop.com'
add_list homeproxy.dr_05_social.domain_suffix='telegra.ph'
add_list homeproxy.dr_05_social.domain_suffix='telesco.pe'
set homeproxy.dr_05_social.action='route'
set homeproxy.dr_05_social.server='dns_proxy'
set homeproxy.dr_05_social.domain_strategy='prefer_ipv4'
set homeproxy.dr_05_social.dns_disable_cache='0'
set homeproxy.dr_06_social_rs='dns_rule'
set homeproxy.dr_06_social_rs.label='social-规则集'
set homeproxy.dr_06_social_rs.enabled='1'
set homeproxy.dr_06_social_rs.mode='default'
add_list homeproxy.dr_06_social_rs.rule_set='hp_rs_gs_tiktok'
set homeproxy.dr_06_social_rs.action='route'
set homeproxy.dr_06_social_rs.server='dns_proxy'
set homeproxy.dr_06_social_rs.domain_strategy='prefer_ipv4'
set homeproxy.dr_06_social_rs.dns_disable_cache='0'
set homeproxy.dr_07_media='dns_rule'
set homeproxy.dr_07_media.label='media'
set homeproxy.dr_07_media.enabled='1'
set homeproxy.dr_07_media.mode='default'
add_list homeproxy.dr_07_media.domain_suffix='netflix.com'
add_list homeproxy.dr_07_media.domain_suffix='netflix.net'
add_list homeproxy.dr_07_media.domain_suffix='nflxext.com'
add_list homeproxy.dr_07_media.domain_suffix='nflximg.com'
add_list homeproxy.dr_07_media.domain_suffix='nflximg.net'
add_list homeproxy.dr_07_media.domain_suffix='nflxso.net'
add_list homeproxy.dr_07_media.domain_suffix='nflxvideo.net'
add_list homeproxy.dr_07_media.domain_suffix='youtube.com'
add_list homeproxy.dr_07_media.domain_suffix='youtu.be'
add_list homeproxy.dr_07_media.domain_suffix='googlevideo.com'
add_list homeproxy.dr_07_media.domain_suffix='ytimg.com'
add_list homeproxy.dr_07_media.domain_suffix='disneyplus.com'
add_list homeproxy.dr_07_media.domain_suffix='disney-plus.net'
add_list homeproxy.dr_07_media.domain_suffix='dssott.com'
add_list homeproxy.dr_07_media.domain_suffix='bamgrid.com'
add_list homeproxy.dr_07_media.domain_suffix='primevideo.com'
add_list homeproxy.dr_07_media.domain_suffix='amazonvideo.com'
add_list homeproxy.dr_07_media.domain_suffix='media-amazon.com'
add_list homeproxy.dr_07_media.domain_suffix='aiv-cdn.net'
add_list homeproxy.dr_07_media.domain_suffix='spotify.com'
add_list homeproxy.dr_07_media.domain_suffix='spotifycdn.com'
add_list homeproxy.dr_07_media.domain_suffix='scdn.co'
add_list homeproxy.dr_07_media.domain_suffix='max.com'
add_list homeproxy.dr_07_media.domain_suffix='hbomax.com'
add_list homeproxy.dr_07_media.domain_suffix='api.hbo.com'
add_list homeproxy.dr_07_media.domain_suffix='tv.apple.com'
add_list homeproxy.dr_07_media.domain_suffix='tidal.com'
add_list homeproxy.dr_07_media.domain_suffix='deezer.com'
add_list homeproxy.dr_07_media.domain_suffix='dzcdn.net'
add_list homeproxy.dr_07_media.domain_suffix='audible.com'
set homeproxy.dr_07_media.action='route'
set homeproxy.dr_07_media.server='dns_proxy'
set homeproxy.dr_07_media.domain_strategy='prefer_ipv4'
set homeproxy.dr_07_media.dns_disable_cache='0'
set homeproxy.dr_08_media_rs='dns_rule'
set homeproxy.dr_08_media_rs.label='media-规则集'
set homeproxy.dr_08_media_rs.enabled='1'
set homeproxy.dr_08_media_rs.mode='default'
add_list homeproxy.dr_08_media_rs.rule_set='hp_rs_gs_youtube'
add_list homeproxy.dr_08_media_rs.rule_set='hp_rs_gs_apple_tvplus'
add_list homeproxy.dr_08_media_rs.rule_set='hp_rs_gs_netflix'
add_list homeproxy.dr_08_media_rs.rule_set='hp_rs_gs_disney'
add_list homeproxy.dr_08_media_rs.rule_set='hp_rs_gs_hbo'
add_list homeproxy.dr_08_media_rs.rule_set='hp_rs_gs_primevideo'
add_list homeproxy.dr_08_media_rs.rule_set='hp_rs_gs_spotify'
add_list homeproxy.dr_08_media_rs.rule_set='hp_rs_gs_bahamut'
set homeproxy.dr_08_media_rs.action='route'
set homeproxy.dr_08_media_rs.server='dns_proxy'
set homeproxy.dr_08_media_rs.domain_strategy='prefer_ipv4'
set homeproxy.dr_08_media_rs.dns_disable_cache='0'
set homeproxy.dr_09_steam_store='dns_rule'
set homeproxy.dr_09_steam_store.label='proxy-Steam商店'
set homeproxy.dr_09_steam_store.enabled='1'
set homeproxy.dr_09_steam_store.mode='default'
add_list homeproxy.dr_09_steam_store.domain_suffix='steampowered.com'
add_list homeproxy.dr_09_steam_store.domain_suffix='steamcommunity.com'
add_list homeproxy.dr_09_steam_store.domain_suffix='steamstatic.com'
add_list homeproxy.dr_09_steam_store.domain_suffix='steamusercontent.com'
set homeproxy.dr_09_steam_store.action='route'
set homeproxy.dr_09_steam_store.server='dns_proxy'
set homeproxy.dr_09_steam_store.domain_strategy='prefer_ipv4'
set homeproxy.dr_09_steam_store.dns_disable_cache='0'
set homeproxy.dr_10_games_rs='dns_rule'
set homeproxy.dr_10_games_rs.label='direct-游戏规则集'
set homeproxy.dr_10_games_rs.enabled='1'
set homeproxy.dr_10_games_rs.mode='default'
add_list homeproxy.dr_10_games_rs.rule_set='hp_rs_gs_steam'
add_list homeproxy.dr_10_games_rs.rule_set='hp_rs_gs_cat_games'
set homeproxy.dr_10_games_rs.action='route'
set homeproxy.dr_10_games_rs.server='dns_china'
set homeproxy.dr_10_games_rs.domain_strategy='prefer_ipv4'
set homeproxy.dr_10_games_rs.dns_disable_cache='0'
set homeproxy.dr_11_proxy='dns_rule'
set homeproxy.dr_11_proxy.label='proxy'
set homeproxy.dr_11_proxy.enabled='1'
set homeproxy.dr_11_proxy.mode='default'
add_list homeproxy.dr_11_proxy.domain_suffix='uhdnow.com'
add_list homeproxy.dr_11_proxy.domain_suffix='uhdgo.com'
add_list homeproxy.dr_11_proxy.domain_suffix='github.com'
add_list homeproxy.dr_11_proxy.domain_suffix='github.io'
add_list homeproxy.dr_11_proxy.domain_suffix='githubusercontent.com'
add_list homeproxy.dr_11_proxy.domain_suffix='githubassets.com'
add_list homeproxy.dr_11_proxy.domain_suffix='ghcr.io'
set homeproxy.dr_11_proxy.action='route'
set homeproxy.dr_11_proxy.server='dns_proxy'
set homeproxy.dr_11_proxy.domain_strategy='prefer_ipv4'
set homeproxy.dr_11_proxy.dns_disable_cache='0'
set homeproxy.dr_12_geolocation_notcn='dns_rule'
set homeproxy.dr_12_geolocation_notcn.label='proxy-国外规则集'
set homeproxy.dr_12_geolocation_notcn.enabled='1'
set homeproxy.dr_12_geolocation_notcn.mode='default'
add_list homeproxy.dr_12_geolocation_notcn.rule_set='hp_rs_gs_geolocation_notcn'
set homeproxy.dr_12_geolocation_notcn.action='route'
set homeproxy.dr_12_geolocation_notcn.server='dns_proxy'
set homeproxy.dr_12_geolocation_notcn.domain_strategy='prefer_ipv4'
set homeproxy.dr_12_geolocation_notcn.dns_disable_cache='0'
set homeproxy.rr_01_process='routing_rule'
set homeproxy.rr_01_process.label='must_direct-系统进程'
set homeproxy.rr_01_process.enabled='1'
set homeproxy.rr_01_process.mode='default'
add_list homeproxy.rr_01_process.process_name='NetworkManager'
add_list homeproxy.rr_01_process.process_name='systemd-resolved'
add_list homeproxy.rr_01_process.process_name='dnsmasq'
set homeproxy.rr_01_process.action='route'
set homeproxy.rr_01_process.outbound='direct-out'
set homeproxy.rr_02_private_ip='routing_rule'
set homeproxy.rr_02_private_ip.label='direct-私有地址'
set homeproxy.rr_02_private_ip.enabled='1'
set homeproxy.rr_02_private_ip.mode='default'
set homeproxy.rr_02_private_ip.ip_is_private='1'
set homeproxy.rr_02_private_ip.action='route'
set homeproxy.rr_02_private_ip.outbound='direct-out'
set homeproxy.rr_03_private_rs='routing_rule'
set homeproxy.rr_03_private_rs.label='direct-私有规则集'
set homeproxy.rr_03_private_rs.enabled='1'
set homeproxy.rr_03_private_rs.mode='default'
add_list homeproxy.rr_03_private_rs.rule_set='hp_rs_gs_private'
add_list homeproxy.rr_03_private_rs.rule_set='hp_rs_gi_private'
set homeproxy.rr_03_private_rs.action='route'
set homeproxy.rr_03_private_rs.outbound='direct-out'
set homeproxy.rr_04_direct_rs='routing_rule'
set homeproxy.rr_04_direct_rs.label='direct-国内游戏/下载/Tracker/国内AI'
set homeproxy.rr_04_direct_rs.enabled='1'
set homeproxy.rr_04_direct_rs.mode='default'
add_list homeproxy.rr_04_direct_rs.rule_set='hp_rs_gs_cat_games_cn'
add_list homeproxy.rr_04_direct_rs.rule_set='hp_rs_gs_cat_game_dl'
add_list homeproxy.rr_04_direct_rs.rule_set='hp_rs_gs_cat_public_tracker'
add_list homeproxy.rr_04_direct_rs.rule_set='hp_rs_gs_cat_ai_cn'
set homeproxy.rr_04_direct_rs.action='route'
set homeproxy.rr_04_direct_rs.outbound='direct-out'
set homeproxy.rr_05_geosite_cn='routing_rule'
set homeproxy.rr_05_geosite_cn.label='direct-geosite-cn'
set homeproxy.rr_05_geosite_cn.enabled='1'
set homeproxy.rr_05_geosite_cn.mode='default'
add_list homeproxy.rr_05_geosite_cn.rule_set='rs_geosite_cn'
set homeproxy.rr_05_geosite_cn.action='route'
set homeproxy.rr_05_geosite_cn.outbound='direct-out'
set homeproxy.rr_06_ai='routing_rule'
set homeproxy.rr_06_ai.label='ai'
set homeproxy.rr_06_ai.enabled='1'
set homeproxy.rr_06_ai.mode='default'
add_list homeproxy.rr_06_ai.domain_suffix='gemini.google.com'
add_list homeproxy.rr_06_ai.domain_suffix='google.com'
add_list homeproxy.rr_06_ai.domain_suffix='chatgpt.com'
add_list homeproxy.rr_06_ai.domain_suffix='openai.com'
add_list homeproxy.rr_06_ai.domain_suffix='oaistatic.com'
add_list homeproxy.rr_06_ai.domain_suffix='oaiusercontent.com'
add_list homeproxy.rr_06_ai.domain_suffix='grok.com'
add_list homeproxy.rr_06_ai.domain_suffix='x.ai'
set homeproxy.rr_06_ai.action='route'
set homeproxy.rr_06_ai.outbound='rn_ai'
set homeproxy.rr_07_ai_rs='routing_rule'
set homeproxy.rr_07_ai_rs.label='ai-规则集'
set homeproxy.rr_07_ai_rs.enabled='1'
set homeproxy.rr_07_ai_rs.mode='default'
add_list homeproxy.rr_07_ai_rs.rule_set='hp_rs_gs_xai'
add_list homeproxy.rr_07_ai_rs.rule_set='hp_rs_gs_openai'
add_list homeproxy.rr_07_ai_rs.rule_set='hp_rs_gs_bing'
add_list homeproxy.rr_07_ai_rs.rule_set='hp_rs_gs_anthropic'
add_list homeproxy.rr_07_ai_rs.rule_set='hp_rs_gs_gemini'
add_list homeproxy.rr_07_ai_rs.rule_set='hp_rs_gs_cat_ai_notcn'
set homeproxy.rr_07_ai_rs.action='route'
set homeproxy.rr_07_ai_rs.outbound='rn_ai'
set homeproxy.rr_08_social='routing_rule'
set homeproxy.rr_08_social.label='social'
set homeproxy.rr_08_social.enabled='1'
set homeproxy.rr_08_social.mode='default'
add_list homeproxy.rr_08_social.domain_suffix='x.com'
add_list homeproxy.rr_08_social.domain_suffix='twitter.com'
add_list homeproxy.rr_08_social.domain_suffix='twimg.com'
add_list homeproxy.rr_08_social.domain_suffix='t.co'
add_list homeproxy.rr_08_social.domain_suffix='tiktok.com'
add_list homeproxy.rr_08_social.domain_suffix='tiktokv.com'
add_list homeproxy.rr_08_social.domain_suffix='tiktokcdn.com'
add_list homeproxy.rr_08_social.domain_suffix='byteoversea.com'
add_list homeproxy.rr_08_social.domain_suffix='ibyteimg.com'
add_list homeproxy.rr_08_social.domain_suffix='muscdn.com'
add_list homeproxy.rr_08_social.domain_suffix='telegram.org'
add_list homeproxy.rr_08_social.domain_suffix='telegram.me'
add_list homeproxy.rr_08_social.domain_suffix='t.me'
add_list homeproxy.rr_08_social.domain_suffix='tdesktop.com'
add_list homeproxy.rr_08_social.domain_suffix='telegra.ph'
add_list homeproxy.rr_08_social.domain_suffix='telesco.pe'
set homeproxy.rr_08_social.action='route'
set homeproxy.rr_08_social.outbound='rn_social'
set homeproxy.rr_09_social_rs='routing_rule'
set homeproxy.rr_09_social_rs.label='social-规则集'
set homeproxy.rr_09_social_rs.enabled='1'
set homeproxy.rr_09_social_rs.mode='default'
add_list homeproxy.rr_09_social_rs.rule_set='hp_rs_gs_tiktok'
set homeproxy.rr_09_social_rs.action='route'
set homeproxy.rr_09_social_rs.outbound='rn_social'
set homeproxy.rr_10_social_tg_ip='routing_rule'
set homeproxy.rr_10_social_tg_ip.label='social-Telegram-IP'
set homeproxy.rr_10_social_tg_ip.enabled='1'
set homeproxy.rr_10_social_tg_ip.mode='default'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='91.105.192.0/23'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='91.108.4.0/22'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='91.108.8.0/22'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='91.108.16.0/22'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='91.108.12.0/22'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='91.108.20.0/22'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='91.108.56.0/22'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='149.154.160.0/20'
add_list homeproxy.rr_10_social_tg_ip.ip_cidr='185.76.151.0/24'
set homeproxy.rr_10_social_tg_ip.action='route'
set homeproxy.rr_10_social_tg_ip.outbound='rn_social'
set homeproxy.rr_11_media='routing_rule'
set homeproxy.rr_11_media.label='media'
set homeproxy.rr_11_media.enabled='1'
set homeproxy.rr_11_media.mode='default'
add_list homeproxy.rr_11_media.domain_suffix='netflix.com'
add_list homeproxy.rr_11_media.domain_suffix='netflix.net'
add_list homeproxy.rr_11_media.domain_suffix='nflxext.com'
add_list homeproxy.rr_11_media.domain_suffix='nflximg.com'
add_list homeproxy.rr_11_media.domain_suffix='nflximg.net'
add_list homeproxy.rr_11_media.domain_suffix='nflxso.net'
add_list homeproxy.rr_11_media.domain_suffix='nflxvideo.net'
add_list homeproxy.rr_11_media.domain_suffix='youtube.com'
add_list homeproxy.rr_11_media.domain_suffix='youtu.be'
add_list homeproxy.rr_11_media.domain_suffix='googlevideo.com'
add_list homeproxy.rr_11_media.domain_suffix='ytimg.com'
add_list homeproxy.rr_11_media.domain_suffix='disneyplus.com'
add_list homeproxy.rr_11_media.domain_suffix='disney-plus.net'
add_list homeproxy.rr_11_media.domain_suffix='dssott.com'
add_list homeproxy.rr_11_media.domain_suffix='bamgrid.com'
add_list homeproxy.rr_11_media.domain_suffix='primevideo.com'
add_list homeproxy.rr_11_media.domain_suffix='amazonvideo.com'
add_list homeproxy.rr_11_media.domain_suffix='media-amazon.com'
add_list homeproxy.rr_11_media.domain_suffix='aiv-cdn.net'
add_list homeproxy.rr_11_media.domain_suffix='spotify.com'
add_list homeproxy.rr_11_media.domain_suffix='spotifycdn.com'
add_list homeproxy.rr_11_media.domain_suffix='scdn.co'
add_list homeproxy.rr_11_media.domain_suffix='max.com'
add_list homeproxy.rr_11_media.domain_suffix='hbomax.com'
add_list homeproxy.rr_11_media.domain_suffix='api.hbo.com'
add_list homeproxy.rr_11_media.domain_suffix='tv.apple.com'
add_list homeproxy.rr_11_media.domain_suffix='tidal.com'
add_list homeproxy.rr_11_media.domain_suffix='deezer.com'
add_list homeproxy.rr_11_media.domain_suffix='dzcdn.net'
add_list homeproxy.rr_11_media.domain_suffix='audible.com'
set homeproxy.rr_11_media.action='route'
set homeproxy.rr_11_media.outbound='rn_media'
set homeproxy.rr_12_media_rs='routing_rule'
set homeproxy.rr_12_media_rs.label='media-规则集'
set homeproxy.rr_12_media_rs.enabled='1'
set homeproxy.rr_12_media_rs.mode='default'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gs_youtube'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gs_apple_tvplus'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gs_netflix'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gi_netflix'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gs_disney'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gs_hbo'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gs_primevideo'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gs_spotify'
add_list homeproxy.rr_12_media_rs.rule_set='hp_rs_gs_bahamut'
set homeproxy.rr_12_media_rs.action='route'
set homeproxy.rr_12_media_rs.outbound='rn_media'
set homeproxy.rr_13_steam_store='routing_rule'
set homeproxy.rr_13_steam_store.label='proxy-Steam商店'
set homeproxy.rr_13_steam_store.enabled='1'
set homeproxy.rr_13_steam_store.mode='default'
add_list homeproxy.rr_13_steam_store.domain_suffix='steampowered.com'
add_list homeproxy.rr_13_steam_store.domain_suffix='steamcommunity.com'
add_list homeproxy.rr_13_steam_store.domain_suffix='steamstatic.com'
add_list homeproxy.rr_13_steam_store.domain_suffix='steamusercontent.com'
set homeproxy.rr_13_steam_store.action='route'
set homeproxy.rr_13_steam_store.outbound='rn_proxy'
set homeproxy.rr_14_games_rs='routing_rule'
set homeproxy.rr_14_games_rs.label='direct-游戏规则集'
set homeproxy.rr_14_games_rs.enabled='1'
set homeproxy.rr_14_games_rs.mode='default'
add_list homeproxy.rr_14_games_rs.rule_set='hp_rs_gs_steam'
add_list homeproxy.rr_14_games_rs.rule_set='hp_rs_gs_cat_games'
set homeproxy.rr_14_games_rs.action='route'
set homeproxy.rr_14_games_rs.outbound='direct-out'
set homeproxy.rr_15_proxy='routing_rule'
set homeproxy.rr_15_proxy.label='proxy'
set homeproxy.rr_15_proxy.enabled='1'
set homeproxy.rr_15_proxy.mode='default'
add_list homeproxy.rr_15_proxy.domain_suffix='uhdnow.com'
add_list homeproxy.rr_15_proxy.domain_suffix='uhdgo.com'
add_list homeproxy.rr_15_proxy.domain_suffix='github.com'
add_list homeproxy.rr_15_proxy.domain_suffix='github.io'
add_list homeproxy.rr_15_proxy.domain_suffix='githubusercontent.com'
add_list homeproxy.rr_15_proxy.domain_suffix='githubassets.com'
add_list homeproxy.rr_15_proxy.domain_suffix='ghcr.io'
set homeproxy.rr_15_proxy.action='route'
set homeproxy.rr_15_proxy.outbound='rn_proxy'
set homeproxy.rr_16_geolocation_notcn='routing_rule'
set homeproxy.rr_16_geolocation_notcn.label='proxy-国外规则集'
set homeproxy.rr_16_geolocation_notcn.enabled='1'
set homeproxy.rr_16_geolocation_notcn.mode='default'
add_list homeproxy.rr_16_geolocation_notcn.rule_set='hp_rs_gs_geolocation_notcn'
set homeproxy.rr_16_geolocation_notcn.action='route'
set homeproxy.rr_16_geolocation_notcn.outbound='rn_proxy'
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
