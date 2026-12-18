#!/bin/sh
# HomeProxy 官方原版：25 个规则集 + DNS 配置脚本
#
# 脚本写四样：25 个远程规则集、路由规则、DNS 服务器、DNS 规则，外加
# custom 模式的基础设置。路由节点由你自己在 LuCI 里手动创建：路由规则
# 的直连类已定好，其余规则的出站指向你的路由节点（只有一个时自动绑，
# 多个时在 LuCI 路由规则页逐条选），再选默认出站，保存并应用。
#
# 25 个规则集（经默认出站下载，每天更新）：
#   私有：geosite-private、geoip-private
#   直连类：category-games@cn、category-game-platforms-download、
#           category-public-tracker、category-ai-cn、steam、category-games
#   AI：xai、openai、bing、anthropic、google-gemini、category-ai-!cn
#   社交：tiktok
#   流媒体：youtube、apple-tvplus、netflix（geosite+geoip）、disney、
#           hbo、primevideo、spotify、bahamut
#   国外兜底：geolocation-!cn
# DNS 服务器（都已启用，在 LuCI 里切换默认 DNS / DNS 规则的服务器即可换）：
#   china-dns    223.5.5.5 UDP 直连（默认国内）
#   china-dns-2  119.29.29.29 UDP 直连（备用）
#   china-doh    223.5.5.5 DoH 直连（备用）
#   proxy-dns    8.8.8.8 DoH 经默认出站（默认国外）
#   proxy-dns-2  1.1.1.1 DoH 经默认出站（备用）
#   proxy-dns-3  9.9.9.9 DoH 经默认出站（备用）
# DNS 规则：私有/国内游戏/下载/Tracker/国内 AI/游戏规则集 -> china-dns，
#           geolocation-!cn -> proxy-dns，其余 -> proxy-dns（默认）
#
# 命令（路由器上，官方 HomeProxy 已装好）：
#   安装/重配：
#     wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh
#     或下载后： sh homeproxy-custom-routing.sh [install]
#   更新（拉最新版脚本并重新配置）：
#     wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh -s -- update
#     或： sh homeproxy-custom-routing.sh update
#   卸载（删脚本写的规则集和 DNS，恢复官方默认，你手动建的保留）：
#     wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh -s -- uninstall
#     或： sh homeproxy-custom-routing.sh uninstall
#   HP_NO_RESTART=1 加在命令前：只写配置不重启。
#
# 注意：
#   - 重跑只重写脚本自己的规则集/路由规则/DNS，并清掉旧版本脚本建的
#     ai/social/media/proxy 路由节点和域名规则；你手动建的路由节点、
#     路由规则、节点本身、访问控制都不动。写之前自动备份。
#   - 还没手动建路由节点/没选默认出站时脚本不重启服务。
set -u

SCRIPT_VERSION="2026.12.18-6"
CFG="${HP_CFG:-/etc/config/homeproxy}"
INIT="${HP_INIT:-/etc/init.d/homeproxy}"

say() { echo "$1"; }
die() { echo "[FAIL] $1" >&2; exit 1; }

case "${1:-}" in
	-h|--help|help)
		sed -n '2,42p' "$0"
		exit 0
		;;
esac

[ -f "$CFG" ] || die "找不到 $CFG，官方 HomeProxy 还没装好"
command -v uci >/dev/null 2>&1 || die "找不到 uci，这不是 OpenWrt/ImmortalWrt"
[ -x "$INIT" ] || die "找不到 $INIT，插件没装好"

# ---- 更新：拉最新版脚本并重新配置 ----
do_update() {
	tmp="/tmp/homeproxy-custom-routing.update.sh"
	url="${HP_UPDATE_URL:-https://raw.githubusercontent.com/abszm/homeproxy/main/homeproxy-custom-routing.sh?t=$(date +%s)}"
	fallback="https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh"
	say "当前版本 $SCRIPT_VERSION，正在拉取最新版..."
	download() {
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

# 清脚本自己写的东西：25 个规则集、DNS 服务器/规则、旧版的四分组节点和域名规则。
# 你手动建的（LuCI 生成的 cfg 开头 section）不动。
clean_script_sections() {
	for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.(hp_rs_|rs_geosite_cn|dns_china|dns_proxy|dr_|rr_|rn_ai|rn_social|rn_media|rn_proxy)[^.=]*=/ {print $2}'); do
		uci -q delete "homeproxy.$s"
	done
}

# ---- 卸载：删脚本写的规则集和 DNS，恢复官方默认，手动建的保留 ----
do_uninstall() {
	ts=$(date +%Y%m%d%H%M%S)
	bak="$CFG.bak.uninstall.$ts"
	cp "$CFG" "$bak" || die "备份失败"
	say "已备份: $bak"
	clean_script_sections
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
		say "[OK] 已卸载脚本的规则集和 DNS，已按 HP_NO_RESTART=1 跳过重启。"
	else
		"$INIT" restart >/dev/null 2>&1
		say "[OK] 已卸载脚本的规则集和 DNS，恢复官方默认（绕过大陆模式、主节点未选，代理已停）。"
	fi
	say "你手动建的路由节点、路由规则和节点都保留着。"
	say "恢复卸载前配置: cp $bak $CFG && $INIT restart"
	exit 0
}

case "${1:-install}" in
	install) ;;
	update) do_update ;;
	uninstall|remove) do_uninstall ;;
	*) die "未知命令: $1（可用: install / update / uninstall）" ;;
