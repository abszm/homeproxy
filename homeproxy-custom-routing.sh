#!/bin/sh
# HomeProxy 官方原版：自定义路由（custom）配置脚本
#
# 分组：ai / social / media / proxy（四个 routing_node，标签同名）
# 规则顺序（先匹配先生效）：
#   1. 系统进程 NetworkManager / systemd-resolved / dnsmasq -> direct
#   2. 私有地址 -> direct（脚本补的，防止局域网流量进代理）
#   3. geosite:cn（geolocation-cn 规则集） -> direct
#   4. AI 域名 -> ai
#   5. 社交域名 -> social（另补 Telegram IP 段 -> social，电报常走 IP 直连域名规则盖不住）
#   6. 流媒体域名 -> media
#   7. UHD / GitHub 域名 -> proxy
#   8. 兜底（default_outbound） -> proxy
# 另外 routing.bypass_cn_traffic=1：国内 IP 在防火墙层直接绕过，不进核心。
#
# 用法（路由器上，官方 HomeProxy 已装好、节点已加好）：
#   wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh
#     一行拉取并运行，选节点的问题会从终端读，管道运行也能交互。
#   sh homeproxy-custom-routing.sh
#     交互式给四个分组选节点（回车用默认建议）；无终端时自动用默认：
#     proxy = 第一个节点，ai / social / media = 第二个节点（只有一个节点时全用它）。
#   PROXY_NODE=节点section AI_NODE=... SOCIAL_NODE=... MEDIA_NODE=... \
#     sh homeproxy-custom-routing.sh
#     非交互指定节点，值可以是节点 section 名，也可以是列表里的序号。
#   NONINTERACTIVE=1 sh homeproxy-custom-routing.sh
#     不提问，全部用默认建议。
#   HP_NO_RESTART=1 sh homeproxy-custom-routing.sh
#     只写配置不重启服务。
#
# 注意：
#   - 会清掉旧的 routing_node / ruleset / routing_rule / dns_server / dns_rule，
#     节点本身不动；写之前自动备份 /etc/config/homeproxy，失败自动回滚。
#   - 同一个节点不能同时挂在多个启用的 routing_node 上（官方生成器会产生
#     重复的 outbound tag，sing-box 拒绝启动）。所以某分组选了和前面分组
#     相同的节点时，该分组的 routing_node 会被禁用、规则改指前面那个分组，
#     脚本输出里会写明实际映射；以后在 LuCI 里给它换成别的节点时，记得同时
#     启用该 routing_node 并把对应规则的出站改回来。
#   - 进程名规则在路由器上只对本机进程有效，局域网设备的进程名看不到；
#     NetworkManager / systemd-resolved 在 OpenWrt 上通常不存在，留着无害。
#     HomeProxy 里 must_direct 和 direct 都是 direct-out，没有区别。
#   - AI 组里按需求原样包含 google.com（范围很广，Google 大部分服务都会进 ai），
#     只想让 Gemini 进 ai 的话删掉下面 rr_04_ai 里的 google.com 一行再跑。
set -u

CFG="${HP_CFG:-/etc/config/homeproxy}"
INIT="${HP_INIT:-/etc/init.d/homeproxy}"

say() { echo "$1"; }
die() { echo "[FAIL] $1" >&2; exit 1; }

case "${1:-}" in
	-h|--help)
		sed -n '2,45p' "$0"
		exit 0
		;;
esac

[ -f "$CFG" ] || die "找不到 $CFG，官方 HomeProxy 还没装好"
command -v uci >/dev/null 2>&1 || die "找不到 uci，这不是 OpenWrt/ImmortalWrt"
[ -x "$INIT" ] || die "找不到 $INIT，插件没装好"

# ---- 收集已有节点（保持配置里的顺序） ----
NODES=""
NODE_COUNT=0
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=node$/ {print $2}'); do
	NODES="$NODES $s"
	NODE_COUNT=$((NODE_COUNT + 1))
done
[ "$NODE_COUNT" -ge 1 ] || die "一个节点都没有，先在 LuCI 节点设置里加节点再跑"

node_at() { # $1 = 1-based index
	i=0
	for n in $NODES; do
		i=$((i + 1))
		[ "$i" -eq "$1" ] && { echo "$n"; return 0; }
	done
	return 1
}

node_exists() {
	for n in $NODES; do
		[ "$n" = "$1" ] && return 0
	done
	return 1
}

