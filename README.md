# HomeProxy 自定义路由配置脚本

给官方原版 HomeProxy（ImmortalWrt，sing-box 核心）用的 custom 自定义路由一键配置脚本。

## 分组与规则

四个路由分组：`ai` / `social` / `media` / `proxy`。规则按顺序匹配：

1. 系统进程 `NetworkManager` / `systemd-resolved` / `dnsmasq` → 直连
2. 私有地址 → 直连
3. `geosite:cn` 国内域名 → 直连（另开 `bypass_cn_traffic`，国内 IP 在防火墙层绕过）
4. AI 域名（Gemini、Google、ChatGPT、OpenAI、Grok、xAI 等）→ `ai`
5. 社交域名（X、TikTok、Telegram 等，含 Telegram IP 段）→ `social`
6. 流媒体域名（Netflix、YouTube、Disney+、Prime Video、Spotify、Max、Apple TV+、Tidal、Deezer、Audible 等）→ `media`
7. UHD、GitHub 域名 → `proxy`
8. 兜底 → `proxy`

## 用法

前提：路由器上官方 HomeProxy 已装好，节点已在 LuCI 里加好。

一行运行（交互式给四个分组选节点，回车用默认建议：proxy=第一个节点，其余=第二个节点）：

```sh
wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh
```

非交互指定节点（值可以是节点列表序号，也可以是节点 section 名）：

```sh
wget -qO /tmp/homeproxy-custom-routing.sh https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh
PROXY_NODE=1 AI_NODE=2 SOCIAL_NODE=2 MEDIA_NODE=2 sh /tmp/homeproxy-custom-routing.sh
```

只写配置不重启：运行前加 `HP_NO_RESTART=1`。

## 注意

- 脚本会清掉旧的 routing_node / ruleset / routing_rule / dns_server / dns_rule，节点本身不动；写之前自动备份 `/etc/config/homeproxy`，重启自检失败自动回滚，回滚命令会打印在输出里。
- 同一个节点不能同时挂在多个启用的 routing_node 上（官方生成器会产生重复 outbound tag）。几个分组选了同一节点时，脚本只启用第一个，其余规则自动改指它，输出里会写明实际映射。
- 进程名规则在路由器上只对本机进程有效，局域网设备的进程名看不到。
- AI 组包含 `google.com`，Google 大部分服务都会进 ai；只想让 Gemini 进 ai 的话，删掉脚本里 `rr_04_ai` 的 `google.com` 一行再运行。