esac

say "HomeProxy 规则集配置脚本 $SCRIPT_VERSION"

# 保留你手动选的默认出站（指向还存在的路由节点时）
OLD_DEFAULT=$(uci -q get homeproxy.routing.default_outbound 2>/dev/null)
case "$OLD_DEFAULT" in
	''|nil|direct-out|rn_ai|rn_social|rn_media|rn_proxy) OLD_DEFAULT='nil' ;;
	*)
		[ "$(uci -q get "homeproxy.$OLD_DEFAULT" 2>/dev/null)" = "routing_node" ] || OLD_DEFAULT='nil'
		;;
esac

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

# 路由规则出站：保留上次选的；没选过且只有一个手动路由节点时自动绑它
MANUAL_RNS=""
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=routing_node$/ {print $2}'); do
	case "$s" in
		rn_ai|rn_social|rn_media|rn_proxy) ;;
		*) MANUAL_RNS="$MANUAL_RNS $s" ;;
	esac
done
MANUAL_RN_COUNT=0
MANUAL_RN_FIRST=""
for s in $MANUAL_RNS; do
	MANUAL_RN_COUNT=$((MANUAL_RN_COUNT + 1))
	[ -z "$MANUAL_RN_FIRST" ] && MANUAL_RN_FIRST="$s"
done
pick_outbound() {
	for old in "$@"; do
		if [ -n "$old" ] && [ "$(uci -q get "homeproxy.$old" 2>/dev/null)" = "routing_node" ]; then
			echo "$old"
			return
		fi
	done
	if [ "$MANUAL_RN_COUNT" -eq 1 ]; then
		echo "$MANUAL_RN_FIRST"
	else
		echo ""
	fi
}
RR_AI_OUT=$(pick_outbound "$(uci -q get homeproxy.rr_03_ai_rs.outbound 2>/dev/null)" "$(uci -q get homeproxy.rr_07_ai_rs.outbound 2>/dev/null)")
RR_SOCIAL_OUT=$(pick_outbound "$(uci -q get homeproxy.rr_04_social_rs.outbound 2>/dev/null)" "$(uci -q get homeproxy.rr_09_social_rs.outbound 2>/dev/null)")
RR_MEDIA_OUT=$(pick_outbound "$(uci -q get homeproxy.rr_05_media_rs.outbound 2>/dev/null)" "$(uci -q get homeproxy.rr_12_media_rs.outbound 2>/dev/null)")
RR_PROXY_OUT=$(pick_outbound "$(uci -q get homeproxy.rr_06_geolocation_notcn.outbound 2>/dev/null)" "$(uci -q get homeproxy.rr_16_geolocation_notcn.outbound 2>/dev/null)")

clean_script_sections

