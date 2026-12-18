#!/bin/sh
# HomeProxy 官方原版：25 个规则集 + DNS 配置脚本
#
# 先在 LuCI 里添加好你的节点，再跑脚本：脚本里不预置任何节点信息，
# 只读你已添加的节点并列出来，让你选 ai / social / media / proxy
# 四组规则各走哪个节点，然后自动建路由节点并写好 25 个规则集、
# 6 条路由规则、DNS 服务器和 DNS 规则。重跑时默认用上次选的节点。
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
#   - 重跑只重写脚本自己的规则集/路由规则/DNS/路由节点；你手动建的
#     路由规则、节点本身、访问控制都不动，已有路由节点绑了所选节点
#     时直接复用。写之前自动备份。
#   - 非交互运行须用环境变量指定节点（section 名、标签或序号）：
#     HP_AI_NODE / HP_SOCIAL_NODE / HP_MEDIA_NODE / HP_PROXY_NODE；
#     没指定且没有上次的选择时脚本报错退出，不会自己乱分配。
set -u

SCRIPT_VERSION="2026.12.18-12"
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
	for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.(hp_rs_|rs_geosite_cn|dns_china|dns_proxy|dr_|rr_|rn_[^.=]*)[^.=]*=/ {print $2}'); do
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

# ---- 读取已有节点，让用户选每组规则走哪个节点 ----
NODES=""
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=node$/ {print $2}'); do
	NODES="$NODES $s"
done
[ -n "$NODES" ] || die "还没添加节点。先去 LuCI 添加节点，再跑脚本"
NODE_COUNT=0
for s in $NODES; do NODE_COUNT=$((NODE_COUNT + 1)); done

node_label() {
	l=$(uci -q get "homeproxy.$1.label" 2>/dev/null)
	[ -n "$l" ] && echo "$l" || echo "$1"
}
node_at() { # $1 = 序号
	i=0
	for s in $NODES; do
		i=$((i + 1))
		[ "$i" -eq "$1" ] && { echo "$s"; return; }
	done
}
resolve_node() { # $1 = section/标签/序号，输出 section，找不到输出空
	for s in $NODES; do
		[ "$s" = "$1" ] && { echo "$s"; return; }
		[ "$(node_label "$s")" = "$1" ] && { echo "$s"; return; }
	done
	case "$1" in
		''|*[!0-9]*) ;;
		*) [ "$1" -ge 1 ] && [ "$1" -le "$NODE_COUNT" ] && node_at "$1" ;;
	esac
}
prev_node() { # $1 = 分组，输出上次该组选的节点 section
	case "$1" in
		ai) rr=rr_03_ai_rs ;;
		social) rr=rr_04_social_rs ;;
		media) rr=rr_05_media_rs ;;
		proxy) rr=rr_06_geolocation_notcn ;;
	esac
	rn=$(uci -q get "homeproxy.$rr.outbound" 2>/dev/null)
	if [ -n "$rn" ]; then
		n=$(uci -q get "homeproxy.$rn.node" 2>/dev/null)
		[ -n "$n" ] && resolve_node "$n" && return
	fi
	n=$(uci -q get "homeproxy.rn_$1.node" 2>/dev/null)
	[ -n "$n" ] && resolve_node "$n"
}
choose_node() { # $1 = 分组，$2 = 环境变量值
	if [ -n "$2" ]; then
		v=$(resolve_node "$2")
		[ -n "$v" ] || die "$1 指定的节点不存在: $2"
		echo "$v"
		return
	fi
	prev=$(prev_node "$1")
	if [ "${HP_NONINTERACTIVE:-0}" = "1" ] || [ ! -r /dev/tty ]; then
		[ -n "$prev" ] || die "$1 还没选节点：交互运行选择，或用 HP_$(echo "$1" | tr 'a-z' 'A-Z')_NODE 指定"
		echo "$prev"
		return
	fi
	{
		echo ""
		if [ -n "$prev" ]; then
			echo "选择 $1 走哪个节点（直接回车用上次的 $(node_label "$prev")）："
		else
			echo "选择 $1 走哪个节点："
		fi
		i=0
		for s in $NODES; do
			i=$((i + 1))
			echo "  $i) $(node_label "$s") [$(uci -q get "homeproxy.$s.type" 2>/dev/null) $(uci -q get "homeproxy.$s.address" 2>/dev/null):$(uci -q get "homeproxy.$s.port" 2>/dev/null)]"
		done
		printf "%s 节点序号: " "$1"
	} >/dev/tty
	read ans </dev/tty || ans=""
	if [ -z "$ans" ]; then
		[ -n "$prev" ] || die "$1 没选节点，已退出，配置未改动"
		echo "$prev"
		return
	fi
	v=$(resolve_node "$ans")
	[ -n "$v" ] || die "$1 选的节点不存在: $ans"
	echo "$v"
}
AI_NODE=$(choose_node ai "${HP_AI_NODE:-}") || exit 1
SOCIAL_NODE=$(choose_node social "${HP_SOCIAL_NODE:-}") || exit 1
MEDIA_NODE=$(choose_node media "${HP_MEDIA_NODE:-}") || exit 1
PROXY_NODE=$(choose_node proxy "${HP_PROXY_NODE:-}") || exit 1
say "节点分配：ai -> $(node_label "$AI_NODE")，social -> $(node_label "$SOCIAL_NODE")，media -> $(node_label "$MEDIA_NODE")，proxy -> $(node_label "$PROXY_NODE")"