node_desc() { # $1 = section
	label=$(uci -q get "homeproxy.$1.label" 2>/dev/null)
	[ -n "$label" ] || label="$1"
	type=$(uci -q get "homeproxy.$1.type" 2>/dev/null)
	addr=$(uci -q get "homeproxy.$1.address" 2>/dev/null)
	port=$(uci -q get "homeproxy.$1.port" 2>/dev/null)
	if [ -n "$addr" ]; then
		echo "$label [$1] ${type:-?} $addr:$port"
	else
		echo "$label [$1] ${type:-?}"
	fi
}

say "检测到 $NODE_COUNT 个节点："
i=0
for n in $NODES; do
	i=$((i + 1))
	say "  $i) $(node_desc "$n")"
done

FIRST_NODE=$(node_at 1)
if [ "$NODE_COUNT" -ge 2 ]; then
	SECOND_NODE=$(node_at 2)
else
	SECOND_NODE="$FIRST_NODE"
fi

# 交互输入：优先 /dev/tty（wget | sh 时 stdin 被脚本占着也能选）
TTY_OK=0
if [ "${NONINTERACTIVE:-0}" != "1" ] && [ -r /dev/tty ] && [ -w /dev/tty ]; then
	TTY_OK=1
fi

resolve_choice() { # $1 = 用户输入（序号/section名/空），$2 = 默认 section
	choice="$1"
	def="$2"
	if [ -z "$choice" ]; then
		echo "$def"
		return 0
	fi
	case "$choice" in
		*[!0-9]*)
			if node_exists "$choice"; then
				echo "$choice"
				return 0
			fi
			;;
		*)
			if [ "$choice" -ge 1 ] && [ "$choice" -le "$NODE_COUNT" ]; then
				node_at "$choice"
				return 0
			fi
			;;
	esac
	return 1
}

pick_node() { # $1 = 分组名，$2 = 环境变量值，$3 = 默认 section；结果输出到 stdout
	group="$1"
	env_val="$2"
	def="$3"
	if [ -n "$env_val" ]; then
		resolve_choice "$env_val" "$def" || die "$group 指定的节点不存在: $env_val"
		return 0
	fi
	if [ "$TTY_OK" -eq 1 ]; then
		printf '%s 用哪个节点？[序号/section名，回车=%s] ' "$group" "$(node_desc "$def")" > /dev/tty
		read -r ans < /dev/tty || ans=""
		resolve_choice "$ans" "$def" || die "$group 输入的节点不存在: $ans"
		return 0
	fi
	echo "$def"
}

PROXY_SEL=$(pick_node "proxy" "${PROXY_NODE:-}" "$FIRST_NODE") || exit 1
AI_SEL=$(pick_node "ai" "${AI_NODE:-}" "$SECOND_NODE") || exit 1
SOCIAL_SEL=$(pick_node "social" "${SOCIAL_NODE:-}" "$SECOND_NODE") || exit 1
MEDIA_SEL=$(pick_node "media" "${MEDIA_NODE:-}" "$SECOND_NODE") || exit 1

# ---- 同节点去重：决定每个分组规则实际指向的 routing_node ----
# proxy 永远启用；后面的分组若与已启用分组同节点，则禁用自身、规则改指已启用分组。
AI_OUT="rn_ai";       AI_ENABLED=1
SOCIAL_OUT="rn_social"; SOCIAL_ENABLED=1
MEDIA_OUT="rn_media";   MEDIA_ENABLED=1

if [ "$AI_SEL" = "$PROXY_SEL" ]; then
	AI_OUT="rn_proxy"; AI_ENABLED=0
fi

if [ "$SOCIAL_SEL" = "$PROXY_SEL" ]; then
	SOCIAL_OUT="rn_proxy"; SOCIAL_ENABLED=0
elif [ "$AI_ENABLED" -eq 1 ] && [ "$SOCIAL_SEL" = "$AI_SEL" ]; then
	SOCIAL_OUT="rn_ai"; SOCIAL_ENABLED=0
fi

if [ "$MEDIA_SEL" = "$PROXY_SEL" ]; then
	MEDIA_OUT="rn_proxy"; MEDIA_ENABLED=0
elif [ "$AI_ENABLED" -eq 1 ] && [ "$MEDIA_SEL" = "$AI_SEL" ]; then
	MEDIA_OUT="rn_ai"; MEDIA_ENABLED=0
elif [ "$SOCIAL_ENABLED" -eq 1 ] && [ "$MEDIA_SEL" = "$SOCIAL_SEL" ]; then
	MEDIA_OUT="rn_social"; MEDIA_ENABLED=0
fi

