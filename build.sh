#!/usr/bin/env bash
# =============================================================================
#  ImmortalWrt mt798x (Linux 6.6) —— 360T7 一键编译脚本
#
#  仓库: https://github.com/recgo/immortalwrt-mt798x-6.6
#  分支: openwrt-24.10-6.6
#  机型: 360T7 (mediatek / filogic，profile = qihoo_360t7)
#
#  本地用法:
#      sudo apt install -y build-essential clang flex bison g++ gawk gettext git \
#        gcc-multilib g++-multilib libncurses-dev libssl-dev libelf-dev python3-dev \
#        python3-pyelftools rsync swig unzip zlib1g-dev file wget zstd bc cpio ccache
#      cd immortalwrt-mt798x-6.6
#      ./build.sh
#
#  GitHub Actions 里由 .github/workflows/build-360t7.yml 调用，用法一致。
#
#  可用环境变量:
#      DEVICE=qihoo_360t7          目标机型 profile
#      BASE_DEFCONFIG=...          基底 config（默认 defconfig/mt7981-ax3000.config）
#      EXTRA_CONFIG=...            追加的 config 片段文件（默认 configs/360t7.extra）
#      EXTRA_CONFIG_TEXT="..."     追加的 config 片段文本（Actions 输入用）
#      JOBS=$(nproc)               并行度
#      OUT_DIR=$PWD/out            固件收集目录
#      SKIP_DOWNLOAD=1             跳过 make download
#      SERIAL_ON_FAIL=0            并行失败后不再用 -j1 V=s 重跑
# =============================================================================

set -euo pipefail

DEVICE="${DEVICE:-qihoo_360t7}"
BASE_DEFCONFIG="${BASE_DEFCONFIG:-defconfig/mt7981-ax3000.config}"
EXTRA_CONFIG="${EXTRA_CONFIG:-configs/360t7.extra}"
EXTRA_CONFIG_TEXT="${EXTRA_CONFIG_TEXT:-}"
JOBS="${JOBS:-$(nproc)}"
OUT_DIR="${OUT_DIR:-$PWD/out}"
SKIP_DOWNLOAD="${SKIP_DOWNLOAD:-0}"
SERIAL_ON_FAIL="${SERIAL_ON_FAIL:-1}"

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

# -----------------------------------------------------------------------------
# 0. 环境自检
# -----------------------------------------------------------------------------
check_env() {
    [ -f Makefile ] && [ -d target/linux/mediatek ] || \
        die "请在 ImmortalWrt 源码根目录执行本脚本"

    command -v make  >/dev/null 2>&1 || die "缺少 make"
    command -v gcc   >/dev/null 2>&1 || die "缺少 gcc"
    command -v git   >/dev/null 2>&1 || die "缺少 git"

    # 源码路径不能含空格/非 ASCII（OpenWrt 构建系统硬性要求）
    case "$PWD" in
        *" "*) die "源码路径不能包含空格: $PWD" ;;
    esac

    log "源码目录: $PWD"
    log "机型: $DEVICE   并行度: $JOBS"
}

# -----------------------------------------------------------------------------
# 1. feeds（必须先做，否则 make defconfig 会把 feed 里的包配置全丢掉）
# -----------------------------------------------------------------------------
update_feeds() {
    log "更新 feeds"
    ./scripts/feeds update -a
    log "安装 feeds 软链接"
    ./scripts/feeds install -a
}

