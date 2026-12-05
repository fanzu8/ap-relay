#!/bin/sh
# ===========================================================================
# 配置管线：渲染 + 校验（原 mihomo-render.sh + mihomo-verify.sh）
# ===========================================================================
# 职责：只做两件纯转换，不改线上配置、不重启、不拉订阅。
#
#   render : <模板> + <变量> → <配置文件>
#   verify : <配置文件> → 通过 / 失败
#
# 用法：
#   mihomo-config.sh render <模板> <输出> [平台配置] [私有配置]
#   mihomo-config.sh verify <配置文件> [平台配置] [私有配置]
#
# 例：
#   mihomo-config.sh render templates/mihomo.config.yaml /tmp/preview.yaml
#   mihomo-config.sh verify /etc/mihomo/config.gen.yaml
#
# 两个子命令原先各占一个文件，共用同一套变量层与能力层；合并后
#   mihomo-render.sh ...  →  mihomo-config.sh render ...
#   mihomo-verify.sh ...  →  mihomo-config.sh verify ...
#
# render 的行为与约束：
#   - 只替换 ${NAME} 形式、且 NAME 在 MIHOMO_VAR_LIST 里的占位符；
#     注释里出现的其它 ${...} 原样保留。
#   - 发现清单外的占位符就失败退出，绝不把 ${...} 留在线上配置里。
#   - 先写 <输出>.new，成功后才 mv：失败不会留下半截配置。
#   - 输出权限固定 600：文件里有 secret 和订阅地址。
#   - 用 awk 而不是 sed 拼 -e：值里带 / & | \ 都不需要转义。
#   - 变量通过环境传给 awk（ENVIRON），不需要临时文件，也不用 mktemp。
#
# verify 的检查项（任一失败即退出 1）：
#   1. 没有残留占位符（@@NAME@@ 或 ${NAME}）
#   2. mihomo -t 语法校验通过
#   3. secret 非空
#   4. 每个 provider 必须是 type: http，且有 url 与正整数 interval
#   5. 分组与规则条数合理（分组 >= 1，规则 >= 1000）
#   6. mixed-port 存在且与 GLOBAL_PORT 一致
#
# 工具约束：grep / awk / sed / tr；路由器没有 python3、mktemp、diff、cmp、
# sha256sum；手机没有 jq。本文件不依赖后者。
# ===========================================================================
set -eu

here=$(dirname "$0")

usage() {
	printf '用法:\n' >&2
	printf '  %s render <模板> <输出> [平台配置] [私有配置]\n' "$0" >&2
	printf '  %s verify <配置文件> [平台配置] [私有配置]\n' "$0" >&2
}

cmd=${1:-}
case "$cmd" in
	render|verify) ;;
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
	render)
		[ "$#" -ge 2 ] || { usage; exit 1; }
		src=$1
		dst=$2
		conf=${3:-}
		localconf=${4:-}
		;;
	verify)
		[ "$#" -ge 1 ] || { usage; exit 1; }
		cfg=$1
		conf=${2:-}
		localconf=${3:-}
		;;
esac

# 配置层在前，能力层在后；纯转换只需要变量与少量工具函数。
MIHOMO_PLATFORM_CONF=$conf
MIHOMO_LOCAL_CONF=$localconf
. "$here/mihomo-vars.sh"
. "$here/mihomo-lib.sh"