# 每组一个路由节点；多组选同一节点时共用一个（同节点多路由节点会冲突）；
# 已有路由节点绑了所选节点时直接复用。
rn_for() { # $1 = 节点 section，输出路由节点 section
	for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=routing_node$/ {print $2}'); do
		case "$s" in rn_ai|rn_social|rn_media|rn_proxy) continue ;; esac
		if [ "$(uci -q get "homeproxy.$s.node" 2>/dev/null)" = "$1" ]; then
			echo "$s"
			return
		fi
	done
	echo "rn_$(printf %s "$1" | tr -c 'A-Za-z0-9_' '_')"
}
RN_AI=$(rn_for "$AI_NODE")
RN_SOCIAL=$(rn_for "$SOCIAL_NODE")
RN_MEDIA=$(rn_for "$MEDIA_NODE")
RN_PROXY=$(rn_for "$PROXY_NODE")
rn_label() { # $1 = 路由节点 section，输出共用它的分组名
	groups=""
	[ "$RN_AI" = "$1" ] && groups="$groups ai"
	[ "$RN_SOCIAL" = "$1" ] && groups="$groups social"
	[ "$RN_MEDIA" = "$1" ] && groups="$groups media"
	[ "$RN_PROXY" = "$1" ] && groups="$groups proxy"
	echo "$groups" | sed 's/^ //; s/ /+/g'
}
rn_node() { # $1 = 路由节点 section，输出它绑的节点
	[ "$RN_AI" = "$1" ] && { echo "$AI_NODE"; return; }
	[ "$RN_SOCIAL" = "$1" ] && { echo "$SOCIAL_NODE"; return; }
	[ "$RN_MEDIA" = "$1" ] && { echo "$MEDIA_NODE"; return; }
	echo "$PROXY_NODE"
}
RN_BATCH=""
SEEN_RNS=""
for rn in "$RN_AI" "$RN_SOCIAL" "$RN_MEDIA" "$RN_PROXY"; do
	case " $SEEN_RNS " in *" $rn "*) continue ;; esac
	SEEN_RNS="$SEEN_RNS $rn"
	RN_BATCH="$RN_BATCH
set homeproxy.$rn='routing_node'
set homeproxy.$rn.label='$(rn_label "$rn")'
set homeproxy.$rn.enabled='1'
set homeproxy.$rn.node='$(rn_node "$rn")'
set homeproxy.$rn.domain_resolver='default-dns'
set homeproxy.$rn.domain_strategy='prefer_ipv4'
set homeproxy.$rn.outbound=''"
done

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

