#!/bin/sh

# Turn the current OpenWrt overlay into a repeatable firstboot baseline.
#
# The immutable /rom cannot be changed on a running device.  This script
# therefore stores a snapshot next to overlay/upper and installs a firstboot
# wrapper.  The wrapper runs the ROM firstboot without rebooting, restores the
# saved upperdir, marks the overlay ready, and only then performs a requested
# reboot.

set -u
umask 077

PROGRAM="firstboot-baseline"
INSTALL_PATH="/usr/sbin/$PROGRAM"
FIRSTBOOT_PATH="/sbin/firstboot"
ROM_FIRSTBOOT="/rom/sbin/firstboot"
ARCHIVE_NAME="overlay-upper.tar.gz"
CHECKSUM_NAME="$ARCHIVE_NAME.checksum"
METADATA_NAME="metadata"

UPPER_DIR=""
WORK_DIR=""
OVERLAY_DIR=""
STATE_DIR=""
TMP_DIR=""
NEW_ARCHIVE=""
NEW_CHECKSUM=""
NEW_METADATA=""
KEEP_TMP=0
INSTALL_PENDING=0
WAS_MANAGED=0
OLD_FIRSTBOOT=""

log() {
	printf '%s\n' "[$PROGRAM] $*"
}

warn() {
	printf '%s\n' "[$PROGRAM] WARNING: $*" >&2
}

die() {
	printf '%s\n' "[$PROGRAM] ERROR: $*" >&2
	exit 1
}

bb() {
	if [ -x /rom/bin/busybox ]; then
		/rom/bin/busybox "$@"
	else
		command "$@"
	fi
}

cleanup() {
	status=$?

	if [ -n "$NEW_ARCHIVE" ]; then
		bb rm -f "$NEW_ARCHIVE" "$NEW_CHECKSUM" "$NEW_METADATA" 2>/dev/null || true
	fi

	if [ "$INSTALL_PENDING" -eq 1 ] && [ "$WAS_MANAGED" -eq 0 ]; then
		warn "基线创建失败，正在恢复原 firstboot。"
		bb rm -f "$FIRSTBOOT_PATH" 2>/dev/null || true
		if [ -n "$OLD_FIRSTBOOT" ] && [ -e "$OLD_FIRSTBOOT" ]; then
			bb cp -a "$OLD_FIRSTBOOT" "$FIRSTBOOT_PATH" 2>/dev/null || true
		else
			bb ln -s "$ROM_FIRSTBOOT" "$FIRSTBOOT_PATH" 2>/dev/null || true
		fi
		bb rm -f "$INSTALL_PATH" 2>/dev/null || true
	fi

	if [ "$KEEP_TMP" -eq 0 ] && [ -n "$TMP_DIR" ]; then
		case "$TMP_DIR" in
			/tmp/firstboot-baseline.*) bb rm -rf "$TMP_DIR" 2>/dev/null || true ;;
		esac
	fi

	exit "$status"
}

trap cleanup 0
trap 'exit 1' HUP INT TERM

require_root() {
	[ "$(id -u)" -eq 0 ] || die "必须以 root 身份运行。"
}

make_tmp_dir() {
	[ -z "$TMP_DIR" ] || return 0

	TMP_DIR="$(bb mktemp -d /tmp/firstboot-baseline.XXXXXX 2>/dev/null || true)"
	if [ -z "$TMP_DIR" ]; then
		TMP_DIR="/tmp/firstboot-baseline.$$"
		(umask 077 && bb mkdir "$TMP_DIR") || die "无法创建临时目录。"
	fi
}

