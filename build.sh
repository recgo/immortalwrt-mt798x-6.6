#!/usr/bin/env bash
# =============================================================================
#  ImmortalWrt mt798x —— 360T7 一键编译脚本（支持分支 24.10 / 25.12-mtwifi）
#
#  仓库: https://github.com/recgo/immortalwrt-mt798x-6.6
#  支持源码布局（脚本自动识别，无需手动切换）:
#    [legacy] defconfig/mt7981-ax3000.config      —— openwrt-24.10-6.6（内核 6.6）
#    [mtwifi] mtwifi_config/7981.config + 导入脚本 —— openwrt-25.12-flowoffload-mtwifi（内核 6.12）
#
#  本地用法:
#      cd <源码根目录> && ./build.sh
#      # 源码在别处 / 编译其他分支: SRC_DIR=/path/to/src ./build.sh
#
#  GitHub Actions 里由 .github/workflows/build-360t7.yml 调用。
#
#  可用环境变量:
#      DEVICE=qihoo_360t7          目标机型 profile
#      SRC_DIR=.                   待编译源码目录（默认当前目录）
#      BASE_DEFCONFIG=...          legacy 基底 config（默认 defconfig/mt7981-ax3000.config）
#      MTWIFI_REF=...              mtwifi 参考 config（默认 mtwifi_config/7981.config）
#      MTWIFI_TARGET=mt7981        mtwifi 导入脚本参数（mt7981 / mt7986 / mt7986-ipa）
#      EXTRA_CONFIG=...            追加的 config 片段（默认 脚本目录/configs/360t7.extra）
#      EXTRA_CONFIG_TEXT="..."     追加的 config 片段文本（Actions 输入用）
#      MTK_DL_BASE=...             补下载 MTK 闭源 tarball 的镜像目录（默认自动尝试同仓库/上游）
#      JOBS=$(nproc)               并行度
#      OUT_DIR=...                 固件收集目录（默认调用者目录下 out/）
#      SKIP_DOWNLOAD=1             跳过 make download
#      SERIAL_ON_FAIL=0            并行失败后不再用 -j1 V=s 重跑
# =============================================================================

set -euo pipefail

CALLER_PWD="$(pwd)"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

DEVICE="${DEVICE:-qihoo_360t7}"
SRC_DIR="${SRC_DIR:-.}"
BASE_DEFCONFIG="${BASE_DEFCONFIG:-defconfig/mt7981-ax3000.config}"
MTWIFI_REF="${MTWIFI_REF:-mtwifi_config/7981.config}"
MTWIFI_TARGET="${MTWIFI_TARGET:-mt7981}"
EXTRA_CONFIG="${EXTRA_CONFIG:-$SCRIPT_DIR/configs/360t7.extra}"
EXTRA_CONFIG_TEXT="${EXTRA_CONFIG_TEXT:-}"
MTK_DL_BASE="${MTK_DL_BASE:-}"
JOBS="${JOBS:-$(nproc)}"
OUT_DIR="${OUT_DIR:-$CALLER_PWD/out}"
SKIP_DOWNLOAD="${SKIP_DOWNLOAD:-0}"
SERIAL_ON_FAIL="${SERIAL_ON_FAIL:-1}"
BRANCH="${BRANCH:-}"
CONFIG_MODE=""

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

