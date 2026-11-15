#!/bin/sh
# ===========================================================================
# /etc/storage 维护：编辑脚本 + 写 flash（原 mihomo-edit.sh + mihomo-save.sh）
# ===========================================================================
# /etc/storage 在 tmpfs 上，不执行 mtd_storage.sh save 的话重启就丢。
#
#   save        语法检查一批文件，全部通过才写 flash
#   edit <文件> 编辑 /etc/storage 下的文件，退出后语法检查，
#               失败自动回滚，通过则询问是否写 flash
#
# 用法：
#   mihomo-flash.sh save
#   mihomo-flash.sh edit /etc/storage/mihomo-fw.sh
#
# 两个子命令原先各占一个文件，共用同一套平台层；合并后
#   mihomo-save.sh        →  mihomo-flash.sh save
#   mihomo-edit.sh <文件> →  mihomo-flash.sh edit <文件>
#
# 写 flash 前先 sh -n，避免把语法错误的脚本固化下来（下次开机直接失效）。
# ===========================================================================
here=$(dirname "$0")
. "$here/mihomo-env.sh"

usage() {
	printf '用法:\n' >&2
	printf '  %s save\n' "$0" >&2
	printf '  %s edit <文件>\n' "$0" >&2
}

cmd=${1:-}
case "$cmd" in
	edit|save) ;;
	*)
		usage
		exit 1
		;;
esac
shift

# ---------------------------------------------------------------------------
# save：语法检查 + 写 flash
# ---------------------------------------------------------------------------
do_save() {
	ERR=/tmp/mihomo-save.err
	bad=0

	for f in /etc/storage/mihomo-*.sh \
	         /etc/storage/mihomo.conf \
	         /etc/storage/mihomo.local.conf \
	         /etc/storage/started_script.sh \
	         /etc/storage/post_iptables_script.sh; do
		[ -f "$f" ] || continue
		if ! sh -n "$f" 2>"$ERR"; then
			printf '语法错误: %s\n' "$f"
			sed 's/^/  /' "$ERR"
			bad=1
		fi
	done
	rm -f "$ERR"

	if [ "$bad" != "0" ]; then
		printf '存在语法错误，未写入 flash\n'
		exit 1
	fi

	printf '语法检查通过，写入 flash...\n'
	if padavan_save_flash; then
		printf '已保存，重启后生效\n'
		exit 0
	fi

	printf '保存失败，改动只在内存\n'
	exit 1
}

# ---------------------------------------------------------------------------
# edit：安全编辑单个文件
# ---------------------------------------------------------------------------
# 收尾（trap 调用）：语法检查 → 失败自动回滚 → 通过则询问是否写 flash。
finish_edit() {
	[ -n "${edit_f:-}" ] || return 0
	if ! sh -n "$edit_f" 2>"$edit_err"; then
		printf '\n!! 语法错误，已回滚（flash 未改动）\n'
		sed 's/^/   /' "$edit_err"
		cp -f "$edit_bak" "$edit_f"
	else
		printf '\n写入 flash（重启后仍生效）? [y/N] '
		read -r ans
		case "$ans" in
			y|Y)
				if padavan_save_flash; then
					printf '已保存\n'
				else
					printf '保存失败，改动只在内存\n'
				fi
				;;
			*)
				printf '未保存：改动只在内存，重启会丢\n'
				;;
		esac
	fi
	rm -f "$edit_bak" "$edit_err"
}

do_edit() {
	edit_f=$1
	[ -n "$edit_f" ] || { usage; exit 1; }
	case "$edit_f" in
		/etc/storage/*) ;;
		*) printf '只处理 /etc/storage 下的文件\n'; exit 1 ;;
	esac
	[ -f "$edit_f" ] || { printf '文件不存在: %s\n' "$edit_f"; exit 1; }

	edit_bak="/tmp/edit.$$.bak"
	edit_err="/tmp/edit.$$.err"
	cp -f "$edit_f" "$edit_bak"

	trap finish_edit EXIT INT TERM

	"${EDITOR:-vi}" "$edit_f"
}

case "$cmd" in
	save) do_save ;;
	edit)
		[ "$#" -ge 1 ] || { usage; exit 1; }
		do_edit "$1"
		;;
esac