load_overlay_layout() {
	root_line="$(bb awk '$2 == "/" && $3 == "overlay" { print; exit }' /proc/mounts)"
	[ -n "$root_line" ] || die "根文件系统不是 overlay；此脚本仅支持使用只读 /rom + 可写 overlay 的 OpenWrt。"

	mount_options="$(printf '%s\n' "$root_line" | bb awk '{ print $4 }')"
	UPPER_DIR="$(printf '%s\n' "$mount_options" | bb tr ',' '\n' | bb sed -n 's/^upperdir=//p' | bb sed -n '1p')"
	WORK_DIR="$(printf '%s\n' "$mount_options" | bb tr ',' '\n' | bb sed -n 's/^workdir=//p' | bb sed -n '1p')"

	[ -n "$UPPER_DIR" ] || die "无法从 /proc/mounts 识别 overlay upperdir。"
	[ -n "$WORK_DIR" ] || die "无法从 /proc/mounts 识别 overlay workdir。"

	case "$UPPER_DIR" in
		/*) ;;
		*) die "upperdir 不是绝对路径：$UPPER_DIR" ;;
	esac
	case "$WORK_DIR" in
		/*) ;;
		*) die "workdir 不是绝对路径：$WORK_DIR" ;;
	esac

	OVERLAY_DIR="${UPPER_DIR%/*}"
	[ -n "$OVERLAY_DIR" ] && [ "$OVERLAY_DIR" != "/" ] || die "拒绝使用不安全的 overlay 路径。"
	[ "${WORK_DIR%/*}" = "$OVERLAY_DIR" ] || die "upperdir 与 workdir 不在同一 overlay 目录。"
	case "$OVERLAY_DIR" in
		/tmp|/tmp/*) die "当前使用的是 RAM 临时 overlay（$OVERLAY_DIR）；请等待持久 overlay 挂载后再安装。" ;;
	esac

	STATE_DIR="$OVERLAY_DIR/.firstboot-baseline"
	case "$STATE_DIR" in
		/*/.firstboot-baseline) ;;
		*) die "拒绝使用不安全的基线路径：$STATE_DIR" ;;
	esac
}

checksum_create() {
	file=$1
	output=$2

	if sum_line="$(bb sha256sum "$file" 2>/dev/null)"; then
		sum_value="${sum_line%% *}"
		printf 'sha256 %s\n' "$sum_value" > "$output" || return 1
		return 0
	fi

	if sum_line="$(bb cksum "$file" 2>/dev/null)"; then
		set -- $sum_line
		printf 'cksum %s %s\n' "$1" "$2" > "$output" || return 1
		return 0
	fi

	return 1
}

checksum_verify() {
	file=$1
	checksum_file=$2

	[ -s "$file" ] || return 1
	[ -s "$checksum_file" ] || return 1

	set -- $(bb sed -n '1p' "$checksum_file")
	algorithm=${1:-}

	case "$algorithm" in
		sha256)
			[ "$#" -eq 2 ] || return 1
			expected=$2
			actual_line="$(bb sha256sum "$file" 2>/dev/null)" || return 1
			actual="${actual_line%% *}"
			[ "$actual" = "$expected" ]
			;;
		cksum)
			[ "$#" -eq 3 ] || return 1
			expected_crc=$2
			expected_size=$3
			actual_line="$(bb cksum "$file" 2>/dev/null)" || return 1
			set -- $actual_line
			[ "$1" = "$expected_crc" ] && [ "$2" = "$expected_size" ]
			;;
		*)
			return 1
			;;
	esac
}

archive_verify() {
	archive=$1
	checksum=$2

	checksum_verify "$archive" "$checksum" || return 1
	bb tar -tzf "$archive" >/dev/null 2>&1 || return 1
}

is_managed() {
	[ -L "$FIRSTBOOT_PATH" ] || return 1
	[ "$(bb readlink "$FIRSTBOOT_PATH" 2>/dev/null || true)" = "$INSTALL_PATH" ]
}

install_manager() {
	source_path=$0

	if [ "$source_path" != "$INSTALL_PATH" ]; then
		[ -f "$source_path" ] || die "无法读取脚本自身；请先把脚本保存为文件，再执行它。"
		bb mkdir -p "${INSTALL_PATH%/*}" || die "无法创建 ${INSTALL_PATH%/*}。"
		staged_manager="$INSTALL_PATH.new.$$"
		bb cp "$source_path" "$staged_manager" || die "无法安装管理脚本。"
		bb chmod 0755 "$staged_manager" || die "无法设置管理脚本权限。"
		bb mv -f "$staged_manager" "$INSTALL_PATH" || die "无法启用管理脚本。"
	fi

	bb chmod 0755 "$INSTALL_PATH" || die "无法设置 $INSTALL_PATH 权限。"
	bb rm -f "$FIRSTBOOT_PATH" || die "无法替换 $FIRSTBOOT_PATH。"
	bb ln -s "$INSTALL_PATH" "$FIRSTBOOT_PATH" || die "无法安装 firstboot 包装器。"
}