# -----------------------------------------------------------------------------
# 0. 环境自检 + 识别源码布局
# -----------------------------------------------------------------------------
check_env() {
    [ -d "$SRC_DIR" ] || die "源码目录不存在: $SRC_DIR"
    [ -f "$SRC_DIR/Makefile" ] && [ -d "$SRC_DIR/target/linux/mediatek" ] || \
        die "$SRC_DIR 不是 ImmortalWrt 源码根目录（缺 Makefile 或 target/linux/mediatek）"

    # 相对路径的额外配置按“调用本脚本时的目录”解析成绝对路径（后面会 cd 进源码目录）
    case "$EXTRA_CONFIG" in
        /*) ;;
        *) EXTRA_CONFIG="$CALLER_PWD/$EXTRA_CONFIG" ;;
    esac
    if [ -f "$EXTRA_CONFIG" ]; then
        log "额外配置: $EXTRA_CONFIG"
    else
        warn "找不到额外配置文件 $EXTRA_CONFIG，将只使用内置配置"
        EXTRA_CONFIG=""
    fi

    # OUT_DIR 同理：相对路径按调用者目录解析成绝对路径，避免 cd 进源码目录后收错地方
    case "$OUT_DIR" in
        /*) ;;
        *) OUT_DIR="$CALLER_PWD/$OUT_DIR" ;;
    esac

    local top
    top="$(CDPATH= cd -- "$SRC_DIR" && pwd)"
    cd "$top"

    command -v make >/dev/null 2>&1 || die "缺少 make"
    command -v gcc  >/dev/null 2>&1 || die "缺少 gcc"
    command -v git  >/dev/null 2>&1 || die "缺少 git"

    # OpenWrt 构建系统硬性要求：源码路径不能含空格
    case "$PWD" in
        *" "*) die "源码路径不能包含空格: $PWD" ;;
    esac

    if [ -f "$MTWIFI_REF" ] && [ -f mtwifi_config/import-mtwifi-config.sh ]; then
        CONFIG_MODE="mtwifi"
    elif [ -f "$BASE_DEFCONFIG" ]; then
        CONFIG_MODE="legacy"
    else
        die "无法识别源码布局：既没有 $MTWIFI_REF + mtwifi_config/import-mtwifi-config.sh，也没有 $BASE_DEFCONFIG"
    fi

    [ -n "$BRANCH" ] || BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"

    log "源码目录: $PWD"
    log "源码分支: $BRANCH   布局: $CONFIG_MODE"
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
#  两套布局的基配置都是“别人机器上生成的完整/半完整 .config”，里面必然带着：
#    - 已经过时的内核版本选择（如 CONFIG_LINUX_6_6=y）
#    - 原作者的 CONFIG_DEFAULT_* 默认包集合
#    - 旧的 CONFIG_TARGET_* 与旧机型选择（比如 7981.config 里的 cmcc_rax3000me）
#  所以统一先清洗掉这些，再写入本分支真实存在的目标与机型。
#
#  布局差异：
#    legacy (24.10): 旧 defconfig 里子目标名是 mt7981 时代的产物，设备名也大量失效；
#                    允许/要求 PER_DEVICE_ROOTFS=y，并用空的 DEVICE_PACKAGES 避免旧包干扰。
#    mtwifi (25.12): README 要求先选好 mediatek/filogic，再跑
#                    mtwifi_config/import-mtwifi-config.sh 导入 MTK WiFi 配置：
#                    它会从 7981.config 抽取 MTK/WARP/CONNINFRA 等无线相关项、强制关闭
#                    FAST_NAT（与 HNAT 流卸载冲突）、禁用 mt76 全家桶（这些机器改用
#                    kmod-mt_wifi 闭源驱动），并校验禁用是否生效。
#                    注意该脚本要求 TARGET_PER_DEVICE_ROOTFS 不开启，否则 device profile
#                    会把 kmod-mt7915e 等强制成模块默认值导致校验失败——7981.config 里
#                    也明确是 "# CONFIG_TARGET_PER_DEVICE_ROOTFS is not set"。
# -----------------------------------------------------------------------------
prepare_config() {
    log "生成 .config（目标机型 $DEVICE，布局 $CONFIG_MODE）"

    if [ "$CONFIG_MODE" = "mtwifi" ]; then
        [ -f "$MTWIFI_REF" ] || die "找不到 MTWiFi 参考配置: $MTWIFI_REF"
        cp -f "$MTWIFI_REF" .config
    else
        [ -f "$BASE_DEFCONFIG" ] || die "找不到基配置: $BASE_DEFCONFIG"
        cp -f "$BASE_DEFCONFIG" .config
    fi

    # 清洗目标/内核/默认包选择（保留包选择等其余内容）
    # 7981.config 参考文件自带旧参考机型 cmcc_rax3000me 的 U-Boot 包选择，一并去掉
    sed -i \
        -e '/^CONFIG_TARGET_/d' \
        -e '/^# CONFIG_TARGET_/d' \
        -e '/^CONFIG_DEFAULT_/d' \
        -e '/^# CONFIG_DEFAULT_/d' \
        -e '/^CONFIG_LINUX_[0-9]/d' \
        -e '/^# CONFIG_LINUX_[0-9]/d' \
        -e '/cmcc_rax3000me/d' \
        .config

    if [ "$CONFIG_MODE" = "mtwifi" ]; then
        cat >> .config <<EOF
CONFIG_TARGET_mediatek=y
CONFIG_TARGET_mediatek_filogic=y
CONFIG_TARGET_MULTI_PROFILE=y
# CONFIG_TARGET_PER_DEVICE_ROOTFS is not set
CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_${DEVICE}=y
EOF
    else
        cat >> .config <<EOF
CONFIG_TARGET_mediatek=y
CONFIG_TARGET_mediatek_filogic=y
CONFIG_TARGET_MULTI_PROFILE=y
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_${DEVICE}=y
CONFIG_TARGET_DEVICE_PACKAGES_mediatek_filogic_DEVICE_${DEVICE}=""
EOF
    fi

    log "展开到目标选择 (make defconfig)"
    make defconfig

    if ! grep -q "^CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_${DEVICE}=y" .config; then
        echo "本分支可用机型（profile）:" >&2
        grep -o '^define Device/[A-Za-z0-9_.-]*' target/linux/mediatek/image/filogic.mk \
            | sed 's|define Device/|  - |' >&2 || true
        die "机型 ${DEVICE} 未被识别，请检查拼写（注意 25.12 分支还有 qihoo_360t7-ubi / qihoo_360t7-legacy）"
    fi

    if [ "$CONFIG_MODE" = "mtwifi" ]; then
        log "导入 MTWiFi 驱动配置（mtwifi_config/import-mtwifi-config.sh $MTWIFI_TARGET）"
        sh ./mtwifi_config/import-mtwifi-config.sh "$MTWIFI_TARGET" || \
            die "MTWiFi 配置导入失败"
    fi

    if [ -n "$EXTRA_CONFIG" ]; then
        log "追加额外配置: $EXTRA_CONFIG"
        cat "$EXTRA_CONFIG" >> .config
    fi
    if [ -n "$EXTRA_CONFIG_TEXT" ]; then
        log "追加命令行额外配置"
        printf '%s\n' "$EXTRA_CONFIG_TEXT" >> .config
    fi

    log "最终展开 (make defconfig)"
    make defconfig

    if ! grep -q "^CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_${DEVICE}=y" .config; then
        die "最终配置里机型 ${DEVICE} 丢失，检查 configs/360t7.extra 或额外配置是否覆盖了 TARGET 选项"
    fi

    if [ "$CONFIG_MODE" = "mtwifi" ]; then
        local bad
        bad="$(grep -E '^CONFIG_PACKAGE_(kmod-mt7915e|kmod-mt7981-firmware|mt7981-wo-firmware)=[ym]$' .config || true)"
        [ -z "$bad" ] || warn "以下 mt76/wo 固件包被重新启用，可能与 MTWiFi 冲突: $bad"
    fi

    log "生效的机型选择:"
    grep '^CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_.*=y' .config || true
    grep '^CONFIG_TARGET_PER_DEVICE_ROOTFS' .config || true
}

# -----------------------------------------------------------------------------
# 2.5 补齐 MTK 闭源源码包（mtwifi / 25.12 分支专用）
#
#    package/mtk 下绝大多数驱动源码是直接放在仓库里的，只有 applications/datconf
#    例外：它只有 Makefile，源码在外部 tarball 里，而且 Makefile 既没写
#    PKG_SOURCE_URL 也没写 PKG_HASH，新分支自己也没带 dl/ 目录。
#    这种包 `make download` 什么都不会做且仍返回 0，直到编译阶段解包才报
#      bzcat: .../dl/datconf-6bb733f7.tar.bz2: No such file or directory
#    所以这里按 Makefile 的 PKG_NAME/PKG_REVISION 算出文件名，缺失时从同仓库的
#    mt798x-mt799x-6.6-mtwifi 分支 dl/（或 padavanonly 上游的 dl/）取回。
# -----------------------------------------------------------------------------
ensure_mtk_sources() {
    [ "$CONFIG_MODE" = "mtwifi" ] || return 0

    local mk="package/mtk/applications/datconf/Makefile"
    [ -f "$mk" ] || return 0

    local name rev src
    name="$(sed -n 's/^PKG_NAME:=//p' "$mk" | head -n1 | tr -d '\r ')"
    rev="$(sed -n 's/^PKG_REVISION:=//p' "$mk" | head -n1 | tr -d '\r ')"
    src="$(sed -n 's/^PKG_SOURCE:=//p' "$mk" | head -n1 | tr -d '\r ')"
    [ -n "$src" ] || return 0
    src="$(printf '%s' "$src" | sed -e "s/\$(PKG_NAME)/$name/g" -e "s/\$(PKG_REVISION)/$rev/g")"

    mkdir -p dl
    if [ -s "dl/$src" ]; then
        log "MTK 闭源源码包已存在: dl/$src"
        return 0
    fi

    local repo base ok=0
    repo="${GITHUB_REPOSITORY:-recgo/immortalwrt-mt798x-6.6}"
    log "补齐 MTK 闭源源码包: dl/$src"
    for base in \
        $MTK_DL_BASE \
        "https://raw.githubusercontent.com/${repo}/mt798x-mt799x-6.6-mtwifi/dl" \
        "https://raw.githubusercontent.com/padavanonly/immortalwrt-mt798x-6.6/mt798x-mt799x-6.6-mtwifi/dl" ; do
        [ -n "$base" ] || continue
        rm -f "dl/$src.part"
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL --retry 3 --connect-timeout 20 -o "dl/$src.part" "$base/$src" || true
        elif command -v wget >/dev/null 2>&1; then
            wget -q -T 30 -O "dl/$src.part" "$base/$src" || true
        else
            die "需要 curl 或 wget 才能补下载 $src"
        fi
        if [ -s "dl/$src.part" ]; then
            mv -f "dl/$src.part" "dl/$src"
            ok=1
            log "已下载 $src <- $base"
            break
        fi
        rm -f "dl/$src.part"
        warn "从 $base 获取 $src 失败"
    done

    [ "$ok" = "1" ] || die "无法获取 dl/$src：可手动放入源码树 dl/ 目录，或用 MTK_DL_BASE 指定可用镜像"

    if command -v bzip2 >/dev/null 2>&1; then
        bzip2 -t "dl/$src" 2>/dev/null || die "dl/$src 校验失败（bz2 文件损坏）"
    fi
    ls -lh "dl/$src"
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
#   24.10 产物: *-squashfs-sysupgrade.bin / *-initramfs-kernel.bin
#   25.12 产物: *-squashfs-sysupgrade.itb / *-recovery.itb / *-bl31-uboot.fip / *-preloader.bin
#   统一按设备名过滤，两种分支都能收全
# -----------------------------------------------------------------------------
collect_artifacts() {
    local dir="bin/targets/mediatek/filogic"
    [ -d "$dir" ] || die "找不到输出目录 $dir"

    log "收集固件 -> $OUT_DIR"
    rm -rf "$OUT_DIR"
    mkdir -p "$OUT_DIR"
    find "$dir" -maxdepth 1 -type f \
        \( -name "*${DEVICE}*" -o -name "sha256sums" -o -name "profiles.json" \
           -o -name "*.manifest" -o -name "config.buildinfo" \) -print |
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
    ensure_mtk_sources
    download_sources
    build_image
    collect_artifacts
    log "全部完成，固件在 $OUT_DIR"
}

main "$@"