# 禁用残留的坏配置（否则生成配置直接崩）：空 URLTest 路由节点、
# 指向不存在节点的路由节点、地址为空的 DNS 服务器、
# 出站/服务器不存在的手动规则。只禁用不删除，可在 LuCI 里恢复。
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=routing_node$/ {print $2}'); do
	[ "$(uci -q get "homeproxy.$s.enabled" 2>/dev/null)" = "1" ] || continue
	n=$(uci -q get "homeproxy.$s.node" 2>/dev/null)
	if [ "$n" = "urltest" ]; then
		if [ -z "$(uci -q get "homeproxy.$s.urltest_nodes" 2>/dev/null)" ]; then
			say "提醒: 路由节点 $s 是空 URLTest，已禁用（不删除）"
			uci set "homeproxy.$s.enabled=0"
		fi
	elif [ -z "$n" ] || [ "$(uci -q get "homeproxy.$n" 2>/dev/null)" != "node" ]; then
		say "提醒: 路由节点 $s 指向的节点不存在，已禁用（不删除）"
		uci set "homeproxy.$s.enabled=0"
	fi
done
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=dns_server$/ {print $2}'); do
	[ "$(uci -q get "homeproxy.$s.enabled" 2>/dev/null)" = "1" ] || continue
	if [ -z "$(uci -q get "homeproxy.$s.server" 2>/dev/null)" ] && [ -z "$(uci -q get "homeproxy.$s.address" 2>/dev/null)" ]; then
		say "提醒: DNS 服务器 $s 地址为空，已禁用（不删除）"
		uci set "homeproxy.$s.enabled=0"
	fi
done
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=routing_rule$/ {print $2}'); do
	case "$s" in rr_*) continue ;; esac
	[ "$(uci -q get "homeproxy.$s.enabled" 2>/dev/null)" = "1" ] || continue
	o=$(uci -q get "homeproxy.$s.outbound" 2>/dev/null)
	case " $SEEN_RNS " in *" $o "*) continue ;; esac
	case "$o" in
		direct-out|any-out) ;;
		'')
			say "提醒: 路由规则 $s 没选出站，已禁用（不删除）"
			uci set "homeproxy.$s.enabled=0"
			;;
		*)
			if [ "$(uci -q get "homeproxy.$o" 2>/dev/null)" != "routing_node" ]; then
				say "提醒: 路由规则 $s 的出站不存在，已禁用（不删除）"
				uci set "homeproxy.$s.enabled=0"
			fi
			;;
	esac
done
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=dns_rule$/ {print $2}'); do
	case "$s" in dr_*) continue ;; esac
	[ "$(uci -q get "homeproxy.$s.enabled" 2>/dev/null)" = "1" ] || continue
	srv=$(uci -q get "homeproxy.$s.server" 2>/dev/null)
	case "$srv" in dns_china|dns_china2|dns_china_doh|dns_proxy|dns_proxy2|dns_proxy3) continue ;; esac
	if [ -z "$srv" ] || [ "$(uci -q get "homeproxy.$srv" 2>/dev/null)" != "dns_server" ]; then
		say "提醒: DNS 规则 $s 的服务器不存在，已禁用（不删除）"
		uci set "homeproxy.$s.enabled=0"
	fi
done

# 规则集只用这 25 个：先删掉现有的全部规则集（包括手动建的）
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=ruleset$/ {print $2}'); do
	uci -q delete "homeproxy.$s"
done

# 清脚本旧配置，但保留要复用的路由节点
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.(hp_rs_|rs_geosite_cn|dns_china|dns_proxy|dr_|rr_|rn_[^.=]*)[^.=]*=/ {print $2}'); do
	case " $SEEN_RNS " in *" $s "*) continue ;; esac
	uci -q delete "homeproxy.$s"