write_metadata() {
	output=$1
	created_at="$(bb date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || bb date)"
	release="unknown"
	if [ -r /etc/openwrt_release ]; then
		release="$(bb sed -n "s/^DISTRIB_DESCRIPTION=['\"]\(.*\)['\"]$/\1/p" /etc/openwrt_release | bb sed -n '1p')"
		[ -n "$release" ] || release="unknown"
	fi
	archive_bytes="$(bb wc -c < "$NEW_ARCHIVE" | bb tr -d ' ')"

	{
		printf 'created_at=%s\n' "$created_at"
		printf 'release=%s\n' "$release"
		printf 'upperdir=%s\n' "$UPPER_DIR"
		printf 'archive_bytes=%s\n' "$archive_bytes"
	} > "$output"
}

snapshot_current_overlay() {
	bb mkdir -p "$STATE_DIR" || die "无法创建基线目录 $STATE_DIR。"
	bb chmod 0700 "$STATE_DIR" || die "无法保护基线目录权限。"

	NEW_ARCHIVE="$STATE_DIR/$ARCHIVE_NAME.new.$$"
	NEW_CHECKSUM="$STATE_DIR/$CHECKSUM_NAME.new.$$"
	NEW_METADATA="$STATE_DIR/$METADATA_NAME.new.$$"

	log "正在同步并压缩当前 overlay；请勿在此期间安装软件或修改配置……"
	bb sync
	bb tar -czf "$NEW_ARCHIVE" -C "$UPPER_DIR" . || die "创建 overlay 快照失败；请检查可用空间。"
	bb chmod 0600 "$NEW_ARCHIVE" || die "无法设置快照权限。"
	checksum_create "$NEW_ARCHIVE" "$NEW_CHECKSUM" || die "无法生成快照校验值。"
	archive_verify "$NEW_ARCHIVE" "$NEW_CHECKSUM" || die "新快照校验失败。"
	write_metadata "$NEW_METADATA" || die "无法写入快照元数据。"

	bb mv -f "$NEW_ARCHIVE" "$STATE_DIR/$ARCHIVE_NAME" || die "无法启用新快照。"
	NEW_ARCHIVE=""
	bb mv -f "$NEW_CHECKSUM" "$STATE_DIR/$CHECKSUM_NAME" || die "无法启用新校验值。"
	NEW_CHECKSUM=""
	bb mv -f "$NEW_METADATA" "$STATE_DIR/$METADATA_NAME" || die "无法启用新元数据。"
	NEW_METADATA=""
	bb chmod 0600 "$STATE_DIR/$ARCHIVE_NAME" "$STATE_DIR/$CHECKSUM_NAME" "$STATE_DIR/$METADATA_NAME" 2>/dev/null || true
	bb sync
}

save_old_firstboot() {
	make_tmp_dir
	OLD_FIRSTBOOT="$TMP_DIR/original-firstboot"
	if [ -e "$FIRSTBOOT_PATH" ] || [ -L "$FIRSTBOOT_PATH" ]; then
		bb cp -a "$FIRSTBOOT_PATH" "$OLD_FIRSTBOOT" || die "无法暂存原 firstboot。"
	else
		OLD_FIRSTBOOT=""
	fi
}

do_install_or_update() {
	require_root
	load_overlay_layout
	[ -x "$ROM_FIRSTBOOT" ] || die "找不到可执行的原生 $ROM_FIRSTBOOT。"
	[ -d "$UPPER_DIR" ] || die "overlay upperdir 不存在：$UPPER_DIR"

	if is_managed; then
		WAS_MANAGED=1
		log "检测到已有基线，将用当前状态更新它。"
	else
		WAS_MANAGED=0
		save_old_firstboot
		INSTALL_PENDING=1
	fi

	install_manager
	snapshot_current_overlay
	INSTALL_PENDING=0

	log "基线已固化。以后执行 firstboot 会恢复到此刻的系统、软件与配置状态。"
	log "建议验证：$INSTALL_PATH status"
	log "恢复并重启：firstboot -y -r"
}

