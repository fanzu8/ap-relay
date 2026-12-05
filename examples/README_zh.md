# 从零到能用

[English](README.md) | **中文**

以 Alpine / postmarketOS 为例。其他发行版把包管理器换掉即可（见 `docs/porting_zh.md`）。

> 下面命令里的 `$AP_IF`、`$TUN_DEV`、`$GLOBAL_PORT`、`$UI_PORT`、`$DNS_PORT`
> 等变量来自 `/etc/ap-relay.conf`。在 root shell 里先执行 `. /etc/ap-relay.conf`，
> 或者替换成实际值。

## 0. 前置检查

```sh
iw list | grep -A4 'valid interface combinations'   # 要有 AP 与 managed 共存
ls -l /dev/net/tun
ip -V
```

## 1. 装依赖

```sh
# Alpine / postmarketOS
sudo apk add hostapd dnsmasq nftables iw iproute2 curl

# Debian / Ubuntu
# sudo apt install hostapd dnsmasq nftables iw iproute2 curl
```

mihomo 用官方静态二进制（不随本仓库分发）：

```sh
# 以 arm64 为例，版本自行替换
curl -L -o /tmp/mihomo.gz \
  https://github.com/MetaCubeX/mihomo/releases/download/v1.19.33/mihomo-linux-arm64-v1.19.33.gz
gunzip -f /tmp/mihomo.gz
sudo install -m 755 /tmp/mihomo /usr/local/bin/mihomo
mihomo -v
```

## 2. 放脚本和配置模板

```sh
sudo install -m 755 scripts/*.sh /usr/local/bin/
sudo install -m 644 templates/ap-relay.conf   /etc/ap-relay.conf
sudo install -m 600 templates/ap-hotspot.conf /etc/ap-hotspot.conf
sudo install -m 644 templates/systemd/*.service /etc/systemd/system/
sudo mkdir -p /usr/local/share/ap-relay
sudo install -m 644 templates/mihomo.config.yaml /usr/local/share/ap-relay/
sudo mkdir -p /etc/hostapd
sudo systemctl daemon-reload
```

`mihomo-apply.sh` 默认从这里找模板；也可以显式传路径。

## 3. 改配置

```sh
sudo vi /etc/ap-relay.conf     # 接口名、网段、TUN 名、端口
sudo vi /etc/ap-hotspot.conf   # SSID、密码、频段、信道
```

至少要确认：

- `STA_IF` 是真正连上游的那个接口
- `AP_IF` 不与已有接口重名
- `UPLINK_IF` 正确（有线上行改成 `eth0`）

凭据单独放一个只有 root 能读的文件：

```sh
sudo install -m 600 /dev/null /etc/ap-relay.local.conf
sudo tee /etc/ap-relay.local.conf >/dev/null <<'EOF'
SECRET='CHANGE_ME_DASHBOARD_SECRET'
SUB_URL='https://example.com/link/CHANGE_ME?clash=1'
EOF
```

> `SECRET` 和 `SUB_URL` 不要写进 `/etc/ap-relay.conf`，更不要提交到仓库。

## 4. 配 mihomo

```sh
sudo mkdir -p /etc/mihomo/providers
# 预览：渲染 + 校验 + 差异，不动线上配置
sudo mihomo-apply.sh --dry-run

# 确认无误后生效：渲染 → 校验 → 备份 → 替换 → 重启 → 等端口
sudo mihomo-apply.sh
```

说明：

- provider 是 `type: http`，首次启动时 mihomo 会自己按 `SUB_URL` 下载节点到
  `path`，不需要手工放 `providers/*.yaml`。
- `SECRET` / `SUB_URL` 从 `/etc/ap-relay.local.conf` 注入；渲染出的
  `/etc/mihomo/config.gen.yaml` 会被强制设为 600。
- 改完 `/etc/ap-relay.conf` 后重新执行 `mihomo-apply.sh` 即可，不要手改生成物。

### 多个订阅（可选）

模板默认只有一个启用的 provider，第二个 provider 是注释状态。要加另一个机场：

1. 把第二个订阅地址写进只有 root 能读的私有配置：

   ```sh
   sudo tee -a /etc/ap-relay.local.conf >/dev/null <<'EOF'
   SUB_URL_2='https://example.com/link/CHANGE_ME_2?clash=1'
   EOF
   ```

2. 取消已安装模板（`/usr/local/share/ap-relay/mihomo.config.yaml`）里
   `# >>> optional second provider` 到 `# <<< optional second provider`
   之间 provider 行的注释：只去掉 provider 行行首的 `#`，保留两行标记的注释。
   示例块已经带 `proxy: DIRECT` 和
   `additional-prefix`，所以第二个机场的节点能区分，拉订阅也不依赖第一个机场。
   取消注释后确认：provider 名字前有两个空格，字段前有四个空格。名字来自
   `PROVIDER_NAME_2`（默认 `provider_b`）；要改名就在 `/etc/ap-relay.conf`
   里取消注释或直接设置。provider 名字建议只用 ASCII 字母/数字/`._-`。