say "分组映射："
say "  proxy  -> $(node_desc "$PROXY_SEL")"
say "  ai     -> $(node_desc "$AI_SEL")（规则出站 $AI_OUT）"
say "  social -> $(node_desc "$SOCIAL_SEL")（规则出站 $SOCIAL_OUT）"
say "  media  -> $(node_desc "$MEDIA_SEL")（规则出站 $MEDIA_OUT）"

# ---- 备份与回滚 ----
TS=$(date +%Y%m%d%H%M%S)
BAK="$CFG.bak.$TS"
cp "$CFG" "$BAK" || die "备份失败"
say "已备份: $BAK"

rollback() {
	say "部署失败，回滚到 $BAK"
	cp "$BAK" "$CFG"
	if [ "${HP_NO_RESTART:-0}" != "1" ]; then
		"$INIT" restart >/dev/null 2>&1
	fi
	exit 1
}

# 清掉旧的自定义路由条目（节点本身不动）
for s in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$0 ~ /^homeproxy\.[^.=]+=(routing_node|ruleset|routing_rule|dns_server|dns_rule)$/ {print $2}'); do
	uci -q delete "homeproxy.$s"
done

uci batch <<UCI_BATCH
set homeproxy.config.routing_mode='custom'
set homeproxy.config.routing_port=''
set homeproxy.config.proxy_mode='redirect_tproxy'
set homeproxy.config.ipv6_support='0'
set homeproxy.routing.bypass_cn_traffic='1'
set homeproxy.routing.default_outbound='rn_proxy'
set homeproxy.routing.default_outbound_dns='default-dns'
set homeproxy.dns.default_strategy='prefer_ipv4'
set homeproxy.dns.default_server='default-dns'
set homeproxy.dns.disable_cache='0'
set homeproxy.rn_proxy='routing_node'
set homeproxy.rn_proxy.label='proxy'
set homeproxy.rn_proxy.enabled='1'
set homeproxy.rn_proxy.node='$PROXY_SEL'
set homeproxy.rn_ai='routing_node'
set homeproxy.rn_ai.label='ai'
set homeproxy.rn_ai.enabled='$AI_ENABLED'
set homeproxy.rn_ai.node='$AI_SEL'
set homeproxy.rn_social='routing_node'
set homeproxy.rn_social.label='social'
set homeproxy.rn_social.enabled='$SOCIAL_ENABLED'
set homeproxy.rn_social.node='$SOCIAL_SEL'
set homeproxy.rn_media='routing_node'
set homeproxy.rn_media.label='media'
set homeproxy.rn_media.enabled='$MEDIA_ENABLED'
set homeproxy.rn_media.node='$MEDIA_SEL'
set homeproxy.rs_geosite_cn='ruleset'
set homeproxy.rs_geosite_cn.label='geosite-cn'
set homeproxy.rs_geosite_cn.enabled='1'
set homeproxy.rs_geosite_cn.type='remote'
set homeproxy.rs_geosite_cn.format='binary'
set homeproxy.rs_geosite_cn.url='https://fastly.jsdelivr.net/gh/1715173329/sing-geosite@rule-set-unstable/geosite-geolocation-cn.srs'
set homeproxy.rs_geosite_cn.outbound='rn_proxy'
set homeproxy.rs_geosite_cn.update_interval='1d'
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
set homeproxy.rr_04_ai.outbound='$AI_OUT'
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
set homeproxy.rr_05_social.outbound='$SOCIAL_OUT'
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
set homeproxy.rr_06_social_tg_ip.outbound='$SOCIAL_OUT'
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
set homeproxy.rr_07_media.outbound='$MEDIA_OUT'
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

uci commit homeproxy || rollback
say "配置已写入。"

if [ "${HP_NO_RESTART:-0}" = "1" ]; then
	say "[OK] 已按 HP_NO_RESTART=1 跳过重启，手动执行 $INIT restart 生效。"
	say "回滚: cp $BAK $CFG && $INIT restart"
	exit 0
fi

say "重启 HomeProxy..."
"$INIT" restart >/dev/null 2>&1
sleep 6
if pidof sing-box >/dev/null 2>&1; then
	say "[OK] sing-box 已运行，自定义路由部署成功。"
	say "提醒: 旁路由用法下，测试电脑的网关和 DNS 都要指向这台 OpenWrt，浏览器 DoH 要关。"
	say "回滚: cp $BAK $CFG && $INIT restart"
else
	say "[FAIL] sing-box 没起来，最近日志:"
	tail -20 /var/run/homeproxy/homeproxy.log 2>/dev/null
	tail -20 /var/run/homeproxy/sing-box-c.log 2>/dev/null
	rollback
fi
