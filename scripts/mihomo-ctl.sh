#!/bin/sh
# ===========================================================================
# 运行时操作：热重载 + 刷新 provider（原 mihomo-reload.sh + mihomo-refresh.sh）
# ===========================================================================
# 职责：只通过本机 REST API 操作「已经在运行的」mihomo，不渲染、不替换文件。
#
#   reload  : 校验后 PUT /configs?force=true（进程不重启、不断网）
#   refresh : PUT /providers/proxies/<name>，立刻重拉一次订阅
#
# 用法：
#   mihomo-ctl.sh reload [-f] [平台配置] [私有配置]
#   mihomo-ctl.sh refresh [provider名] [平台配置] [私有配置]
#
# reload 的 -f：热重载失败时回退到完整重启（会断几秒）；不带 -f 则绝不重启。
# refresh 的 provider 省略时取 PROVIDER_NAME（默认 juzi）。
#
# 两个子命令原先各占一个文件，共用同一套变量层与能力层；合并后
#   mihomo-reload.sh ...  →  mihomo-ctl.sh reload ...
#   mihomo-refresh.sh ... →  mihomo-ctl.sh refresh ...
#
# 适用场景：
#   - 只改了规则 / 分组 / provider 参数：reload 即可。
#   - 改了 tun、dns、监听端口这类启动期参数：reload 不会生效，
#     请改用 mihomo-apply.sh（它会重启并等端口）。
#   - 只想马上拉一次订阅：refresh。
#
# 平台差异（systemd / Padavan）只在 mihomo_restart 里，本脚本不判断平台。
# 输出里不含订阅地址与 secret。
# ===========================================================================
set -eu

here=$(dirname "$0")

usage() {
	printf '用法:\n' >&2
	printf '  %s reload [-f] [平台配置] [私有配置]\n' "$0" >&2
	printf '  %s refresh [provider名] [平台配置] [私有配置]\n' "$0" >&2
}

cmd=${1:-}
case "$cmd" in
	reload|refresh) ;;
	*)
		usage
		exit 1
		;;
esac
shift

# 各子命令的参数位置不同，先各自解析，再统一载入变量层。
conf=
localconf=
case "$cmd" in
	reload)
		force=0
		if [ "${1:-}" = "-f" ]; then
			force=1
			shift
		fi
		conf=${1:-}
		localconf=${2:-}
		;;
	refresh)
		name=${1:-}
		conf=${2:-}
		localconf=${3:-}
		;;
esac

MIHOMO_PLATFORM_CONF=$conf
MIHOMO_LOCAL_CONF=$localconf
. "$here/mihomo-vars.sh"
. "$here/mihomo-lib.sh"

# ---------------------------------------------------------------------------
# reload
# ---------------------------------------------------------------------------
do_reload() {
	cfg=$(mihomo_conf_file) || cfg=
	[ -n "$cfg" ] || mihomo_die "找不到 mihomo 配置（/etc/mihomo/config.gen.yaml 或持久分区里的同名文件）"

	# 先确认凭据存在；没有 secret 时 API 只会返回 401，不如直接报原因。
	mihomo_secret "$cfg" >/dev/null || mihomo_die "配置里没有 secret，无法调用 API"

	# ---- 1. 语法校验：不通过就原地停下，线上配置一个字节都不动 ----
	printf '校验配置 %s ...\n' "$cfg"
	tlog="/tmp/mihomo-reload.$$.log"
	trap 'rm -f "$tlog" "${out:-}" >/dev/null 2>&1' EXIT INT TERM
	mihomo_test_config "$cfg" "$tlog" || rc=$?
	rc=${rc:-0}
	if [ "$rc" != "0" ]; then
		if [ "$rc" = "2" ]; then
			mihomo_die "找不到 mihomo 二进制，无法校验"
		fi
		printf '校验失败，未重载：\n' >&2
		tail -5 "$tlog" | sed 's/^/  /' >&2
		exit 1
	fi

	# ---- 2. 热重载 ----
	out="/tmp/mihomo-reload.$$.out"
	code=$(mihomo_api PUT '/configs?force=true' "{\"path\":\"$cfg\"}" "$out")

	if [ "$code" = "204" ]; then
		printf '已热重载（进程未重启）\n'
		exit 0
	fi

	printf '热重载失败 (http=%s)\n' "$code" >&2
	[ -s "$out" ] && sed -n '1,3p' "$out" | sed 's/^/  /' >&2

	# ---- 3. 可选回退：只有显式 -f 才重启，避免误操作把代理打断 ----
	if [ "$force" = "1" ]; then
		printf '回退到完整重启...\n' >&2
		mihomo_restart
		exit $?
	fi

	printf '配置未生效；确认要重启请加 -f，或改用 mihomo-apply.sh\n' >&2
	exit 1
}