3. 模板里的混合组已经用：

   ```yaml
   include-all-providers: true
   ```

   所以新 provider 会自动纳入。如果你手上的模板还是显式 `use` 列表，
   把 `use` 换成 `include-all-providers: true`，或者把第二个 provider 加进 `use`。

   想单独强制某个机场，加 per-airport 的 `url-test` 组。不要用裸的
   `select` 组：它会默认选 provider 的第一个节点，可能是官网/公告或死节点。

   ```yaml
   - name: 一元机场
     type: url-test
     use: [${PROVIDER_NAME}]
     url: https://www.gstatic.com/generate_204
     interval: 180
     tolerance: 100
     lazy: false
   - name: 另一机场
     type: url-test
     use: [${PROVIDER_NAME_2}]
     url: https://www.gstatic.com/generate_204
     interval: 180
     tolerance: 100
     lazy: false
   ```

   需要手动选节点的话，用 `select` 组 + 一个 `url-test` 子组，把子组放在
   `proxies` 第一位，并让子组 `lazy: false`。最后把 per-airport 组名加到主入口组的
   `proxies` 列表里，才能从主入口选到它。

4. 应用并检查两个 provider：

   ```sh
   . /etc/ap-relay.conf
   sudo mihomo-apply.sh --dry-run
   sudo mihomo-apply.sh
   sudo mihomo-ctl.sh refresh "$PROVIDER_NAME"
   sudo mihomo-ctl.sh refresh "${PROVIDER_NAME_2:-provider_b}"
   ```

模板还带一个 `📌 固定节点` select 组，使用 `include-all-providers`。在 UI 里选它并点某个节点
即可固定；`profile.store-selected: true` 会让选择在重启后保留。

校验脚本会逐个检查所有 provider，不只检查第一个。混合组用
`include-all-providers` 把各家的节点放进同一个池子；想按地区筛就用组上的 `filter`，
节点重名就用 `override.additional-prefix` 区分。

geo 数据放本地，避免首次启动时联网拉取（`geo-auto-update` 也需要目录里先有一个 geo 文件）：

```sh
sudo curl -L -o /etc/mihomo/geoip.metadb \
  https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb
sudo curl -L -o /etc/mihomo/geosite.dat \
  https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat
sudo chown root:root /etc/mihomo/geoip.metadb /etc/mihomo/geosite.dat
```

可选：面板（纯静态）

```sh
# 以 zashboard 为例
curl -L -o /tmp/zash.zip https://github.com/Zephyruso/zashboard/releases/download/v3.30.0/dist-no-fonts.zip
sudo mkdir -p /etc/mihomo/ui && sudo unzip -o /tmp/zash.zip -d /tmp/zash
sudo cp -r /tmp/zash/dist/* /etc/mihomo/ui/
```

## 5. 接入防火墙规则

```sh
# 渲染模板：${AP_IF} / ${TUN_DEV} / 端口占位符会自动替换
sudo ap-render.sh templates/51_hotspot.nft /etc/nftables.d/51_hotspot.gen.nft
sudo nft -c -f /etc/nftables.d/51_hotspot.gen.nft     # 语法检查
sudo systemctl restart nftables
```

> NAT 由 `ap-fw.sh` 负责：它优先使用 nft，nft 不存在时回退 iptables。
> Alpine / postmarketOS 装 `nftables` 即可，不需要额外装 iptables。

> 非 Alpine 系统不要直接放这个路径，见 `docs/porting_zh.md` 的防火墙一节。

## 6. 启动

```sh
sudo systemctl enable --now ap-hostapd ap-dnsmasq ap-mihomo ap-firewall
systemctl status ap-hostapd ap-dnsmasq ap-mihomo ap-firewall
```

## 7. 验证

```sh
# 服务
systemctl is-active ap-hostapd ap-dnsmasq ap-mihomo ap-firewall

# 热点
iw dev <AP_IF> info | grep -E 'ssid|channel'

# DNS 是否返回假 IP（关键）
nslookup www.example.com <AP_IP>        # 期望 198.18.x.x

# 代理本身（不经过热点）
curl -x 127.0.0.1:$GLOBAL_PORT -o /dev/null -w '%{http_code}\n' https://www.example.com
# 出口 IP：访问任意“查询我的 IP”网站，应显示节点所在地

# 订阅：确认是 HTTP provider，节点已下载
sudo mihomo-ctl.sh refresh

# 一键体检
sudo ap-diag.sh
```

最后用一台客户端连上热点，打开浏览器访问一个境外站点。

## 8. 出问题

先看：

```sh
sudo ap-diag.sh
journalctl -u ap-mihomo -n 50
journalctl -u ap-hostapd -n 30
```

对照 `docs/troubleshooting_zh.md` 的「症状 → 命令 → 判断」。
