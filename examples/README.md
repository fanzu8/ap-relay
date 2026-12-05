# From zero to working

**English** | [中文](README_zh.md)

Using Alpine / postmarketOS as the example. On other distros, replace the package
manager (see `docs/porting.md`).

> Variables such as `$AP_IF`, `$TUN_DEV`, `$GLOBAL_PORT`, `$UI_PORT`, and
> `$DNS_PORT` below come from `/etc/ap-relay.conf`. In a root shell, run
> `. /etc/ap-relay.conf` first, or replace them with actual values.

## 0. Pre-flight checks

```sh
iw list | grep -A4 'valid interface combinations'   # AP and managed must coexist
ls -l /dev/net/tun
ip -V
```

## 1. Install dependencies

```sh
# Alpine / postmarketOS
sudo apk add hostapd dnsmasq nftables iw iproute2 curl

# Debian / Ubuntu
# sudo apt install hostapd dnsmasq nftables iw iproute2 curl
```

mihomo uses the official static binary (not bundled):

```sh
# arm64 example; replace the version as needed
curl -L -o /tmp/mihomo.gz \
  https://github.com/MetaCubeX/mihomo/releases/download/v1.19.33/mihomo-linux-arm64-v1.19.33.gz
gunzip -f /tmp/mihomo.gz
sudo install -m 755 /tmp/mihomo /usr/local/bin/mihomo
mihomo -v
```

> NAT is handled by `ap-fw.sh`: it uses nft first and falls back to iptables.
> On Alpine / postmarketOS, installing `nftables` is enough; no separate
> iptables package is required.

## 2. Install scripts and config templates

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

`mihomo-apply.sh` looks for the template there by default; you can also pass a
path explicitly.

## 3. Edit the configs

```sh
sudo vi /etc/ap-relay.conf     # interface names, subnet, TUN name, ports
sudo vi /etc/ap-hotspot.conf   # SSID, password, band, channel
```

At minimum, confirm:

- `STA_IF` is the interface that actually connects upstream
- `AP_IF` does not collide with an existing interface
- `UPLINK_IF` is correct (use `eth0` for a wired uplink)

Keep credentials in a separate root-only file:

```sh
sudo install -m 600 /dev/null /etc/ap-relay.local.conf
sudo tee /etc/ap-relay.local.conf >/dev/null <<'EOF'
SECRET='CHANGE_ME_DASHBOARD_SECRET'
SUB_URL='https://example.com/link/CHANGE_ME?clash=1'
EOF
```

> Do not put `SECRET` or `SUB_URL` in `/etc/ap-relay.conf`, and never commit
> them to the repository.

## 4. Configure mihomo

```sh
sudo mkdir -p /etc/mihomo/providers
# Preview: render + verify + diff, without touching the live config
sudo mihomo-apply.sh --dry-run

# Apply: render -> verify -> backup -> replace -> restart -> wait for ports
sudo mihomo-apply.sh
```

Notes:

- The provider is `type: http`: on first start mihomo downloads the nodes from
  `SUB_URL` into `path`, so you do not place `providers/*.yaml` by hand.
- `SECRET` / `SUB_URL` come from `/etc/ap-relay.local.conf`; the rendered
  `/etc/mihomo/config.gen.yaml` is forced to mode 600.
- After editing `/etc/ap-relay.conf`, rerun `mihomo-apply.sh`. Do not edit the
  generated file.

### Multiple subscriptions (optional)

The template ships with one active provider and a commented second provider.
To add another airport:

1. Put the second URL in the root-only local file:

   ```sh
   sudo tee -a /etc/ap-relay.local.conf >/dev/null <<'EOF'
   SUB_URL_2='https://example.com/link/CHANGE_ME_2?clash=1'
   EOF
   ```

2. Uncomment the provider lines between `# >>> optional second provider` and
   `# <<< optional second provider` in the installed template
   (`/usr/local/share/ap-relay/mihomo.config.yaml`). Remove only the leading
   `#` from the provider lines and keep the two marker lines commented. It already sets
   `proxy: DIRECT` and an `additional-prefix`, so the second airport's nodes
   are distinguishable and fetching the subscription does not depend on the
   first airport. After uncommenting, keep two spaces before the provider name
   and four spaces before its fields. The name comes from `PROVIDER_NAME_2`
   (default `provider_b`); uncomment or set it in `/etc/ap-relay.conf` to use a
   different name. Provider names should use ASCII letters/digits/`._-`.