# -----------------------------------------------------------------------------
# 2. 生成 .config
#
#    注意：仓库自带的 defconfig/mt7981-ax3000.config 是旧 mt7981 子目标时代的产物，
#    里面既有已废弃的 CONFIG_TARGET_mediatek_mt7981（现在子目标叫 filogic），
#    也有一批本分支已经不存在的设备名（mt7981-360-t7-108M / h3c_nx30pro / ...）。
#    直接 cp 过去编译会选不到设备，所以这里先清洗再重建设备选择，只保留全局选项
#    （MTK wifi 驱动、busybox、默认软件包等）。
# -----------------------------------------------------------------------------
prepare_config() {
    log "生成 .config（目标机型 $DEVICE）"
    [ -f "$BASE_DEFCONFIG" ] || die "找不到基配置: $BASE_DEFCONFIG"
    cp -f "$BASE_DEFCONFIG" .config

    sed -i \
        -e '/^CONFIG_TARGET_DEVICE_/d' \
        -e '/^# CONFIG_TARGET_DEVICE_/d' \
        -e '/^CONFIG_TARGET_MULTI_PROFILE/d' \
        -e '/^# CONFIG_TARGET_MULTI_PROFILE/d' \
        -e '/^CONFIG_TARGET_PER_DEVICE_ROOTFS/d' \
        -e '/^# CONFIG_TARGET_PER_DEVICE_ROOTFS/d' \
        -e '/^CONFIG_TARGET_mediatek/d' \
        -e '/^# CONFIG_TARGET_mediatek/d' \
        .config

    cat >> .config <<EOF
CONFIG_TARGET_mediatek=y
CONFIG_TARGET_mediatek_filogic=y
CONFIG_TARGET_MULTI_PROFILE=y
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_${DEVICE}=y
CONFIG_TARGET_DEVICE_PACKAGES_mediatek_filogic_DEVICE_${DEVICE}=""
EOF

    if [ -n "$EXTRA_CONFIG" ] && [ -f "$EXTRA_CONFIG" ]; then
        log "追加额外配置: $EXTRA_CONFIG"
        cat "$EXTRA_CONFIG" >> .config
    fi
    if [ -n "$EXTRA_CONFIG_TEXT" ]; then
        log "追加命令行额外配置"
        printf '%s\n' "$EXTRA_CONFIG_TEXT" >> .config
    fi

    log "展开为完整配置 (make defconfig)"
    make defconfig

    if ! grep -q "^CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_${DEVICE}=y" .config; then
        echo "本分支可用机型（profile）:" >&2
        grep -o '^define Device/[A-Za-z0-9_.-]*' target/linux/mediatek/image/filogic.mk \
            | sed 's|define Device/|  - |' >&2 || true
        die "机型 ${DEVICE} 未被识别，请检查拼写"
    fi

    log "生效的机型选择:"
    grep '^CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_.*=y' .config || true
}

# -----------------------------------------------------------------------------
# 3. 预下载源码包（失败重试；清掉 404 留下的错误页面）
# -----------------------------------------------------------------------------
download_sources() {
    if [ "$SKIP_DOWNLOAD" = "1" ]; then
        warn "SKIP_DOWNLOAD=1，跳过预下载"
        return 0
    fi
    log "预下载源码包"
    local i
    for i in 1 2 3; do
        if make download -j"$JOBS"; then
            find dl -type f -size -1024c -delete 2>/dev/null || true
            return 0
        fi
        warn "第 $i 轮下载有失败，清理残包后重试"
        find dl -type f -size -1024c -delete 2>/dev/null || true
    done
    warn "仍有源码未能下载，编译阶段会再次尝试"
}

# -----------------------------------------------------------------------------
# 4. 编译
# -----------------------------------------------------------------------------
build_image() {
    log "开始编译（首次约 40~90 分钟，取决于机器）"
    if make -j"$JOBS"; then
        return 0
    fi
    if [ "$SERIAL_ON_FAIL" = "1" ]; then
        warn "并行编译失败，改用单线程 -j1 V=s 重跑以打印完整错误"
        make -j1 V=s
    else
        die "编译失败"
    fi
}

# -----------------------------------------------------------------------------
# 5. 收集固件
# -----------------------------------------------------------------------------
collect_artifacts() {
    local dir="bin/targets/mediatek/filogic"
    [ -d "$dir" ] || die "找不到输出目录 $dir"

    log "收集固件 -> $OUT_DIR"
    rm -rf "$OUT_DIR"
    mkdir -p "$OUT_DIR"
    find "$dir" -maxdepth 1 -type f \
        \( -name "*${DEVICE}*" -o -name "sha256sums" -o -name "profiles.json" \
           -o -name "config.buildinfo" \) -print |
    while IFS= read -r f; do
        cp -f "$f" "$OUT_DIR"/
    done

    [ -n "$(ls -A "$OUT_DIR")" ] || die "没有收集到任何固件，检查编译日志"

    ( cd "$OUT_DIR" && sha256sum * > SHA256SUMS.txt 2>/dev/null || true )
    ls -lh "$OUT_DIR"
}

main() {
    check_env
    update_feeds
    prepare_config
    download_sources
    build_image
    collect_artifacts
    log "全部完成，固件在 $OUT_DIR"
}

main "$@"
