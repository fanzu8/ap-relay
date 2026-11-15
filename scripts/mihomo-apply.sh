#!/bin/sh
# ===========================================================================
# 编排层：把新版本安全地换上线（配置 / 内核）
# ===========================================================================
# 配置和内核共用同一条管线：校验 → 备份/保留回滚点 → 替换 → 重启 →
# 等端口；任何一步失败都回滚，绝不把「半生效」的状态留在线上。
#
# 用法：
#   mihomo-apply.sh [--dry-run] [模板] [平台配置] [私有配置]  # 换配置
#   mihomo-apply.sh kernel [--dry-run] <新二进制>             # 换内核
#   mihomo-apply.sh rollback                                  # 内核回滚
#
#   --dry-run  只校验不替换，不动线上任何文件、不重启
#
# 换配置（默认）：渲染 → verify → 备份 .bak.<时间戳> → 替换 → 重启 → 等端口。
#   渲染、校验由 mihomo-config.sh 的 render / verify 子命令负责。
#
# 换内核（kernel）：旧版留为 <bin>.prev，验证失败自动换回。
#   ★ 下载 / 解压 / upx 一律在电脑上做，本脚本不掺和（设备端没有
#     upx，路由器 wget 走 GitHub 也不可靠）：
#     手机  : mihomo-linux-arm64-vX.Y.Z.gz → gzip -d → scp
#     路由器: mihomo-linux-mipsle-softfloat-vX.Y.Z.gz → gzip -d →
#             upx --best → scp。未压缩内核约 55MB，RWFS 剩余空间
#             装不下，upx 后约 10MB 才放得进去。
#     softfloat 不是可选项：MT7621 的 1004Kc 无 FPU，hardfloat 直接
#     Illegal instruction —— 闸门 1 会挡住，但别指望它兜底。
#   三道闸门（任何一道不过都不碰线上二进制）：
#     1. 新文件 -v 能跑 —— 架构 / float 变体选错当场暴露
#     2. 新二进制用线上 config.gen.yaml 过 -t —— 跨版本兼容性实测
#     3. 目标目录剩余空间装得下 —— 防止未压缩内核写爆 RWFS
#
# rollback：回到 .prev（观察期发现新内核有问题时用），配合 kernel 子命令。
# ===========================================================================
set -eu

here=$(dirname "$0")

usage() {
	printf '用法:\n' >&2
	printf '  %s [--dry-run] [模板] [平台配置] [私有配置]  # 换配置\n' "$0" >&2
	printf '  %s kernel [--dry-run] <新二进制>             # 换内核\n' "$0" >&2
	printf '  %s rollback                                  # 内核回滚\n' "$0" >&2
}

# ---- 0. 模式与参数 ---------------------------------------------------------
mode=config
case "${1:-}" in
	kernel)   mode=kernel;   shift ;;
	rollback) mode=rollback; shift ;;
	*)        mode=config ;;
esac

dry=0
tmpl=
conf=
localconf=
newbin=

case "$mode" in
	config)
		# --dry-run 只在开头出现（与原先完全一致）
		if [ "${1:-}" = "--dry-run" ]; then
			dry=1
			shift
		fi
		tmpl=${1:-}
		conf=${2:-}
		localconf=${3:-}
		;;
	kernel)
		if [ "${1:-}" = "--dry-run" ]; then
			dry=1
			shift
		fi
		[ "$#" -eq 1 ] || { usage; exit 1; }
		newbin=$1
		;;
	rollback)
		[ "$#" -eq 0 ] || { usage; exit 1; }
		;;
esac

# ---- 1. 配置层 + 能力层 ---------------------------------------------------
# 先载入变量和函数，后面才能用 mihomo_die / mihomo_conf_file。
MIHOMO_PLATFORM_CONF=$conf
MIHOMO_LOCAL_CONF=$localconf
. "$here/mihomo-vars.sh"
. "$here/mihomo-lib.sh"

# ---------------------------------------------------------------------------
# kernel / rollback 的实现（配置流程在下面，两种模式共用这一套管线）
# ---------------------------------------------------------------------------
# root 检测不依赖 id 命令（Padavan busybox 没有）：root 总能写 /。
# kernel 模式的 -t 闸门要读 600 权限的线上配置，所以先检查。
kernel_need_root() {
	[ -w / ] || mihomo_die "需要 root：手机加 sudo；Padavan 的 admin 即 root"
}

do_kernel_rollback() {
	kernel_need_root
	kbin=$(mihomo_bin) || kbin=
	[ -n "$kbin" ] || mihomo_die "找不到 mihomo 二进制"
	prev="$kbin.prev"
	[ -f "$prev" ] || mihomo_die "没有可回滚的版本（$prev 不存在）"

	mv -f "$prev" "$kbin" ||
		mihomo_die "回滚失败：请人工检查 $kbin 与 $prev"
	printf '重启 mihomo...\n'
	if ! mihomo_restart; then
		mihomo_die "回滚后重启失败，请人工检查 $kbin"
	fi
	# shellcheck disable=SC2086
	mihomo_wait_ports $(mihomo_expected_ports) ||
		mihomo_die "回滚后端口未就绪，请人工检查"
	printf '已回滚到 %s\n' "$(mihomo_bin_version "$kbin")"
}