parse_firstboot_options() {
	OPT_YES=0
	OPT_KEEP=0
	OPT_REBOOT=0

	for option in "$@"; do
		case "$option" in
			--)
				;;
			-*)
				letters="${option#-}"
				unknown="$(printf '%s' "$letters" | bb tr -d 'yrk')"
				[ -z "$unknown" ] || die "不支持的 firstboot 参数：$option"
				case "$letters" in *y*) OPT_YES=1 ;; esac
				case "$letters" in *k*) OPT_KEEP=1 ;; esac
				case "$letters" in *r*) OPT_REBOOT=1 ;; esac
				;;
			*)
				die "不支持的 firstboot 参数：$option"
				;;
		esac
	done
}

run_rom_firstboot_without_reboot() {
	if [ "$OPT_YES" -eq 1 ] && [ "$OPT_KEEP" -eq 1 ]; then
		"$ROM_FIRSTBOOT" -y -k
	elif [ "$OPT_YES" -eq 1 ]; then
		"$ROM_FIRSTBOOT" -y
	elif [ "$OPT_KEEP" -eq 1 ]; then
		"$ROM_FIRSTBOOT" -k
	else
		"$ROM_FIRSTBOOT"
	fi
}

restore_after_firstboot() {
	require_root
	load_overlay_layout
	[ -x "$ROM_FIRSTBOOT" ] || die "找不到可执行的原生 $ROM_FIRSTBOOT。"
	parse_firstboot_options "$@"

	archive="$STATE_DIR/$ARCHIVE_NAME"
	checksum="$STATE_DIR/$CHECKSUM_NAME"
	[ -s "$archive" ] || die "基线快照不存在；为防止数据丢失，已拒绝执行 firstboot。"
	[ -s "$checksum" ] || die "基线校验文件不存在；为防止数据丢失，已拒绝执行 firstboot。"
	archive_verify "$archive" "$checksum" || die "基线快照损坏；为防止数据丢失，已拒绝执行 firstboot。"

	make_tmp_dir
	ram_archive="$TMP_DIR/$ARCHIVE_NAME"
	ram_checksum="$TMP_DIR/$CHECKSUM_NAME"
	ram_metadata="$TMP_DIR/$METADATA_NAME"
	bb cp "$archive" "$ram_archive" || die "无法把基线复制到 RAM；未执行 firstboot。"
	bb cp "$checksum" "$ram_checksum" || die "无法把校验文件复制到 RAM；未执行 firstboot。"
	if [ -r "$STATE_DIR/$METADATA_NAME" ]; then
		bb cp "$STATE_DIR/$METADATA_NAME" "$ram_metadata" || die "无法把元数据复制到 RAM；未执行 firstboot。"
	fi
	archive_verify "$ram_archive" "$ram_checksum" || die "RAM 中的基线校验失败；未执行 firstboot。"

	log "基线已安全复制到 RAM，正在执行原生 firstboot……"
	KEEP_TMP=1
	if ! run_rom_firstboot_without_reboot; then
		die "原生 firstboot 已取消或执行失败；RAM 恢复副本保留在 $TMP_DIR。"
	fi

	# factoryreset removes upper/work and marks the backing filesystem PENDING.
	# Restore directly into the backing upperdir; the running overlay may not
	# reflect it until reboot, but the next mount will.
	bb mkdir -p "$UPPER_DIR" "$WORK_DIR" "$STATE_DIR" || {
		warn "无法重建 overlay 目录。恢复副本仍保留在 $TMP_DIR；请勿重启。"
		exit 1
	}
	bb chmod 0700 "$STATE_DIR" 2>/dev/null || true

	if ! bb tar -xzf "$ram_archive" -C "$UPPER_DIR"; then
		warn "回灌基线失败。恢复副本仍保留在 $TMP_DIR；请勿重启。"
		exit 1
	fi

	bb cp "$ram_archive" "$STATE_DIR/$ARCHIVE_NAME" || {
		warn "无法恢复可重复使用的基线文件。恢复副本仍保留在 $TMP_DIR；请勿重启。"
		exit 1
	}
	bb cp "$ram_checksum" "$STATE_DIR/$CHECKSUM_NAME" || {
		warn "无法恢复基线校验文件。恢复副本仍保留在 $TMP_DIR；请勿重启。"
		exit 1
	}
	if [ -r "$ram_metadata" ]; then
		bb cp "$ram_metadata" "$STATE_DIR/$METADATA_NAME" || true
	fi
	bb chmod 0600 "$STATE_DIR/$ARCHIVE_NAME" "$STATE_DIR/$CHECKSUM_NAME" "$STATE_DIR/$METADATA_NAME" 2>/dev/null || true

	# OpenWrt fstools uses 1=PENDING and 2=READY.  Leaving PENDING would make
	# mount_root erase the restored upperdir on the next boot.
	bb rm -f "$OVERLAY_DIR/.fs_state" || {
		warn "无法清除 overlay PENDING 状态。恢复副本仍保留在 $TMP_DIR；请勿重启。"
		exit 1
	}
	bb ln -s 2 "$OVERLAY_DIR/.fs_state" || {
		warn "无法把 overlay 标记为 READY。恢复副本仍保留在 $TMP_DIR；请勿重启。"
		exit 1
	}

	bb sync
	KEEP_TMP=0
	log "基线已回灌完成。"

	if [ "$OPT_REBOOT" -eq 1 ]; then
		log "正在重启以载入基线状态……"
		bb reboot
		exit $?
	fi

	log "当前运行中的 overlay 视图可能仍是清空状态；请现在执行 reboot。"
}

