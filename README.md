# 介绍

最好用的 sing-box 一键安装脚本 & 管理脚本

# 特点

- 快速安装
- 无敌好用
- 零学习成本
- 自动化 TLS
- 简化所有流程
- 兼容 sing-box 命令
- 强大的快捷参数
- 支持所有常用协议
- 一键添加 VLESS-REALITY (默认)
- 一键添加 TUIC
- 一键添加 Trojan
- 一键添加 Hysteria2
- 一键添加 AnyTLS
- 一键添加 Shadowsocks 2022
- 一键添加 VMess-(TCP/HTTP/QUIC)
- 一键添加 VMess-(WS/H2/HTTPUpgrade)-TLS
- 一键添加 VLESS-(WS/H2/HTTPUpgrade)-TLS
- 一键添加 Trojan-(WS/H2/HTTPUpgrade)-TLS
- 一键启用 BBR
- 一键更改伪装网站
- 一键更改 (端口/UUID/密码/域名/路径/加密方式/SNI/等...)
- 可选的整机月度出站流量统计与配额保护（vnStat 2）
- Clash Verge Rev / Mihomo 订阅可在节点名中显示本账期剩余流量
- 还有更多...

# 设计理念

设计理念为：**高效率，超快速，极易用**

脚本基于作者的自身使用需求，以 **多配置同时运行** 为核心设计

并且专门优化了，添加、更改、查看、删除、这四项常用功能

你只需要一条命令即可完成 添加、更改、查看、删除、等操作

例如，添加一个配置仅需不到 1 秒！瞬间完成添加！其他操作亦是如此！

脚本的参数非常高效率并且超级易用，请掌握参数的使用

# 文档

安装及使用：https://233boy.com/sing-box/sing-box-script/

# 月度出站流量保护

默认关闭。启用后按指定网卡统计整机月度出站流量（TX），每分钟检查一次；达到额度或统计异常时停止 sing-box，并阻止启动。新账期需手动启动，SSH 等其他服务不受影响。统计存在延迟，请预留流量余量。

以 root 操作，需安装 vnStat 2+、jq、flock、ip，并使用 systemd 或 OpenRC。Debian/Ubuntu 可执行 `apt-get install -y vnstat jq util-linux iproute2`。

将 `eth0` 替换为实际公网网卡，额度按需调整：

```bash
sing-box traffic enable eth0 900GB       # 启用保护，不自动启动 sing-box
sing-box traffic                        # 查看本账期用量和额度
sing-box traffic limit 850GB             # 修改额度，保留已用量
sing-box traffic used 120GB              # 按服务商账单校准本账期已用 TX
sing-box traffic check                   # 立即检查并执行保护
sing-box traffic disable                 # 关闭保护，保留 vnStat 历史
```

流量值使用整数和单位，如 `900GB`、`1TiB`（GB 为十进制，GiB 为二进制）。vnStat 从开始监控后累计，首次启用可用 `traffic used` 补齐本账期用量；校准值仅对当前账期有效，账期跟随 vnStat 设置。

# Clash 客户端显示剩余流量

适用于本脚本默认生成的单用户 VLESS Reality TCP 节点。使用服务器公网 IPv4，无需域名。支持 Azure 等通过地址映射提供公网 IP 的主机，脚本会设置 Caddy 的 `default_sni`，让未发送 SNI 的客户端也能获得对应证书。先按上节启用流量保护，确认 `sing-box traffic` 显示的网卡、额度和已用量正确。达到额度时会停止 sing-box。

在防火墙和安全组放行 TCP 80 和 8443。Caddy 使用 80 端口完成 Let's Encrypt 短期 IP 证书验证和续期，8443 提供 HTTPS 订阅。没有安装 Caddy 时，脚本会自动安装。已有 Caddy 需由本脚本管理并支持 ACME 的 `profile shortlived`，本地测试版本为 2.11.4。启用和撤销订阅会重启 Caddy，短暂影响它托管的其他站点。

```bash
# 将示例 IP 换成服务器公网 IPv4。只有一个符合条件的节点时自动选择
sing-box subscription enable 203.0.113.10

# 有多个符合条件的节点时，改用下面的命令指定 /etc/sing-box/conf 中的文件
sing-box subscription enable 203.0.113.10 VLESS-REALITY-12345.json
```