done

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
set homeproxy.routing.default_outbound='$RN_PROXY'
set homeproxy.routing.default_outbound_dns='default-dns'
set homeproxy.dns.default_strategy='prefer_ipv4'
set homeproxy.dns.default_server='dns_proxy'
set homeproxy.dns.disable_cache='0'
set homeproxy.dns.disable_cache_expire='0'
set homeproxy.dns.client_subnet=''
set homeproxy.dns.cache_file_store_rdrc='0'
set homeproxy.dns.cache_file_rdrc_timeout=''
$RN_BATCH
set homeproxy.hp_rs_gs_private='ruleset'
set homeproxy.hp_rs_gs_private.label='geosite-private'
set homeproxy.hp_rs_gs_private.enabled='1'
set homeproxy.hp_rs_gs_private.type='remote'
set homeproxy.hp_rs_gs_private.format='binary'
set homeproxy.hp_rs_gs_private.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-private.srs'
set homeproxy.hp_rs_gs_private.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_private.update_interval='1d'
set homeproxy.hp_rs_gi_private='ruleset'
set homeproxy.hp_rs_gi_private.label='geoip-private'
set homeproxy.hp_rs_gi_private.enabled='1'
set homeproxy.hp_rs_gi_private.type='remote'
set homeproxy.hp_rs_gi_private.format='binary'
set homeproxy.hp_rs_gi_private.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geoip@rule-set/geoip-private.srs'
set homeproxy.hp_rs_gi_private.outbound='$RN_PROXY'
set homeproxy.hp_rs_gi_private.update_interval='1d'
set homeproxy.hp_rs_gs_cat_games_cn='ruleset'
set homeproxy.hp_rs_gs_cat_games_cn.label='geosite-category-games@cn'
set homeproxy.hp_rs_gs_cat_games_cn.enabled='1'
set homeproxy.hp_rs_gs_cat_games_cn.type='remote'
set homeproxy.hp_rs_gs_cat_games_cn.format='binary'
set homeproxy.hp_rs_gs_cat_games_cn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-games%40cn.srs'
set homeproxy.hp_rs_gs_cat_games_cn.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_cat_games_cn.update_interval='1d'
set homeproxy.hp_rs_gs_cat_game_dl='ruleset'
set homeproxy.hp_rs_gs_cat_game_dl.label='geosite-category-game-platforms-download'
set homeproxy.hp_rs_gs_cat_game_dl.enabled='1'
set homeproxy.hp_rs_gs_cat_game_dl.type='remote'
set homeproxy.hp_rs_gs_cat_game_dl.format='binary'
set homeproxy.hp_rs_gs_cat_game_dl.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-game-platforms-download.srs'
set homeproxy.hp_rs_gs_cat_game_dl.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_cat_game_dl.update_interval='1d'
set homeproxy.hp_rs_gs_cat_public_tracker='ruleset'
set homeproxy.hp_rs_gs_cat_public_tracker.label='geosite-category-public-tracker'
set homeproxy.hp_rs_gs_cat_public_tracker.enabled='1'
set homeproxy.hp_rs_gs_cat_public_tracker.type='remote'
set homeproxy.hp_rs_gs_cat_public_tracker.format='binary'
set homeproxy.hp_rs_gs_cat_public_tracker.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-public-tracker.srs'
set homeproxy.hp_rs_gs_cat_public_tracker.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_cat_public_tracker.update_interval='1d'
set homeproxy.hp_rs_gs_cat_ai_cn='ruleset'
set homeproxy.hp_rs_gs_cat_ai_cn.label='geosite-category-ai-cn'
set homeproxy.hp_rs_gs_cat_ai_cn.enabled='1'
set homeproxy.hp_rs_gs_cat_ai_cn.type='remote'
set homeproxy.hp_rs_gs_cat_ai_cn.format='binary'
set homeproxy.hp_rs_gs_cat_ai_cn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-ai-cn.srs'
set homeproxy.hp_rs_gs_cat_ai_cn.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_cat_ai_cn.update_interval='1d'
set homeproxy.hp_rs_gs_xai='ruleset'
set homeproxy.hp_rs_gs_xai.label='geosite-xai'
set homeproxy.hp_rs_gs_xai.enabled='1'
set homeproxy.hp_rs_gs_xai.type='remote'
set homeproxy.hp_rs_gs_xai.format='binary'
set homeproxy.hp_rs_gs_xai.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-xai.srs'
set homeproxy.hp_rs_gs_xai.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_xai.update_interval='1d'
set homeproxy.hp_rs_gs_openai='ruleset'
set homeproxy.hp_rs_gs_openai.label='geosite-openai'
set homeproxy.hp_rs_gs_openai.enabled='1'
set homeproxy.hp_rs_gs_openai.type='remote'
set homeproxy.hp_rs_gs_openai.format='binary'
set homeproxy.hp_rs_gs_openai.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-openai.srs'
set homeproxy.hp_rs_gs_openai.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_openai.update_interval='1d'
set homeproxy.hp_rs_gs_bing='ruleset'
set homeproxy.hp_rs_gs_bing.label='geosite-bing'
set homeproxy.hp_rs_gs_bing.enabled='1'
set homeproxy.hp_rs_gs_bing.type='remote'
set homeproxy.hp_rs_gs_bing.format='binary'
set homeproxy.hp_rs_gs_bing.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-bing.srs'
set homeproxy.hp_rs_gs_bing.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_bing.update_interval='1d'
set homeproxy.hp_rs_gs_anthropic='ruleset'
set homeproxy.hp_rs_gs_anthropic.label='geosite-anthropic'
set homeproxy.hp_rs_gs_anthropic.enabled='1'
set homeproxy.hp_rs_gs_anthropic.type='remote'
set homeproxy.hp_rs_gs_anthropic.format='binary'
set homeproxy.hp_rs_gs_anthropic.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-anthropic.srs'
set homeproxy.hp_rs_gs_anthropic.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_anthropic.update_interval='1d'
set homeproxy.hp_rs_gs_gemini='ruleset'
set homeproxy.hp_rs_gs_gemini.label='geosite-google-gemini'
set homeproxy.hp_rs_gs_gemini.enabled='1'
set homeproxy.hp_rs_gs_gemini.type='remote'
set homeproxy.hp_rs_gs_gemini.format='binary'
set homeproxy.hp_rs_gs_gemini.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-google-gemini.srs'
set homeproxy.hp_rs_gs_gemini.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_gemini.update_interval='1d'
set homeproxy.hp_rs_gs_cat_ai_notcn='ruleset'
set homeproxy.hp_rs_gs_cat_ai_notcn.label='geosite-category-ai-!cn'
set homeproxy.hp_rs_gs_cat_ai_notcn.enabled='1'
set homeproxy.hp_rs_gs_cat_ai_notcn.type='remote'
set homeproxy.hp_rs_gs_cat_ai_notcn.format='binary'
set homeproxy.hp_rs_gs_cat_ai_notcn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-ai-%21cn.srs'
set homeproxy.hp_rs_gs_cat_ai_notcn.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_cat_ai_notcn.update_interval='1d'
set homeproxy.hp_rs_gs_steam='ruleset'
set homeproxy.hp_rs_gs_steam.label='geosite-steam'
set homeproxy.hp_rs_gs_steam.enabled='1'
set homeproxy.hp_rs_gs_steam.type='remote'
set homeproxy.hp_rs_gs_steam.format='binary'
set homeproxy.hp_rs_gs_steam.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-steam.srs'
set homeproxy.hp_rs_gs_steam.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_steam.update_interval='1d'
set homeproxy.hp_rs_gs_cat_games='ruleset'
set homeproxy.hp_rs_gs_cat_games.label='geosite-category-games'
set homeproxy.hp_rs_gs_cat_games.enabled='1'
set homeproxy.hp_rs_gs_cat_games.type='remote'
set homeproxy.hp_rs_gs_cat_games.format='binary'
set homeproxy.hp_rs_gs_cat_games.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-category-games.srs'
set homeproxy.hp_rs_gs_cat_games.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_cat_games.update_interval='1d'
set homeproxy.hp_rs_gs_youtube='ruleset'
set homeproxy.hp_rs_gs_youtube.label='geosite-youtube'
set homeproxy.hp_rs_gs_youtube.enabled='1'
set homeproxy.hp_rs_gs_youtube.type='remote'
set homeproxy.hp_rs_gs_youtube.format='binary'
set homeproxy.hp_rs_gs_youtube.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-youtube.srs'
set homeproxy.hp_rs_gs_youtube.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_youtube.update_interval='1d'
set homeproxy.hp_rs_gs_apple_tvplus='ruleset'
set homeproxy.hp_rs_gs_apple_tvplus.label='geosite-apple-tvplus'
set homeproxy.hp_rs_gs_apple_tvplus.enabled='1'
set homeproxy.hp_rs_gs_apple_tvplus.type='remote'
set homeproxy.hp_rs_gs_apple_tvplus.format='binary'
set homeproxy.hp_rs_gs_apple_tvplus.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-apple-tvplus.srs'
set homeproxy.hp_rs_gs_apple_tvplus.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_apple_tvplus.update_interval='1d'
set homeproxy.hp_rs_gs_tiktok='ruleset'
set homeproxy.hp_rs_gs_tiktok.label='geosite-tiktok'
set homeproxy.hp_rs_gs_tiktok.enabled='1'
set homeproxy.hp_rs_gs_tiktok.type='remote'
set homeproxy.hp_rs_gs_tiktok.format='binary'
set homeproxy.hp_rs_gs_tiktok.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-tiktok.srs'
set homeproxy.hp_rs_gs_tiktok.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_tiktok.update_interval='1d'
set homeproxy.hp_rs_gs_netflix='ruleset'
set homeproxy.hp_rs_gs_netflix.label='geosite-netflix'
set homeproxy.hp_rs_gs_netflix.enabled='1'
set homeproxy.hp_rs_gs_netflix.type='remote'
set homeproxy.hp_rs_gs_netflix.format='binary'
set homeproxy.hp_rs_gs_netflix.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-netflix.srs'
set homeproxy.hp_rs_gs_netflix.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_netflix.update_interval='1d'
set homeproxy.hp_rs_gi_netflix='ruleset'
set homeproxy.hp_rs_gi_netflix.label='geoip-netflix'
set homeproxy.hp_rs_gi_netflix.enabled='1'
set homeproxy.hp_rs_gi_netflix.type='remote'
set homeproxy.hp_rs_gi_netflix.format='binary'
set homeproxy.hp_rs_gi_netflix.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geoip@rule-set/geoip-netflix.srs'
set homeproxy.hp_rs_gi_netflix.outbound='$RN_PROXY'
set homeproxy.hp_rs_gi_netflix.update_interval='1d'
set homeproxy.hp_rs_gs_disney='ruleset'
set homeproxy.hp_rs_gs_disney.label='geosite-disney'
set homeproxy.hp_rs_gs_disney.enabled='1'
set homeproxy.hp_rs_gs_disney.type='remote'
set homeproxy.hp_rs_gs_disney.format='binary'
set homeproxy.hp_rs_gs_disney.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-disney.srs'
set homeproxy.hp_rs_gs_disney.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_disney.update_interval='1d'
set homeproxy.hp_rs_gs_hbo='ruleset'
set homeproxy.hp_rs_gs_hbo.label='geosite-hbo'
set homeproxy.hp_rs_gs_hbo.enabled='1'
set homeproxy.hp_rs_gs_hbo.type='remote'
set homeproxy.hp_rs_gs_hbo.format='binary'
set homeproxy.hp_rs_gs_hbo.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-hbo.srs'
set homeproxy.hp_rs_gs_hbo.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_hbo.update_interval='1d'
set homeproxy.hp_rs_gs_primevideo='ruleset'
set homeproxy.hp_rs_gs_primevideo.label='geosite-primevideo'
set homeproxy.hp_rs_gs_primevideo.enabled='1'
set homeproxy.hp_rs_gs_primevideo.type='remote'
set homeproxy.hp_rs_gs_primevideo.format='binary'
set homeproxy.hp_rs_gs_primevideo.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-primevideo.srs'
set homeproxy.hp_rs_gs_primevideo.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_primevideo.update_interval='1d'
set homeproxy.hp_rs_gs_spotify='ruleset'
set homeproxy.hp_rs_gs_spotify.label='geosite-spotify'
set homeproxy.hp_rs_gs_spotify.enabled='1'
set homeproxy.hp_rs_gs_spotify.type='remote'
set homeproxy.hp_rs_gs_spotify.format='binary'
set homeproxy.hp_rs_gs_spotify.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-spotify.srs'
set homeproxy.hp_rs_gs_spotify.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_spotify.update_interval='1d'
set homeproxy.hp_rs_gs_bahamut='ruleset'
set homeproxy.hp_rs_gs_bahamut.label='geosite-bahamut'
set homeproxy.hp_rs_gs_bahamut.enabled='1'
set homeproxy.hp_rs_gs_bahamut.type='remote'
set homeproxy.hp_rs_gs_bahamut.format='binary'
set homeproxy.hp_rs_gs_bahamut.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-bahamut.srs'
set homeproxy.hp_rs_gs_bahamut.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_bahamut.update_interval='1d'
set homeproxy.hp_rs_gs_geolocation_notcn='ruleset'
set homeproxy.hp_rs_gs_geolocation_notcn.label='geosite-geolocation-!cn'
set homeproxy.hp_rs_gs_geolocation_notcn.enabled='1'
set homeproxy.hp_rs_gs_geolocation_notcn.type='remote'
set homeproxy.hp_rs_gs_geolocation_notcn.format='binary'
set homeproxy.hp_rs_gs_geolocation_notcn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-geolocation-%21cn.srs'
set homeproxy.hp_rs_gs_geolocation_notcn.outbound='$RN_PROXY'
set homeproxy.hp_rs_gs_geolocation_notcn.update_interval='1d'
set homeproxy.dns_china='dns_server'
set homeproxy.dns_china.label='china-dns'
set homeproxy.dns_china.enabled='1'
set homeproxy.dns_china.type='udp'
set homeproxy.dns_china.server='223.5.5.5'
set homeproxy.dns_china.server_port='53'
set homeproxy.dns_china.path=''
set homeproxy.dns_china.tls_sni=''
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
set homeproxy.dns_proxy.outbound='$RN_PROXY'
set homeproxy.dns_proxy.address_resolver='default-dns'
set homeproxy.dns_proxy.address_strategy='prefer_ipv4'
set homeproxy.dns_china2='dns_server'
set homeproxy.dns_china2.label='china-dns-2'
set homeproxy.dns_china2.enabled='1'
set homeproxy.dns_china2.type='udp'
set homeproxy.dns_china2.server='119.29.29.29'
set homeproxy.dns_china2.server_port='53'
set homeproxy.dns_china2.path=''
set homeproxy.dns_china2.tls_sni=''
set homeproxy.dns_china2.outbound='direct-out'
set homeproxy.dns_china2.address_resolver='default-dns'
set homeproxy.dns_china2.address_strategy='prefer_ipv4'
set homeproxy.dns_china_doh='dns_server'
set homeproxy.dns_china_doh.label='china-doh'
set homeproxy.dns_china_doh.enabled='1'
set homeproxy.dns_china_doh.type='https'
set homeproxy.dns_china_doh.server='223.5.5.5'
set homeproxy.dns_china_doh.server_port='443'
set homeproxy.dns_china_doh.path='/dns-query'
set homeproxy.dns_china_doh.tls_sni='dns.alidns.com'
set homeproxy.dns_china_doh.outbound='direct-out'
set homeproxy.dns_china_doh.address_resolver='default-dns'
set homeproxy.dns_china_doh.address_strategy='prefer_ipv4'
set homeproxy.dns_proxy2='dns_server'
set homeproxy.dns_proxy2.label='proxy-dns-2'
set homeproxy.dns_proxy2.enabled='1'
set homeproxy.dns_proxy2.type='https'
set homeproxy.dns_proxy2.server='1.1.1.1'
set homeproxy.dns_proxy2.server_port='443'
set homeproxy.dns_proxy2.path='/dns-query'
set homeproxy.dns_proxy2.tls_sni='one.one.one.one'
set homeproxy.dns_proxy2.outbound='$RN_PROXY'
set homeproxy.dns_proxy2.address_resolver='default-dns'
set homeproxy.dns_proxy2.address_strategy='prefer_ipv4'
set homeproxy.dns_proxy3='dns_server'
set homeproxy.dns_proxy3.label='proxy-dns-3'
set homeproxy.dns_proxy3.enabled='1'
set homeproxy.dns_proxy3.type='https'
set homeproxy.dns_proxy3.server='9.9.9.9'
set homeproxy.dns_proxy3.server_port='443'
set homeproxy.dns_proxy3.path='/dns-query'
set homeproxy.dns_proxy3.tls_sni='dns.quad9.net'
set homeproxy.dns_proxy3.outbound='$RN_PROXY'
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
set homeproxy.rr_03_ai_rs.outbound='$RN_AI'
set homeproxy.rr_04_social_rs='routing_rule'
set homeproxy.rr_04_social_rs.label='social-规则集'
set homeproxy.rr_04_social_rs.enabled='1'
set homeproxy.rr_04_social_rs.mode='default'
add_list homeproxy.rr_04_social_rs.rule_set='hp_rs_gs_tiktok'
set homeproxy.rr_04_social_rs.action='route'
set homeproxy.rr_04_social_rs.outbound='$RN_SOCIAL'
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
set homeproxy.rr_05_media_rs.outbound='$RN_MEDIA'
set homeproxy.rr_06_geolocation_notcn='routing_rule'
set homeproxy.rr_06_geolocation_notcn.label='proxy-国外规则集'
set homeproxy.rr_06_geolocation_notcn.enabled='1'
set homeproxy.rr_06_geolocation_notcn.mode='default'
add_list homeproxy.rr_06_geolocation_notcn.rule_set='hp_rs_gs_geolocation_notcn'
set homeproxy.rr_06_geolocation_notcn.action='route'
set homeproxy.rr_06_geolocation_notcn.outbound='$RN_PROXY'
UCI_BATCH
[ $? -eq 0 ] || rollback

