# HomeProxy 规则集配置脚本

给官方原版 HomeProxy（ImmortalWrt，sing-box 核心）用的配置脚本：写 25 个远程规则集、6 条路由规则、DNS 服务器和 DNS 规则，外加 custom 模式的基础设置。

**先在 LuCI 里添加好你的节点，再跑脚本。** 脚本里不预置任何节点信息，只读你已添加的节点并列出来，让你选 ai / social / media / proxy 四组规则各走哪个节点，然后自动建路由节点。重跑时默认用上次选的节点。

## 写好的选项

- **路由设置**：custom 模式、全端口、Redirect TCP + TProxy UDP、IPv6 关、国内流量防火墙绕过、UDP 超时 300 秒、节点地址用 WAN DNS 解析。默认出站为 proxy 组选的节点
- **规则集**：25 个远程二进制规则集，经默认出站下载，每天更新
  - 私有：`geosite-private`、`geoip-private`
  - 直连类：`geosite-category-games@cn`、`geosite-category-game-platforms-download`、`geosite-category-public-tracker`、`geosite-category-ai-cn`、`geosite-steam`、`geosite-category-games`
  - AI：`geosite-xai`、`geosite-openai`、`geosite-bing`、`geosite-anthropic`、`geosite-google-gemini`、`geosite-category-ai-!cn`
  - 社交：`geosite-tiktok`
  - 流媒体：`geosite-youtube`、`geosite-apple-tvplus`、`geosite-netflix`、`geoip-netflix`、`geosite-disney`、`geosite-hbo`、`geosite-primevideo`、`geosite-spotify`、`geosite-bahamut`
  - 国外兜底：`geosite-geolocation-!cn`
- **路由规则**：6 条，全部按规则集匹配。私有、国内游戏/下载/Tracker/国内 AI/游戏 → 直连；AI 规则集 → `ai-规则集`、TikTok → `social-规则集`、流媒体规则集 → `media-规则集`、`geosite-geolocation-!cn` → `proxy-国外规则集`，后四条的出站指向你为每组选的节点（多组选同一节点时共用一个路由节点）
- **DNS 服务器**（都已启用，在 LuCI 里切换默认 DNS 或 DNS 规则的服务器即可换备用）：
  - `china-dns` 223.5.5.5 UDP 直连（默认国内）
  - `china-dns-2` 119.29.29.29 UDP 直连（备用）
  - `china-doh` 223.5.5.5 DoH 直连（备用）
  - `proxy-dns` 8.8.8.8 DoH 经默认出站（默认国外）
  - `proxy-dns-2` 1.1.1.1 DoH 经默认出站（备用）
  - `proxy-dns-3` 9.9.9.9 DoH 经默认出站（备用）
- **DNS 规则**：私有/国内游戏/下载/Tracker/国内 AI/游戏规则集 → `china-dns`；`geosite-geolocation-!cn` → `proxy-dns`；其余 → `proxy-dns`（默认）
- **DNS 设置**：优先 IPv4、默认 DNS `proxy-dns`、缓存开

## 用法

前提：路由器上官方 HomeProxy 已装好。

安装 / 重新配置：

```sh
wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh
```

运行时脚本会列出你已添加的节点，逐组问 ai / social / media / proxy 走哪个节点，输入序号即可。非交互运行可用环境变量指定：`HP_AI_NODE` / `HP_SOCIAL_NODE` / `HP_MEDIA_NODE` / `HP_PROXY_NODE`（节点 section 名、标签或序号）；没指定且没有上次的选择时脚本报错退出，不会自己乱分配。

更新（拉最新版脚本并重新配置，节点选择保留）：

```sh
wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh -s -- update
```

卸载（删脚本写的规则集和 DNS，恢复官方默认，你手动建的保留）：

```sh
wget -qO- https://fastly.jsdelivr.net/gh/abszm/homeproxy@main/homeproxy-custom-routing.sh | sh -s -- uninstall
```

下载到本地后也可以用 `sh homeproxy-custom-routing.sh install|update|uninstall`。只写配置不重启：运行前加 `HP_NO_RESTART=1`。

## 注意

- 重跑只重写脚本自己的规则集/路由规则/DNS，并清掉旧版本脚本建的 ai/social/media/proxy 路由节点和域名规则；你手动建的路由节点、路由规则、节点本身、访问控制都不动。
- 写之前自动备份 `/etc/config/homeproxy`，回滚命令会打印在输出里。
- 还没添加节点时脚本报错退出，先去 LuCI 添加节点再跑。
- jsDelivr 的 `@main` 链接可能有 CDN 缓存，跑的时候看脚本打印的版本号是不是最新版。
