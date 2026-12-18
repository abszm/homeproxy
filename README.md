# HomeProxy 自定义路由配置脚本

给官方原版 HomeProxy（ImmortalWrt，sing-box 核心）用的 custom 自定义路由配置脚本：一次把自定义路由的全部选项写好，节点你自己添加、自己选。

脚本不添加、不删除、不选择任何节点。四个分组 `ai` / `social` / `media` / `proxy` 的路由节点会建好并留空，运行后去 LuCI「路由节点」页给每个分组各选一个你的节点，保存并应用即可。重跑脚本时已选好的节点绑定会保留。

## 写好的选项

- **路由设置**：custom 模式、全端口、Redirect TCP + TProxy UDP、IPv6 关、国内流量防火墙绕过、UDP 超时 300 秒、默认出站 `proxy`、节点地址用 WAN DNS 解析
- **路由节点**：`ai` / `social` / `media` / `proxy` 四个，全部启用，节点留空待选
- **路由规则**（按顺序匹配）：
  1. 系统进程 `NetworkManager` / `systemd-resolved` / `dnsmasq` → 直连
  2. 私有地址 → 直连
  3. `geosite:cn` 国内域名 → 直连
  4. AI 域名（Gemini、Google、ChatGPT、OpenAI、Grok、xAI 等）→ `ai`
  5. 社交域名（X、TikTok、Telegram 等，含 Telegram IP 段）→ `social`
  6. 流媒体域名（Netflix、YouTube、Disney+、Prime Video、Spotify、Max、Apple TV+、Tidal、Deezer、Audible 等）→ `media`
  7. UHD、GitHub 域名 → `proxy`
  8. 兜底 → `proxy`
- **DNS 设置**：优先 IPv4、默认 DNS 走 `proxy` 分组的 DoH、缓存开
- **DNS 服务器**：`china-dns`（223.5.5.5 UDP 直连）、`proxy-dns`（8.8.8.8 DoH，经 `proxy` 分组）
- **DNS 规则**：系统进程、`geosite:cn` → `china-dns`；`ai` / `social` / `media` / `proxy` 域名 → `proxy-dns`；其余 → `proxy-dns`
- **规则集**：26 个远程二进制规则集（以前的 25 个 + `geosite-cn`），经 `proxy` 分组下载，每天更新，全部已分配到路由/DNS 规则：
  - 直连：`geosite-private`、`geoip-private`、`geosite-category-games@cn`、`geosite-category-game-platforms-download`、`geosite-category-public-tracker`、`geosite-category-ai-cn`、`geosite-cn`、`geosite-steam`、`geosite-category-games`（游戏直连，Steam 商店域名走 `proxy`）
  - `ai`：`geosite-xai`、`geosite-openai`、`geosite-bing`、`geosite-anthropic`、`geosite-google-gemini`、`geosite-category-ai-!cn`
  - `social`：`geosite-tiktok`
  - `media`：`geosite-youtube`、`geosite-apple-tvplus`、`geosite-netflix`、`geoip-netflix`、`geosite-disney`、`geosite-hbo`、`geosite-primevideo`、`geosite-spotify`、`geosite-bahamut`
  - `proxy`：`geosite-geolocation-!cn`

## 用法

前提：路由器上官方 HomeProxy 已装好。节点可以先加好，也可以跑完脚本再加。

安装 / 重新配置：

```sh
wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh
```

跑完后去 LuCI「路由节点」页，给 `ai` / `social` / `media` / `proxy` 各选一个节点（四个不能选同一个），保存并应用。

更新（拉最新版脚本并重新配置，已选节点保留）：

```sh
wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh -s -- update
```

卸载（清掉自定义路由全部选项，恢复官方默认，节点保留，代理停止）：

```sh
wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh -s -- uninstall
```

下载到本地后也可以用 `sh homeproxy-custom-routing.sh install|update|uninstall`。四个分组都已选好节点时重跑安装/更新，会自动重启并自检，失败自动回滚。只写配置不重启：运行前加 `HP_NO_RESTART=1`。

## 注意

- 脚本会清掉旧的 routing_node / ruleset / routing_rule / dns_server / dns_rule 并按上面重建（已选的节点绑定保留）；节点本身、访问控制不动。写之前自动备份 `/etc/config/homeproxy`，回滚命令会打印在输出里。
- 还有分组没选节点时脚本不重启服务（空节点重启起不来），选好节点保存应用后服务自动重启。
- 进程名规则在路由器上只对本机进程有效，局域网设备的进程名看不到。
- AI 组包含 `google.com`，Google 大部分服务都会进 ai；只想让 Gemini 进 ai 的话，删掉脚本里 `rr_06_ai` 的 `google.com` 一行再运行。