do_kernel_upgrade() {
	kernel_need_root
	[ -f "$newbin" ] || mihomo_die "读不到新二进制: $newbin"
	[ -s "$newbin" ] || mihomo_die "新二进制是空文件: $newbin"

	kbin=$(mihomo_bin) || kbin=
	[ -n "$kbin" ] || mihomo_die "找不到 mihomo 二进制"
	kcfg=$(mihomo_conf_file) || kcfg=
	[ -n "$kcfg" ] || mihomo_die "找不到 mihomo 配置（config.gen.yaml）"

	cur_ver=$(mihomo_bin_version "$kbin")
	[ -n "$cur_ver" ] || mihomo_die "当前二进制无法运行？($kbin -v 无输出)"

	# 工作副本：复制到 /tmp 加执行位，不动调用方给的文件。
	work="/tmp/mihomo-apply.$$.new"
	tlog="/tmp/mihomo-apply.$$.test.log"
	trap 'rm -f "$work" "$tlog"' EXIT INT TERM
	cp "$newbin" "$work" ||
		mihomo_die "复制到 /tmp 失败（临时空间不够？）"
	chmod 755 "$work"

	# ---- 闸门 1：-v 能跑（架构 / float 变体选错当场暴露） ----
	new_ver=$(mihomo_bin_version "$work")
	[ -n "$new_ver" ] || mihomo_die \
		"新二进制无法运行（-v 无输出）：架构或 float 变体选错了？"

	if [ "$new_ver" = "$cur_ver" ]; then
		printf '当前已是 %s，无需升级\n' "$cur_ver"
		return 0
	fi
	printf '内核: %s → %s\n' "$cur_ver" "$new_ver"

	# ---- 闸门 2：用线上 config.gen.yaml 过 -t（跨版本兼容实测） ----
	if ! "$work" -t -d "$(dirname "$kcfg")" -f "$kcfg" > "$tlog" 2>&1; then
		printf '新内核解析线上配置失败，未替换：\n' >&2
		tail -5 "$tlog" | sed 's/^/  /' >&2
		return 1
	fi

	# ---- 闸门 3：目标目录剩余空间（防止未压缩内核写爆 RWFS） ----
	bindir=$(dirname "$kbin")
	new_kb=$(( $(wc -c < "$work" | tr -d ' ') / 1024 + 1 ))
	free_kb=$(df -k "$bindir" 2>/dev/null | awk 'NR==2 {print $4}')
	case "$free_kb" in
		''|*[!0-9]*) free_kb=0 ;;
	esac
	if [ "$free_kb" -gt 0 ] && [ "$new_kb" -gt "$free_kb" ]; then
		mihomo_die \
			"目标目录只剩 ${free_kb}KB，装不下新内核（约 ${new_kb}KB）；未压缩 mipsle 约 55MB，请在电脑上 upx 后再传（见 README 升级内核一节）"
	fi

	if [ "$dry" = 1 ]; then
		printf '三道闸门全部通过（-v / -t / 空间）。dry-run：未替换任何文件\n'
		return 0
	fi

	# ---- 替换：旧版留为 .prev（同目录 mv，原子） ----
	prev="$kbin.prev"
	mv -f "$kbin" "$prev" ||
		mihomo_die "旧版挪到 .prev 失败，中止（线上未受影响）"
	if ! cp "$work" "$kbin"; then
		mv -f "$prev" "$kbin"
		mihomo_die "复制新内核失败（空间？），已还原旧版"
	fi
	chmod 755 "$kbin"

	# ---- 重启 + 等端口；起不来自动回滚 ----
	# 注意用 if 嵌套而不是 && 链：set -e 下 && 链失败会直接退出，
	# 抢在自动回滚之前把脚本掐断。
	printf '重启 mihomo...\n'
	want=$(mihomo_expected_ports)
	ok=0
	if mihomo_restart; then
		if mihomo_wait_ports $want; then
			ok=1
		fi
	fi

	if [ "$ok" != 1 ]; then
		printf '新内核未通过启动验证，自动回滚到 %s...\n' "$cur_ver" >&2
		mv -f "$prev" "$kbin" ||
			mihomo_die "回滚失败：请人工检查 $kbin 与 $prev"
		if mihomo_restart; then
			if mihomo_wait_ports $want; then
				mihomo_die "已自动回滚到 $cur_ver（新内核起不来）"
			fi
		fi
		mihomo_die "回滚后仍未就绪，请人工检查：$kbin"
	fi

	printf '升级完成：%s → %s\n' "$cur_ver" "$(mihomo_bin_version "$kbin")"
	printf '回滚点: %s\n' "$prev"
	printf '  观察 %s 稳定后可删：rm %s\n' "$new_ver" "$prev"
	printf '  期间想回退        ：sudo %s rollback\n' "$0"
}