# ---------------------------------------------------------------------------
# render
# ---------------------------------------------------------------------------
do_render() {
	[ -r "$src" ] || mihomo_die "读不到模板: $src"

	mkdir -p "$(dirname "$dst")"

	# 原子替换：先写 .new，成功后 rename 覆盖。
	new="${dst}.new"
	trap 'rm -f "$new" >/dev/null 2>&1' EXIT INT TERM

	# 把清单里的变量标记为导出，awk 通过 ENVIRON 读取它们的当前值。
	for _v in $MIHOMO_VAR_LIST; do
		eval "export $_v"
	done

	# 逐行替换。match() 的 RSTART/RLENGTH 比手工扫字符简单，也不会死循环。
	# 模板行里可能有多个占位符，所以 while 循环处理完当前行再 print。
	#
	# 把 $MIHOMO_VAR_LIST 传给 awk，只认清单里的名字：
	# 不能直接用 `name in ENVIRON` 判断，因为环境里还有 HOME/PATH 等无关变量，
	# 那样模板里写 ${HOME} 会被静默替换成宿主机路径。
	#
	# 清单是多行文本，awk -v 不接受字符串里的换行，先压成一行（空格分隔）。
	_var_names=$(printf '%s' "$MIHOMO_VAR_LIST" | tr '\n' ' ')

	awk -v vars="$_var_names" '
BEGIN {
	# 默认 FS 就是空白，足够把清单拆成数组。
	_n = split(vars, _list)
	for (_i = 1; _i <= _n; _i++) allowed[_list[_i]] = 1
}
{
	line = $0
	out = ""
	while (match(line, /\$\{[A-Za-z_][A-Za-z0-9_]*\}/)) {
		name = substr(line, RSTART + 2, RLENGTH - 3)
		if (name in allowed) {
			out = out substr(line, 1, RSTART - 1) ENVIRON[name]
		} else {
			# 用 @@NAME@@ 占位，END 里统一报错；这样失败信息能列出全部漏项。
			unknown[name] = 1
			out = out substr(line, 1, RSTART - 1) "@@" name "@@"
		}
		line = substr(line, RSTART + RLENGTH)
	}
	print out line
}
END {
	if (length(unknown)) {
		for (n in unknown)
			printf "mihomo-config: 未定义的占位符: %s\n", n > "/dev/stderr"
		exit 1
	}
}
' "$src" > "$new"

	mv -f "$new" "$dst"
	chmod 600 "$dst" 2>/dev/null || true
	trap - EXIT INT TERM

	printf '已渲染 %s（%s 行，%s 字节）\n' \
		"$dst" "$(wc -l < "$dst" | tr -d ' ')" "$(wc -c < "$dst" | tr -d ' ')"
}

# ---------------------------------------------------------------------------
# verify
# ---------------------------------------------------------------------------
FAIL=0
ok()  { printf '  [ ok ] %s\n' "$*"; }
bad() { printf '  [FAIL] %s\n' "$*"; FAIL=1; }

# 1. 占位符：渲染器把未知占位符替换成 @@NAME@@，这里兜底检查两种形态。
check_placeholders() {
	if grep -q '@@[A-Za-z_][A-Za-z0-9_]*@@' "$cfg" 2>/dev/null ||
	   grep -q '\${[A-Za-z_][A-Za-z0-9_]*}' "$cfg" 2>/dev/null; then
		bad "存在未替换的占位符，说明渲染不完整"
	else
		ok "无残留占位符"
	fi
}

# 2. 语法：用本机内核二进制，数据目录取配置文件所在目录
#    （provider 的 path 是相对数据目录的，-d 传错会误报找不到缓存文件）。
check_syntax() {
	tlog="/tmp/mihomo-verify.$$.log"
	bin=$(mihomo_bin) || bin=
	# 用 `|| rc=$?` 形式，避免 set -e 在校验失败时直接退出脚本。
	rc=0
	mihomo_test_config "$cfg" "$tlog" || rc=$?
	if [ "$rc" = "0" ]; then
		ver=$("$bin" -v 2>/dev/null | head -1)
		ok "${ver:-mihomo} 语法校验通过"
	elif [ "$rc" = "2" ] || [ -z "$bin" ]; then
		bad "找不到 mihomo 二进制，跳过语法校验"
	else
		bad "mihomo -t 未通过："
		sed 's/^/        /' "$tlog" | tail -8
	fi
	rm -f "$tlog"
}

# 3. secret：非空即可，绝不打印内容（长度都不打印，避免侧信道）。
check_secret() {
	sec=$(mihomo_secret "$cfg") || sec=
	if [ -z "$sec" ]; then
		bad "secret 为空（面板/API 会裸奔，refresh / reload 也无法鉴权）"
	else
		ok "secret 已设置（不打印内容）"
	fi
}