uci batch <<UCI_BATCH
set homeproxy.config.main_node='nil'
set homeproxy.config.main_udp_node='same'
set homeproxy.config.dns_server='8.8.8.8'
set homeproxy.config.china_dns_server='223.5.5.5'
set homeproxy.config.routing_mode='custom'
set homeproxy.config.routing_port=''
set homeproxy.config.proxy_mode='redirect_tproxy'
set homeproxy.config.ipv6_support='0'
set homeproxy.routing.tcpip_stack='system'
set homeproxy.routing.endpoint_independent_nat='1'
set homeproxy.routing.udp_timeout='300'
set homeproxy.routing.bypass_cn_traffic='1'
set homeproxy.routing.domain_strategy=''
set homeproxy.routing.default_outbound='$OLD_DEFAULT'
set homeproxy.routing.default_outbound_dns='default-dns'
set homeproxy.dns.default_strategy='prefer_ipv4'
set homeproxy.dns.default_server='dns_proxy'
set homeproxy.dns.disable_cache='0'
set homeproxy.dns.disable_cache_expire='0'
set homeproxy.dns.client_subnet=''
set homeproxy.dns.cache_file_store_rdrc='0'
set homeproxy.dns.cache_file_rdrc_timeout=''
set homeproxy.hp_rs_gs_private='ruleset'
set homeproxy.hp_rs_gs_private.label='geosite-private'
set homeproxy.hp_rs_gs_private.enabled='1'
set homeproxy.hp_rs_gs_private.type='remote'
set homeproxy.hp_rs_gs_private.format='binary'
set homeproxy.hp_rs_gs_private.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-private.srs'
set homeproxy.hp_rs_gs_private.outbound=''
set homeproxy.hp_rs_gs_private.update_interval='1d'
set homeproxy.hp_rs_gi_private='ruleset'
set homeproxy.hp_rs_gi_private.label='geoip-private'
set homeproxy.hp_rs_gi_private.enabled='1'
set homeproxy.hp_rs_gi_private.type='remote'
set homeproxy.hp_rs_gi_private.format='binary'
set homeproxy.hp_rs_gi_private.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geoip@rule-set/geoip-private.srs'
set homeproxy.hp_rs_gi_private.outbound=''
set homeproxy.hp_rs_gi_private.update_interval='1d'
set homeproxy.hp_rs_gs_cat_games_cn='ruleset'
set homeproxy.hp_rs_gs_cat_games_cn.label='geosite-category-games@cn'
set homeproxy.hp_rs_gs_cat_games_cn.enabled='1'
set homeproxy.hp_rs_gs_cat_games_cn.type='remote'
set homeproxy.hp_rs_gs_cat_games_cn.format='binary'
set homeproxy.hp_rs_gs_cat_games_cn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-games%40cn.srs'
set homeproxy.hp_rs_gs_cat_games_cn.outbound=''
set homeproxy.hp_rs_gs_cat_games_cn.update_interval='1d'
set homeproxy.hp_rs_gs_cat_game_dl='ruleset'
set homeproxy.hp_rs_gs_cat_game_dl.label='geosite-category-game-platforms-download'
set homeproxy.hp_rs_gs_cat_game_dl.enabled='1'
set homeproxy.hp_rs_gs_cat_game_dl.type='remote'
set homeproxy.hp_rs_gs_cat_game_dl.format='binary'
set homeproxy.hp_rs_gs_cat_game_dl.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-game-platforms-download.srs'
set homeproxy.hp_rs_gs_cat_game_dl.outbound=''
set homeproxy.hp_rs_gs_cat_game_dl.update_interval='1d'
set homeproxy.hp_rs_gs_cat_public_tracker='ruleset'
set homeproxy.hp_rs_gs_cat_public_tracker.label='geosite-category-public-tracker'
set homeproxy.hp_rs_gs_cat_public_tracker.enabled='1'
set homeproxy.hp_rs_gs_cat_public_tracker.type='remote'
set homeproxy.hp_rs_gs_cat_public_tracker.format='binary'
set homeproxy.hp_rs_gs_cat_public_tracker.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-public-tracker.srs'
set homeproxy.hp_rs_gs_cat_public_tracker.outbound=''
set homeproxy.hp_rs_gs_cat_public_tracker.update_interval='1d'
set homeproxy.hp_rs_gs_cat_ai_cn='ruleset'
set homeproxy.hp_rs_gs_cat_ai_cn.label='geosite-category-ai-cn'
set homeproxy.hp_rs_gs_cat_ai_cn.enabled='1'
set homeproxy.hp_rs_gs_cat_ai_cn.type='remote'
set homeproxy.hp_rs_gs_cat_ai_cn.format='binary'
set homeproxy.hp_rs_gs_cat_ai_cn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-ai-cn.srs'
set homeproxy.hp_rs_gs_cat_ai_cn.outbound=''
set homeproxy.hp_rs_gs_cat_ai_cn.update_interval='1d'
set homeproxy.hp_rs_gs_xai='ruleset'
set homeproxy.hp_rs_gs_xai.label='geosite-xai'
set homeproxy.hp_rs_gs_xai.enabled='1'
set homeproxy.hp_rs_gs_xai.type='remote'
set homeproxy.hp_rs_gs_xai.format='binary'
set homeproxy.hp_rs_gs_xai.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-xai.srs'
set homeproxy.hp_rs_gs_xai.outbound=''
set homeproxy.hp_rs_gs_xai.update_interval='1d'
set homeproxy.hp_rs_gs_openai='ruleset'
set homeproxy.hp_rs_gs_openai.label='geosite-openai'
set homeproxy.hp_rs_gs_openai.enabled='1'
set homeproxy.hp_rs_gs_openai.type='remote'
set homeproxy.hp_rs_gs_openai.format='binary'
set homeproxy.hp_rs_gs_openai.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-openai.srs'
set homeproxy.hp_rs_gs_openai.outbound=''
set homeproxy.hp_rs_gs_openai.update_interval='1d'
set homeproxy.hp_rs_gs_bing='ruleset'
set homeproxy.hp_rs_gs_bing.label='geosite-bing'
set homeproxy.hp_rs_gs_bing.enabled='1'
set homeproxy.hp_rs_gs_bing.type='remote'
set homeproxy.hp_rs_gs_bing.format='binary'
set homeproxy.hp_rs_gs_bing.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-bing.srs'
set homeproxy.hp_rs_gs_bing.outbound=''
set homeproxy.hp_rs_gs_bing.update_interval='1d'
set homeproxy.hp_rs_gs_anthropic='ruleset'
set homeproxy.hp_rs_gs_anthropic.label='geosite-anthropic'
set homeproxy.hp_rs_gs_anthropic.enabled='1'
set homeproxy.hp_rs_gs_anthropic.type='remote'
set homeproxy.hp_rs_gs_anthropic.format='binary'
set homeproxy.hp_rs_gs_anthropic.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-anthropic.srs'
set homeproxy.hp_rs_gs_anthropic.outbound=''
set homeproxy.hp_rs_gs_anthropic.update_interval='1d'
set homeproxy.hp_rs_gs_gemini='ruleset'
set homeproxy.hp_rs_gs_gemini.label='geosite-google-gemini'
set homeproxy.hp_rs_gs_gemini.enabled='1'
set homeproxy.hp_rs_gs_gemini.type='remote'
set homeproxy.hp_rs_gs_gemini.format='binary'
set homeproxy.hp_rs_gs_gemini.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-google-gemini.srs'
set homeproxy.hp_rs_gs_gemini.outbound=''
set homeproxy.hp_rs_gs_gemini.update_interval='1d'
set homeproxy.hp_rs_gs_cat_ai_notcn='ruleset'
set homeproxy.hp_rs_gs_cat_ai_notcn.label='geosite-category-ai-!cn'
set homeproxy.hp_rs_gs_cat_ai_notcn.enabled='1'
set homeproxy.hp_rs_gs_cat_ai_notcn.type='remote'
set homeproxy.hp_rs_gs_cat_ai_notcn.format='binary'
set homeproxy.hp_rs_gs_cat_ai_notcn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-ai-%21cn.srs'
set homeproxy.hp_rs_gs_cat_ai_notcn.outbound=''
set homeproxy.hp_rs_gs_cat_ai_notcn.update_interval='1d'
set homeproxy.hp_rs_gs_steam='ruleset'
set homeproxy.hp_rs_gs_steam.label='geosite-steam'
set homeproxy.hp_rs_gs_steam.enabled='1'
set homeproxy.hp_rs_gs_steam.type='remote'
set homeproxy.hp_rs_gs_steam.format='binary'
set homeproxy.hp_rs_gs_steam.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-steam.srs'
set homeproxy.hp_rs_gs_steam.outbound=''
set homeproxy.hp_rs_gs_steam.update_interval='1d'
set homeproxy.hp_rs_gs_cat_games='ruleset'
set homeproxy.hp_rs_gs_cat_games.label='geosite-category-games'
set homeproxy.hp_rs_gs_cat_games.enabled='1'
set homeproxy.hp_rs_gs_cat_games.type='remote'
set homeproxy.hp_rs_gs_cat_games.format='binary'
set homeproxy.hp_rs_gs_cat_games.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-games.srs'
set homeproxy.hp_rs_gs_cat_games.outbound=''
set homeproxy.hp_rs_gs_cat_games.update_interval='1d'
set homeproxy.hp_rs_gs_youtube='ruleset'
set homeproxy.hp_rs_gs_youtube.label='geosite-youtube'
set homeproxy.hp_rs_gs_youtube.enabled='1'
set homeproxy.hp_rs_gs_youtube.type='remote'
set homeproxy.hp_rs_gs_youtube.format='binary'
set homeproxy.hp_rs_gs_youtube.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-youtube.srs'
set homeproxy.hp_rs_gs_youtube.outbound=''
set homeproxy.hp_rs_gs_youtube.update_interval='1d'
set homeproxy.hp_rs_gs_apple_tvplus='ruleset'
set homeproxy.hp_rs_gs_apple_tvplus.label='geosite-apple-tvplus'
set homeproxy.hp_rs_gs_apple_tvplus.enabled='1'
set homeproxy.hp_rs_gs_apple_tvplus.type='remote'
set homeproxy.hp_rs_gs_apple_tvplus.format='binary'
set homeproxy.hp_rs_gs_apple_tvplus.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-apple-tvplus.srs'
set homeproxy.hp_rs_gs_apple_tvplus.outbound=''
set homeproxy.hp_rs_gs_apple_tvplus.update_interval='1d'
set homeproxy.hp_rs_gs_tiktok='ruleset'
set homeproxy.hp_rs_gs_tiktok.label='geosite-tiktok'
set homeproxy.hp_rs_gs_tiktok.enabled='1'
set homeproxy.hp_rs_gs_tiktok.type='remote'
set homeproxy.hp_rs_gs_tiktok.format='binary'
set homeproxy.hp_rs_gs_tiktok.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-tiktok.srs'
set homeproxy.hp_rs_gs_tiktok.outbound=''
set homeproxy.hp_rs_gs_tiktok.update_interval='1d'
set homeproxy.hp_rs_gs_netflix='ruleset'
set homeproxy.hp_rs_gs_netflix.label='geosite-netflix'
set homeproxy.hp_rs_gs_netflix.enabled='1'
set homeproxy.hp_rs_gs_netflix.type='remote'
set homeproxy.hp_rs_gs_netflix.format='binary'
set homeproxy.hp_rs_gs_netflix.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-netflix.srs'
set homeproxy.hp_rs_gs_netflix.outbound=''
set homeproxy.hp_rs_gs_netflix.update_interval='1d'
set homeproxy.hp_rs_gi_netflix='ruleset'
set homeproxy.hp_rs_gi_netflix.label='geoip-netflix'
set homeproxy.hp_rs_gi_netflix.enabled='1'
set homeproxy.hp_rs_gi_netflix.type='remote'
set homeproxy.hp_rs_gi_netflix.format='binary'
set homeproxy.hp_rs_gi_netflix.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geoip@rule-set/geoip-netflix.srs'
set homeproxy.hp_rs_gi_netflix.outbound=''
set homeproxy.hp_rs_gi_netflix.update_interval='1d'
set homeproxy.hp_rs_gs_disney='ruleset'
set homeproxy.hp_rs_gs_disney.label='geosite-disney'
set homeproxy.hp_rs_gs_disney.enabled='1'
set homeproxy.hp_rs_gs_disney.type='remote'
set homeproxy.hp_rs_gs_disney.format='binary'
set homeproxy.hp_rs_gs_disney.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-disney.srs'
set homeproxy.hp_rs_gs_disney.outbound=''
set homeproxy.hp_rs_gs_disney.update_interval='1d'
set homeproxy.hp_rs_gs_hbo='ruleset'
set homeproxy.hp_rs_gs_hbo.label='geosite-hbo'
set homeproxy.hp_rs_gs_hbo.enabled='1'
set homeproxy.hp_rs_gs_hbo.type='remote'
set homeproxy.hp_rs_gs_hbo.format='binary'
set homeproxy.hp_rs_gs_hbo.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-hbo.srs'
set homeproxy.hp_rs_gs_hbo.outbound=''
set homeproxy.hp_rs_gs_hbo.update_interval='1d'
set homeproxy.hp_rs_gs_primevideo='ruleset'
set homeproxy.hp_rs_gs_primevideo.label='geosite-primevideo'
set homeproxy.hp_rs_gs_primevideo.enabled='1'
set homeproxy.hp_rs_gs_primevideo.type='remote'
set homeproxy.hp_rs_gs_primevideo.format='binary'
set homeproxy.hp_rs_gs_primevideo.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-primevideo.srs'
set homeproxy.hp_rs_gs_primevideo.outbound=''
set homeproxy.hp_rs_gs_primevideo.update_interval='1d'
set homeproxy.hp_rs_gs_spotify='ruleset'
set homeproxy.hp_rs_gs_spotify.label='geosite-spotify'
set homeproxy.hp_rs_gs_spotify.enabled='1'
set homeproxy.hp_rs_gs_spotify.type='remote'
set homeproxy.hp_rs_gs_spotify.format='binary'
set homeproxy.hp_rs_gs_spotify.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-spotify.srs'
set homeproxy.hp_rs_gs_spotify.outbound=''
set homeproxy.hp_rs_gs_spotify.update_interval='1d'
set homeproxy.hp_rs_gs_bahamut='ruleset'
set homeproxy.hp_rs_gs_bahamut.label='geosite-bahamut'
set homeproxy.hp_rs_gs_bahamut.enabled='1'
set homeproxy.hp_rs_gs_bahamut.type='remote'
set homeproxy.hp_rs_gs_bahamut.format='binary'
set homeproxy.hp_rs_gs_bahamut.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-bahamut.srs'
set homeproxy.hp_rs_gs_bahamut.outbound=''
set homeproxy.hp_rs_gs_bahamut.update_interval='1d'
set homeproxy.hp_rs_gs_geolocation_notcn='ruleset'
set homeproxy.hp_rs_gs_geolocation_notcn.label='geosite-geolocation-!cn'
set homeproxy.hp_rs_gs_geolocation_notcn.enabled='1'
set homeproxy.hp_rs_gs_geolocation_notcn.type='remote'
set homeproxy.hp_rs_gs_geolocation_notcn.format='binary'
set homeproxy.hp_rs_gs_geolocation_notcn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-geolocation-%21cn.srs'
set homeproxy.hp_rs_gs_geolocation_notcn.outbound=''
set homeproxy.hp_rs_gs_geolocation_notcn.update_interval='1d'
set homeproxy.dns_china='dns_server'
set homeproxy.dns_china.label='china-dns'
set homeproxy.dns_china.enabled='1'
set homeproxy.dns_china.type='udp'
set homeproxy.dns_china.address='223.5.5.5'
set homeproxy.dns_china.port='53'
set homeproxy.dns_china.path=''
set homeproxy.dns_china.tls_server_name=''
set homeproxy.dns_china.outbound='direct-out'
set homeproxy.dns_china.address_resolver='default-dns'
set homeproxy.dns_china.address_strategy='prefer_ipv4'
set homeproxy.dns_proxy='dns_server'
set homeproxy.dns_proxy.label='proxy-dns'
set homeproxy.dns_proxy.enabled='1'
set homeproxy.dns_proxy.type='https'
set homeproxy.dns_proxy.address='8.8.8.8'
set homeproxy.dns_proxy.port='443'
set homeproxy.dns_proxy.path='/dns-query'
set homeproxy.dns_proxy.tls_server_name='dns.google'
set homeproxy.dns_proxy.outbound=''
set homeproxy.dns_proxy.address_resolver='default-dns'
set homeproxy.dns_proxy.address_strategy='prefer_ipv4'
set homeproxy.dns_china2='dns_server'
set homeproxy.dns_china2.label='china-dns-2'
set homeproxy.dns_china2.enabled='1'
set homeproxy.dns_china2.type='udp'
set homeproxy.dns_china2.address='119.29.29.29'
set homeproxy.dns_china2.port='53'
set homeproxy.dns_china2.path=''
set homeproxy.dns_china2.tls_server_name=''
set homeproxy.dns_china2.outbound='direct-out'
set homeproxy.dns_china2.address_resolver='default-dns'
set homeproxy.dns_china2.address_strategy='prefer_ipv4'
set homeproxy.dns_china_doh='dns_server'
set homeproxy.dns_china_doh.label='china-doh'
set homeproxy.dns_china_doh.enabled='1'
set homeproxy.dns_china_doh.type='https'
set homeproxy.dns_china_doh.address='223.5.5.5'
set homeproxy.dns_china_doh.port='443'
set homeproxy.dns_china_doh.path='/dns-query'
set homeproxy.dns_china_doh.tls_server_name='dns.alidns.com'
set homeproxy.dns_china_doh.outbound='direct-out'
set homeproxy.dns_china_doh.address_resolver='default-dns'
set homeproxy.dns_china_doh.address_strategy='prefer_ipv4'
set homeproxy.dns_proxy2='dns_server'
set homeproxy.dns_proxy2.label='proxy-dns-2'
set homeproxy.dns_proxy2.enabled='1'
set homeproxy.dns_proxy2.type='https'
set homeproxy.dns_proxy2.address='1.1.1.1'
set homeproxy.dns_proxy2.port='443'
set homeproxy.dns_proxy2.path='/dns-query'
set homeproxy.dns_proxy2.tls_server_name='one.one.one.one'
set homeproxy.dns_proxy2.outbound=''
set homeproxy.dns_proxy2.address_resolver='default-dns'
set homeproxy.dns_proxy2.address_strategy='prefer_ipv4'
set homeproxy.dns_proxy3='dns_server'
set homeproxy.dns_proxy3.label='proxy-dns-3'
set homeproxy.dns_proxy3.enabled='1'
set homeproxy.dns_proxy3.type='https'
set homeproxy.dns_proxy3.address='9.9.9.9'
set homeproxy.dns_proxy3.port='443'
set homeproxy.dns_proxy3.path='/dns-query'
set homeproxy.dns_proxy3.tls_server_name='dns.quad9.net'
set homeproxy.dns_proxy3.outbound=''
set homeproxy.dns_proxy3.address_resolver='default-dns'
set homeproxy.dns_proxy3.address_strategy='prefer_ipv4'
set homeproxy.dr_01_direct_rs='dns_rule'
set homeproxy.dr_01_direct_rs.label='direct-国内规则集'
set homeproxy.dr_01_direct_rs.enabled='1'
set homeproxy.dr_01_direct_rs.mode='default'
add_list homeproxy.dr_01_direct_rs.rule_set='hp_rs_gs_private'
add_list homeproxy.dr_01_direct_rs.rule_set='hp_rs_gs_cat_games_cn'
add_list homeproxy.dr_01_direct_rs.rule_set='hp_rs_gs_cat_game_dl'
add_list homeproxy.dr_01_direct_rs.rule_set='hp_rs_gs_cat_public_tracker'
add_list homeproxy.dr_01_direct_rs.rule_set='hp_rs_gs_cat_ai_cn'
add_list homeproxy.dr_01_direct_rs.rule_set='hp_rs_gs_steam'
add_list homeproxy.dr_01_direct_rs.rule_set='hp_rs_gs_cat_games'
set homeproxy.dr_01_direct_rs.action='route'
set homeproxy.dr_01_direct_rs.server='dns_china'
set homeproxy.dr_01_direct_rs.domain_strategy='prefer_ipv4'
set homeproxy.dr_01_direct_rs.dns_disable_cache='0'
set homeproxy.dr_02_geolocation_notcn='dns_rule'
set homeproxy.dr_02_geolocation_notcn.label='proxy-国外规则集'
set homeproxy.dr_02_geolocation_notcn.enabled='1'
set homeproxy.dr_02_geolocation_notcn.mode='default'
add_list homeproxy.dr_02_geolocation_notcn.rule_set='hp_rs_gs_geolocation_notcn'
set homeproxy.dr_02_geolocation_notcn.action='route'
set homeproxy.dr_02_geolocation_notcn.server='dns_proxy'
set homeproxy.dr_02_geolocation_notcn.domain_strategy='prefer_ipv4'
set homeproxy.dr_02_geolocation_notcn.dns_disable_cache='0'
set homeproxy.rr_01_private_rs='routing_rule'
set homeproxy.rr_01_private_rs.label='direct-私有规则集'
set homeproxy.rr_01_private_rs.enabled='1'
set homeproxy.rr_01_private_rs.mode='default'
add_list homeproxy.rr_01_private_rs.rule_set='hp_rs_gs_private'
add_list homeproxy.rr_01_private_rs.rule_set='hp_rs_gi_private'
set homeproxy.rr_01_private_rs.action='route'
set homeproxy.rr_01_private_rs.outbound='direct-out'
set homeproxy.rr_02_direct_rs='routing_rule'
set homeproxy.rr_02_direct_rs.label='direct-国内游戏/下载/Tracker/国内AI/游戏'
set homeproxy.rr_02_direct_rs.enabled='1'
set homeproxy.rr_02_direct_rs.mode='default'
add_list homeproxy.rr_02_direct_rs.rule_set='hp_rs_gs_cat_games_cn'
add_list homeproxy.rr_02_direct_rs.rule_set='hp_rs_gs_cat_game_dl'
add_list homeproxy.rr_02_direct_rs.rule_set='hp_rs_gs_cat_public_tracker'
add_list homeproxy.rr_02_direct_rs.rule_set='hp_rs_gs_cat_ai_cn'
add_list homeproxy.rr_02_direct_rs.rule_set='hp_rs_gs_steam'
add_list homeproxy.rr_02_direct_rs.rule_set='hp_rs_gs_cat_games'
set homeproxy.rr_02_direct_rs.action='route'
set homeproxy.rr_02_direct_rs.outbound='direct-out'
set homeproxy.rr_03_ai_rs='routing_rule'
set homeproxy.rr_03_ai_rs.label='ai-规则集'
set homeproxy.rr_03_ai_rs.enabled='1'
set homeproxy.rr_03_ai_rs.mode='default'
add_list homeproxy.rr_03_ai_rs.rule_set='hp_rs_gs_xai'
add_list homeproxy.rr_03_ai_rs.rule_set='hp_rs_gs_openai'
add_list homeproxy.rr_03_ai_rs.rule_set='hp_rs_gs_bing'
add_list homeproxy.rr_03_ai_rs.rule_set='hp_rs_gs_anthropic'
add_list homeproxy.rr_03_ai_rs.rule_set='hp_rs_gs_gemini'
add_list homeproxy.rr_03_ai_rs.rule_set='hp_rs_gs_cat_ai_notcn'
set homeproxy.rr_03_ai_rs.action='route'
set homeproxy.rr_03_ai_rs.outbound='$RR_AI_OUT'
set homeproxy.rr_04_social_rs='routing_rule'
set homeproxy.rr_04_social_rs.label='social-规则集'
set homeproxy.rr_04_social_rs.enabled='1'
set homeproxy.rr_04_social_rs.mode='default'
add_list homeproxy.rr_04_social_rs.rule_set='hp_rs_gs_tiktok'
set homeproxy.rr_04_social_rs.action='route'
set homeproxy.rr_04_social_rs.outbound='$RR_SOCIAL_OUT'
set homeproxy.rr_05_media_rs='routing_rule'
set homeproxy.rr_05_media_rs.label='media-规则集'
set homeproxy.rr_05_media_rs.enabled='1'
set homeproxy.rr_05_media_rs.mode='default'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gs_youtube'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gs_apple_tvplus'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gs_netflix'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gi_netflix'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gs_disney'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gs_hbo'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gs_primevideo'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gs_spotify'
add_list homeproxy.rr_05_media_rs.rule_set='hp_rs_gs_bahamut'
set homeproxy.rr_05_media_rs.action='route'
set homeproxy.rr_05_media_rs.outbound='$RR_MEDIA_OUT'
set homeproxy.rr_06_geolocation_notcn='routing_rule'
set homeproxy.rr_06_geolocation_notcn.label='proxy-国外规则集'
set homeproxy.rr_06_geolocation_notcn.enabled='1'
set homeproxy.rr_06_geolocation_notcn.mode='default'
add_list homeproxy.rr_06_geolocation_notcn.rule_set='hp_rs_gs_geolocation_notcn'
set homeproxy.rr_06_geolocation_notcn.action='route'
set homeproxy.rr_06_geolocation_notcn.outbound='$RR_PROXY_OUT'
UCI_BATCH
[ $? -eq 0 ] || rollback