show_status() {
	require_root
	load_overlay_layout
	status_result=0

	printf 'manager: %s\n' "$INSTALL_PATH"
	printf 'firstboot: '
	if is_managed; then
		printf 'managed\n'
	else
		printf 'NOT managed\n'
		status_result=1
	fi
	printf 'upperdir: %s\n' "$UPPER_DIR"
	printf 'state_dir: %s\n' "$STATE_DIR"

	archive="$STATE_DIR/$ARCHIVE_NAME"
	checksum="$STATE_DIR/$CHECKSUM_NAME"
	if archive_verify "$archive" "$checksum"; then
		printf 'snapshot: valid\n'
		printf 'snapshot_bytes: %s\n' "$(bb wc -c < "$archive" | bb tr -d ' ')"
	else
		printf 'snapshot: MISSING OR INVALID\n'
		status_result=1
	fi

	if [ -r "$STATE_DIR/$METADATA_NAME" ]; then
		bb sed 's/^/metadata: /' "$STATE_DIR/$METADATA_NAME"
	fi

	return "$status_result"
}

do_uninstall() {
	require_root
	load_overlay_layout

	case "$STATE_DIR" in
		/*/.firstboot-baseline) ;;
		*) die "拒绝删除不安全的路径：$STATE_DIR" ;;
	esac

	bb rm -f "$FIRSTBOOT_PATH" || die "无法移除 firstboot 包装器。"
	bb ln -s "$ROM_FIRSTBOOT" "$FIRSTBOOT_PATH" || die "无法恢复原生 firstboot 入口。"
	bb rm -rf "$STATE_DIR" || die "无法删除基线数据。"
	bb rm -f "$INSTALL_PATH" || die "无法删除管理脚本。"
	bb sync
	log "已删除基线，并恢复原生 firstboot。"
}

usage() {
	cat <<EOF
用法：
  $PROGRAM install        固化当前 overlay；已安装时等同于 update
  $PROGRAM update         用当前状态覆盖基线
  $PROGRAM status         校验并显示基线状态
  $PROGRAM restore [-ykr] 执行原生 firstboot 后恢复基线
  $PROGRAM uninstall      删除基线并恢复原生 firstboot

安装后可直接使用原命令：
  firstboot -y -r
EOF
}

invoked_as="${0##*/}"
if [ "$invoked_as" = "firstboot" ]; then
	restore_after_firstboot "$@"
	exit 0
fi

command_name=${1:-install}
if [ "$#" -gt 0 ]; then
	shift
fi
case "$command_name" in
	install|update)
		[ "$#" -eq 0 ] || die "$command_name 不接受额外参数。"
		do_install_or_update
		;;
	status)
		[ "$#" -eq 0 ] || die "status 不接受额外参数。"
		show_status
		;;
	restore)
		restore_after_firstboot "$@"
		;;
	uninstall)
		[ "$#" -eq 0 ] || die "uninstall 不接受额外参数。"
		do_uninstall
		;;
	-h|--help|help)
		usage
		;;
	*)
		usage >&2
		die "未知命令：$command_name"
		;;
esac