3. Pooled groups in the template already use:

   ```yaml
   include-all-providers: true
   ```

   so the new provider is included automatically. If your installed template
   still lists providers explicitly, replace the `use` line with
   `include-all-providers: true`, or add the second provider to `use`.

   If you want to force one airport, add a per-airport `url-test` group. Do not
   use a plain `select` group here: it defaults to the provider's first node,
   which may be an info/advertisement or dead node.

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

   If you need manual node selection, use a `select` group with a `url-test`
   subgroup as its first `proxies` entry, and make that subgroup `lazy: false`.
   Add the per-airport group name to the manual-entry group's `proxies` list so
   it is selectable from the main entry.

4. Apply and check both:

   ```sh
   . /etc/ap-relay.conf
   sudo mihomo-apply.sh --dry-run
   sudo mihomo-apply.sh
   sudo mihomo-ctl.sh refresh "$PROVIDER_NAME"
   sudo mihomo-ctl.sh refresh "${PROVIDER_NAME_2:-provider_b}"
   ```

The template also includes a `📌 固定节点` select group with
`include-all-providers: true`. Pick it in the UI and click a node to pin it;
`profile.store-selected: true` keeps the choice across restarts.

The verifier checks every provider, not just the first one. Nodes from all
providers are pooled by `include-all-providers`; use `filter` on a group to
select a region, and `override.additional-prefix` to keep duplicate node names
apart.

Keep geo data local so startup does not need to download it (and so
`geo-auto-update` has a file to register against):

```sh
sudo curl -L -o /etc/mihomo/geoip.metadb \
  https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb
sudo curl -L -o /etc/mihomo/geosite.dat \
  https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat
sudo chown root:root /etc/mihomo/geoip.metadb /etc/mihomo/geosite.dat
```

Optional: dashboard (static files only)

```sh
# zashboard example
curl -L -o /tmp/zash.zip https://github.com/Zephyruso/zashboard/releases/download/v3.30.0/dist-no-fonts.zip
sudo mkdir -p /etc/mihomo/ui && sudo unzip -o /tmp/zash.zip -d /tmp/zash
sudo cp -r /tmp/zash/dist/* /etc/mihomo/ui/
```

## 5. Install the firewall rules

```sh
# Render the template: ${AP_IF} / ${TUN_DEV} / port placeholders are substituted
sudo ap-render.sh templates/51_hotspot.nft /etc/nftables.d/51_hotspot.gen.nft
sudo nft -c -f /etc/nftables.d/51_hotspot.gen.nft     # syntax check
sudo systemctl restart nftables
```

> Do not drop this file into the same path on non-Alpine systems; see the
> firewall section in `docs/porting.md`.

## 6. Start

```sh
sudo systemctl enable --now ap-hostapd ap-dnsmasq ap-mihomo ap-firewall
systemctl status ap-hostapd ap-dnsmasq ap-mihomo ap-firewall
```

## 7. Verify

```sh
# services
systemctl is-active ap-hostapd ap-dnsmasq ap-mihomo ap-firewall

# hotspot
iw dev <AP_IF> info | grep -E 'ssid|channel'

# does DNS return fake IPs? (critical)
nslookup www.example.com <AP_IP>        # expect 198.18.x.x

# proxy itself (without going through the hotspot)
curl -x 127.0.0.1:$GLOBAL_PORT -o /dev/null -w '%{http_code}\n' https://www.example.com
# egress IP: visit any "what is my IP" site; it should show the node's location

# subscription: confirm it is an HTTP provider and nodes are downloaded
sudo mihomo-ctl.sh refresh

# one-shot health check
sudo ap-diag.sh
```

Finally, connect a client to the hotspot and open a foreign site in a browser.

## 8. When something goes wrong

Start with:

```sh
sudo ap-diag.sh
journalctl -u ap-mihomo -n 50
journalctl -u ap-hostapd -n 30
```

Then use the "symptom → command → interpretation" table in
`docs/troubleshooting.md`.