# 4. provider：逐个检查，全部只认 type: http（内核自己定时拉取）。
#    type: file 意味着订阅靠外部脚本更新，和统一方案不符。
check_provider() {
	prov=$(awk '/^proxy-providers:/ { p = 1; next } /^proxy-groups:/ { p = 0 } p' "$cfg")
	names=$(printf '%s\n' "$prov" | awk '/^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { sub(/^  /, ""); sub(/:.*/, ""); print }')
	if [ -z "$names" ]; then
		bad "没解析到 provider"
		return 0
	fi
	for n in $names; do
		block=$(printf '%s\n' "$prov" | awk -v n="$n" '
			$0 == "  " n ":" { f = 1; next }
			f && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { exit }
			f { print }
		')
		ptype=$(printf '%s\n' "$block" | awk '/^    type:/ { print $2; exit }')
		purl=$(printf '%s\n' "$block" | awk '/^    url:/ { print $2; exit }' | tr -d '"')
		pint=$(printf '%s\n' "$block" | awk '/^    interval:/ { print $2; exit }')

		case "$ptype" in
			http)	ok "[$n] provider 为 type: http（内核定时拉取）" ;;
			file)	bad "[$n] provider 是 type: file：不会自动更新，需外部脚本" ;;
			'')	bad "[$n] 没解析到 provider 的 type" ;;
			*)	bad "[$n] provider type 未知: $ptype" ;;
		esac

		case "$purl" in
			http://*|https://*) ok "[$n] provider url 已填写（不打印内容）" ;;
			*) bad "[$n] provider url 为空或不是 http(s)" ;;
		esac

		case "$pint" in
			''|*[!0-9]*) bad "[$n] provider interval 不是整数秒: ${pint:-<空>}" ;;
			*)
				if [ "$pint" -gt 0 ]; then
					ok "[$n] provider interval = ${pint}s"
				else
					bad "[$n] provider interval 为 0（等于不自动更新）"
				fi
				;;
		esac
	done
}

# 5. 结构：分组和规则都在才算完整；规则少于 1000 条基本是解析/拆分出错。
check_structure() {
	groups=$(awk '/^proxy-groups:/ { p = 1; next }
	              /^rules:/ { p = 0 }
	              p && /^  - name:/ { n++ }
	              END { print n + 0 }' "$cfg")
	rules=$(awk '/^rules:/ { p = 1; next }
	             p && /^  - / { n++ }
	             END { print n + 0 }' "$cfg")

	[ "$groups" -ge 1 ] && ok "分组 $groups 个" ||
		bad "没有解析到分组"
	[ "$rules" -ge 1000 ] && ok "规则 $rules 条" ||
		bad "规则只有 $rules 条，疑似规则块丢失"
}

# 6. 端口：mixed-port 必须与平台变量一致，否则客户端连错入口。
check_mixed_port() {
	mp=$(awk '/^mixed-port:/ { print $2; exit }' "$cfg")
	if [ -n "$mp" ] && [ "$mp" = "$GLOBAL_PORT" ]; then
		ok "mixed-port = ${mp}（与 GLOBAL_PORT 一致）"
	else
		bad "mixed-port 缺失或与 GLOBAL_PORT($GLOBAL_PORT) 不一致: ${mp:-<空>}"
	fi
}

do_verify() {
	[ -r "$cfg" ] || mihomo_die "读不到配置: $cfg"

	printf '校验 %s\n' "$cfg"
	check_placeholders
	check_syntax
	check_secret
	check_provider
	check_structure
	check_mixed_port

	printf '\n'
	if [ "$FAIL" != "0" ]; then
		printf '校验未通过\n' >&2
		exit 1
	fi
	printf '校验通过\n'
}

case "$cmd" in
	render) do_render ;;
	verify) do_verify ;;
esac