# ---------------------------------------------------------------------------
# refresh
# ---------------------------------------------------------------------------
# 优先 jq（结构化、可靠）；没有 jq 用 python3；再没有就按字段名做文本匹配。
# 文本匹配只用于“给人看的摘要”，不参与任何判断以外的逻辑。
refresh_field() {
	if have jq; then
		jq -r --arg k "$1" '.[$k] // empty' "$tmp" 2>/dev/null | head -1
	elif have python3; then
		python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
v = d.get(sys.argv[2])
print("" if v is None else v)' "$tmp" "$1" 2>/dev/null
	else
		tr ',' '\n' < "$tmp" |
			sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" | head -1
	fi
}

refresh_count_proxies() {
	if have jq; then
		jq -r '.proxies | length' "$tmp" 2>/dev/null
	elif have python3; then
		python3 -c 'import json,sys
print(len(json.load(open(sys.argv[1])).get("proxies", [])))' "$tmp" 2>/dev/null
	else
		# fallback：provider 条目里每个有效节点都带 "alive" 字段。
		tr ',' '\n' < "$tmp" | grep -c '"alive"' || true
	fi
}

do_refresh() {
	[ -n "$name" ] || name=$PROVIDER_NAME

	cfg=$(mihomo_conf_file) || cfg=
	[ -n "$cfg" ] || mihomo_die "找不到 mihomo 配置"
	mihomo_secret "$cfg" >/dev/null || mihomo_die "配置里没有 secret，无法调用 API"

	tmp="/tmp/mihomo-refresh.$$.json"
	put="/tmp/mihomo-refresh.$$.put"
	trap 'rm -f "$tmp" "$put" >/dev/null 2>&1' EXIT INT TERM

	# ---- 1. 触发刷新 ------------------------------------------------------
	printf '刷新 provider: %s\n' "$name"
	code=$(mihomo_api PUT "/providers/proxies/$name" '' "$put")

	if [ "$code" != "204" ]; then
		printf '刷新失败 (http=%s)\n' "$code" >&2
		[ -s "$put" ] && sed -n '1,3p' "$put" >&2
		exit 1
	fi
	printf '已触发刷新 (http=204)\n'

	# ---- 2. 读回状态 ------------------------------------------------------
	code=$(mihomo_api GET "/providers/proxies/$name" '' "$tmp")
	[ "$code" = "200" ] || {
		printf '读取 provider 状态失败 (http=%s)\n' "$code" >&2
		exit 1
	}

	vt=$(refresh_field vehicleType)
	ua=$(refresh_field updatedAt)
	n=$(refresh_count_proxies)

	printf '  type      : %s\n' "${vt:-?}"
	printf '  updatedAt : %s\n' "${ua:-?}"
	printf '  proxies   : %s\n' "${n:-?}"

	case "$vt" in
		HTTP) ;;
		File) printf '  注意: file 型 provider，PUT 只重读本地文件，不会下载新订阅。\n' >&2 ;;
		*)    printf '  注意: vehicleType=%s，请确认配置里的 provider 是 type: http。\n' "${vt:-?}" >&2 ;;
	esac

	# ---- 3. 顺带看一眼缓存文件（path 相对数据目录） -----------------------
	p=$(awk -v n="$name" '$0 == "  " n ":" { f = 1; next } f && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { exit } f && /^    path:/ { print $2; exit }' "$cfg" | tr -d '"')
	if [ -n "$p" ]; then
		case "$p" in
			/*) f=$p ;;
			*)  f="$(dirname "$cfg")/${p#./}" ;;
		esac
		if [ -f "$f" ]; then
			printf '  缓存文件  : %s（%s 字节）\n' "$f" "$(wc -c < "$f" | tr -d ' ')"
		fi
	fi
}

case "$cmd" in
	reload) do_reload ;;
	refresh) do_refresh ;;
esac