uci commit homeproxy || rollback
say "25 个规则集、6 条路由规则、DNS 服务器和 DNS 规则已写入。"

if [ "${HP_NO_RESTART:-0}" = "1" ]; then
	say "[OK] 已按 HP_NO_RESTART=1 跳过重启，手动执行 $INIT restart 生效。"
	say "回滚: cp $BAK $CFG && $INIT restart"
	exit 0
fi

# 恢复网络：停服务、清 dnsmasq 重定向和防火墙残留
restore_network() {
	"$INIT" stop >/dev/null 2>&1
	find /tmp -name 'redirect-dns.conf' -path '*homeproxy*' -exec rm -f {} \; 2>/dev/null
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	fw4 reload >/dev/null 2>&1 || /etc/init.d/firewall restart >/dev/null 2>&1
}

# 先生成配置并校验，校验不过不重启、不碰防火墙，直接回滚恢复网络
UCODE="${HP_UCODE:-ucode}"
SINGBOX="${HP_SINGBOX:-/usr/bin/sing-box}"
GENERATE="${HP_GENERATE:-/etc/homeproxy/scripts/generate_client.uc}"
RUN_DIR="${HP_RUN_DIR:-/var/run/homeproxy}"
if command -v "$UCODE" >/dev/null 2>&1 && [ -x "$SINGBOX" ] && [ -f "$GENERATE" ]; then
	mkdir -p "$RUN_DIR"
	rm -f "$RUN_DIR/sing-box-c.json"
	if ! "$UCODE" -S "$GENERATE" >/tmp/homeproxy-generate.log 2>&1 || [ ! -e "$RUN_DIR/sing-box-c.json" ]; then
		say "[FAIL] 配置生成失败，日志:"
		tail -20 /tmp/homeproxy-generate.log 2>/dev/null
		say "回滚并恢复网络..."
		cp "$BAK" "$CFG"
		restore_network
		exit 1
	fi
	if ! "$SINGBOX" check --config "$RUN_DIR/sing-box-c.json" >/tmp/homeproxy-check.log 2>&1; then
		say "[FAIL] sing-box 配置校验失败，日志:"
		tail -20 /tmp/homeproxy-check.log 2>/dev/null
		say "回滚并恢复网络..."
		cp "$BAK" "$CFG"
		restore_network
		exit 1
	fi
	say "配置生成和 sing-box 校验都通过。"
else
	say "提醒: 找不到 ucode/sing-box，跳过预校验。"
fi

say "重启 HomeProxy..."
"$INIT" restart >/dev/null 2>&1
sleep 6
if pidof sing-box >/dev/null 2>&1; then
	say "[OK] sing-box 已运行。"
	say "回滚: cp $BAK $CFG && $INIT restart"
else
	say "[FAIL] sing-box 没起来，最近日志:"
	tail -20 /var/run/homeproxy/homeproxy.log 2>/dev/null
	tail -20 /var/run/homeproxy/sing-box-c.log 2>/dev/null
	say "回滚并恢复网络..."
	cp "$BAK" "$CFG"
	restore_network
	exit 1
fi