复制输出的 HTTPS 链接，在 FlClash 或 Clash Verge Rev 中作为远程配置导入并启用，建议设置定时更新。首次签发证书可能需要几分钟，失败时检查 Caddy 日志和端口。订阅包含一个节点和一个默认走该节点的全局匹配规则。支持流量信息的订阅卡片可显示已用量和总量，代理列表中的节点名显示如 `sing-box · 剩余 780.00 GB`。单独导入原来的分享链接不会更新余额。

数据取自整张网卡本账期校准后的 TX，所有用户共享。订阅通过 `Subscription-Userinfo` 报告已用量和额度，超额时按额度显示，剩余为零。余额随订阅刷新，另有 vnStat 写入和每分钟检查的延迟。统计过期或跨期尚未更新时订阅请求会失败，客户端可能保留上次结果。

链接包含访问密钥，请勿分享。节点配置在发布时复制，流量数据动态更新。修改、删除节点前请执行 `sing-box subscription disable` 撤销链接，需要时重新发布并导入新链接。撤销链接不会使已下载的节点凭据失效。关闭流量保护或卸载时也会撤销订阅。

# 帮助

使用：`sing-box help`

```
sing-box script v1.0 by 233boy
Usage: sing-box [options]... [args]...

基本:
   v, version                                      显示当前版本
   ip                                              返回当前主机的 IP
   pbk                                             同等于 sing-box generate reality-keypair
   get-port                                        返回一个可用的端口
   ss2022                                          返回一个可用于 Shadowsocks 2022 的密码

一般:
   a, add [protocol] [args... | auto]              添加配置
   c, change [name] [option] [args... | auto]      更改配置
   d, del [name]                                   删除配置**
   i, info [name]                                  查看配置
   qr [name]                                       二维码信息
   url [name]                                      URL 信息
   log                                             查看日志
更改:
   full [name] [...]                               更改多个参数
   id [name] [uuid | auto]                         更改 UUID
   host [name] [domain]                            更改域名
   port [name] [port | auto]                       更改端口
   path [name] [path | auto]                       更改路径
   passwd [name] [password | auto]                 更改密码
   key [name] [Private key | auto] [Public key]    更改密钥
   method [name] [method | auto]                   更改加密方式
   sni [name] [ ip | domain]                       更改 serverName
   new [name] [...]                                更改协议
   web [name] [domain]                             更改伪装网站

进阶:
   dns [...]                                       设置 DNS
   dd, ddel [name...]                              删除多个配置**
   fix [name]                                      修复一个配置
   fix-all                                         修复全部配置
   fix-caddyfile                                   修复 Caddyfile
   fix-config.json                                 修复 config.json
   import                                          导入 sing-box/v2ray 脚本配置

管理:
   un, uninstall                                   卸载
   u, update [core | sh | caddy] [ver]             更新
   U, update.sh                                    更新脚本
   s, status                                       运行状态
   start, stop, restart [caddy]                    启动, 停止, 重启
   t, test                                         测试运行
   reinstall                                       重装脚本

流量配额:
   traffic [status]                                查看本账期出站流量及配额
   traffic enable <interface> <limit>              启用配额，例如 eth0 900GB
   traffic limit <limit>                           修改配额，不清零用量
   traffic used <current-period-provider-tx>       校准本账期已用 TX
   traffic check                                   立即检查并执行保护
   traffic disable                                 关闭保护并撤销订阅，保留 vnStat 历史
   subscription enable <IPv4> [节点文件名]         发布 Clash 订阅
   subscription disable                            撤销 Clash 订阅

测试:
   debug [name]                                    显示一些 debug 信息, 仅供参考
   gen [...]                                       同等于 add, 但只显示 JSON 内容, 不创建文件, 测试使用
   no-auto-tls [...]                               同等于 add, 但禁止自动配置 TLS, 可用于 *TLS 相关协议
其他:
   bbr                                             启用 BBR, 如果支持
   bin [...]                                       运行 sing-box 命令, 例如: sing-box bin help
   [...] [...]                                     兼容绝大多数的 sing-box 命令, 例如: sing-box generate uuid
   h, help                                         显示此帮助界面

谨慎使用 del, ddel, 此选项会直接删除配置; 无需确认
反馈问题) https://github.com/233boy/sing-box/issues
文档(doc) https://233boy.com/sing-box/sing-box-script/
```