# ---- 2. 子命令分派：kernel / rollback 到此为止 ----------------------------
case "$mode" in
	rollback)
		do_kernel_rollback
		exit 0
		;;
	kernel)
		do_kernel_upgrade
		exit 0
		;;
esac

# ===========================================================================
# 默认模式：换配置（与原先完全一致）
# ===========================================================================

# ---- 3. 定位模板 ----------------------------------------------------------
# 顺序覆盖两台设备的安装位置；最后两个是仓库内直接运行的场景。
if [ -z "$tmpl" ]; then
	for t in /usr/local/share/ap-relay/mihomo.config.yaml \
	         /etc/storage/mihomo.config.yaml \
	         /media/mtd_rwfs/mihomo/mihomo.config.yaml.tpl \
	         "$here/../templates/mihomo.config.yaml" \
	         "$here/mihomo.config.yaml"; do
		[ -r "$t" ] && { tmpl=$t; break; }
	done
fi
[ -n "$tmpl" ] && [ -r "$tmpl" ] || mihomo_die \
	"找不到模板：显式传一个，或放到 /usr/local/share/ap-relay/mihomo.config.yaml"

cfg=$(mihomo_conf_file) || cfg=
[ -n "$cfg" ] || mihomo_die "找不到 mihomo 配置（/etc/mihomo/config.gen.yaml 或持久分区里的同名文件）"

new="$cfg.new"
rm -f "$new"

printf '模板 : %s\n' "$tmpl"
printf '输出 : %s\n\n' "$cfg"

# ---- 4. 渲染 + 校验（纯转换层，失败不影响线上） ---------------------------
"$here/mihomo-config.sh" render "$tmpl" "$new" "$conf" "$localconf"
"$here/mihomo-config.sh" verify "$new" "$conf" "$localconf"
printf '\n'

# ---- 5. 差异概览 ----------------------------------------------------------
show_diff() {
	printf '与当前配置对比：\n'
	if have diff; then
		changed=$(diff -u "$cfg" "$new" 2>/dev/null |
			grep -c '^[+-][^+-]' || true)
		changed=${changed:-0}
		printf '  变更行数: %s\n' "$changed"
		if [ "$changed" -gt 0 ]; then
			diff -u "$cfg" "$new" 2>/dev/null |
				sed -n '1,60p' | sed 's/^/  /'
			[ "$changed" -gt 30 ] && printf '  ...（只显示前 60 行）\n'
		fi
	else
		printf '  当前 %s 字节 → 新 %s 字节\n' \
			"$(wc -c < "$cfg" | tr -d ' ')" \
			"$(wc -c < "$new" | tr -d ' ')"
		printf '  （本机没有 diff，看不出具体差异；可先在别的机器上 --dry-run）\n'
	fi
	printf '\n'
}
show_diff

if [ "$dry" = "1" ]; then
	printf 'dry-run：未改动线上配置。渲染结果在 %s\n' "$new"
	exit 0
fi

# ---- 6. 备份并替换 --------------------------------------------------------
bak="$cfg.bak.$(date +%Y%m%d-%H%M%S)"
cp -a "$cfg" "$bak"
printf '已备份: %s\n' "$bak"

mv -f "$new" "$cfg"
chmod 600 "$cfg" 2>/dev/null || true
printf '已替换: %s\n' "$cfg"

# ---- 7. 重启并等端口；失败回滚 --------------------------------------------
# 回滚 = 恢复备份 + 再重启一次。两处都失败时保留现场，让人能 SSH 进去查。
rollback() {
	printf '回滚到备份...\n' >&2
	cp -a "$bak" "$cfg"
	mihomo_restart || printf '回滚后重启失败，请手动检查\n' >&2
}

printf '重启 mihomo...\n'
if ! mihomo_restart; then
	printf '重启失败\n' >&2
	rollback
	exit 1
fi

want=$(mihomo_expected_ports)
if ! mihomo_wait_ports $want; then
	printf '端口没起来，配置未生效\n' >&2
	rollback
	exit 1
fi

printf '\n'
if have systemctl &&
   systemctl list-unit-files 2>/dev/null | grep -q '^ap-mihomo\.service'; then
	printf '服务: %s\n' "$(systemctl is-active ap-mihomo 2>/dev/null)"
fi
printf '端口: %s\n' "$(printf '%s\n' $want | sed 's/^/:/' | tr '\n' ' ')"
printf '完成。回滚命令：\n'
printf '  sudo cp -a %s %s\n' "$bak" "$cfg"
printf '  sudo systemctl restart ap-mihomo    # Padavan: /etc/storage/mihomo-start.sh\n'