uci commit homeproxy || rollback
say "25 个规则集、6 条路由规则、DNS 服务器和 DNS 规则已写入。"

if [ "$OLD_DEFAULT" = "nil" ] || [ -z "$RR_AI_OUT" ] || [ -z "$RR_SOCIAL_OUT" ] || [ -z "$RR_MEDIA_OUT" ] || [ -z "$RR_PROXY_OUT" ]; then
	say "[下一步] 路由节点由你手动创建，脚本没有重启服务。"
	say "去 LuCI：1) 路由节点页建你的路由节点并选节点；"
	say "        2) 路由规则页给 ai/social/media/proxy 规则选出站（你的路由节点）；"
	say "        3) 路由设置里选默认出站，保存并应用后服务自动重启。"
	say "回滚: cp $BAK $CFG && $INIT restart"
	exit 0
fi

if [ "${HP_NO_RESTART:-0}" = "1" ]; then
	say "[OK] 默认出站 $OLD_DEFAULT 已保留，已按 HP_NO_RESTART=1 跳过重启。"
	say "回滚: cp $BAK $CFG && $INIT restart"
	exit 0
fi

say "默认出站 $OLD_DEFAULT 已保留，重启 HomeProxy..."
"$INIT" restart >/dev/null 2>&1
sleep 6
if pidof sing-box >/dev/null 2>&1; then
	say "[OK] sing-box 已运行。"
	say "回滚: cp $BAK $CFG && $INIT restart"
else
	say "[FAIL] sing-box 没起来，最近日志:"
	tail -20 /var/run/homeproxy/homeproxy.log 2>/dev/null
	tail -20 /var/run/homeproxy/sing-box-c.log 2>/dev/null
	rollback
fi
