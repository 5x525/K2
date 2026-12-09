#!/bin/bash
# 构建 PHICOMM K2 (PSG1218, MT7620A + MT7612E, 8MB/64MB) 的 padavan-ng 固件
#
# 用法：
#   PADAVAN_DIR=/path/to/padavan-ng bash scripts/build-k2.sh
# 可选环境变量：
#   OUT_DIR   产物目录（默认 $PWD/out）
#   SKIP_BUILD=1  只准备源码/补丁，不真正编译（本地调试用）
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEVICE="PSG1218"          # 上游板型目录名 = 产物 product id
VENDOR="PHICOMM"
TEMPLATE="psg1218"        # configs/templates/<vendor>/<template>.config，必须是小写 product id
BOARD_SRC="$REPO_ROOT/bases/$DEVICE"
PATCH_DIR="$REPO_ROOT/patches"
PADAVAN_DIR="${PADAVAN_DIR:-$REPO_ROOT/padavan-ng}"
OUT_DIR="${OUT_DIR:-$PWD/out}"
FW_MAX=7798784            # 0x770000，8MB flash 里固件区可用上限
DATE="$(date +%Y%m%d)"
LOG_DIR="$OUT_DIR/logs"

say() { printf '\n====== %s ======\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ -d "$PADAVAN_DIR/trunk" ] || die "找不到 padavan-ng 源码：$PADAVAN_DIR"
mkdir -p "$OUT_DIR" "$LOG_DIR"

say "构建环境"
echo "repo      : $REPO_ROOT"
echo "padavan-ng: $PADAVAN_DIR"
echo "device    : $VENDOR/$DEVICE"
echo "out       : $OUT_DIR"
echo "upstream  : $(git -C "$PADAVAN_DIR" log -1 --oneline 2>/dev/null || echo '（非 git 目录）')"
if command -v nproc >/dev/null; then echo "cpus      : $(nproc)"; fi

# ---------------------------------------------------------------- 1. 板型
say "安装板型 $DEVICE"
BOARD_DIR="$PADAVAN_DIR/trunk/configs/boards/$VENDOR/$DEVICE"
TEMPLATE_DIR="$PADAVAN_DIR/trunk/configs/templates/$VENDOR"
mkdir -p "$BOARD_DIR" "$TEMPLATE_DIR"

# 板型四件套：仓库里有就覆盖上游，没有就沿用上游（K2 的上游自带 PSG1218）
for f in board.h board.mk kernel-3.4.x.config partitions.config; do
    if [ -f "$BOARD_SRC/$f" ]; then
        sed 's/\r$//' "$BOARD_SRC/$f" > "$BOARD_DIR/$f"
        echo "  覆盖 $f"
    elif [ -e "$BOARD_DIR/$f" ]; then
        echo "  沿用上游 $f"
    else
        die "缺少板型文件 $f，且上游没有"
    fi
done

[ -f "$BOARD_SRC/$TEMPLATE.config" ] || die "缺少模板 $TEMPLATE.config"
sed 's/\r$//' "$BOARD_SRC/$TEMPLATE.config" > "$TEMPLATE_DIR/$TEMPLATE.config"
cp -f "$TEMPLATE_DIR/$TEMPLATE.config" "$PADAVAN_DIR/trunk/.config"
# 必须显式指定工具链输出目录：build_toolchain.sh 里默认值是不可展开的字面量 ${ROOTDIR}/out，
# 只有 trunk/.config 里的 CONFIG_TOOLCHAIN_DIR 才能把它钉到 toolchain/out（CI 缓存也认这个路径）
TC_DIR="$PADAVAN_DIR/toolchain/out"
sed -i '/^CONFIG_TOOLCHAIN_DIR=/d' "$PADAVAN_DIR/trunk/.config"
echo "CONFIG_TOOLCHAIN_DIR=$TC_DIR" >> "$PADAVAN_DIR/trunk/.config"
echo "  工具链目录：$TC_DIR"
# ct-ng 的 sample 里写的是 CT_PREFIX_DIR="${CONFIG_TOOLCHAIN_DIR}"，靠环境变量展开不稳，
# 直接把 sample 改成绝对路径，保证 gcc 落在 toolchain/out/bin
SAMPLE="$PADAVAN_DIR/toolchain/samples/mipsel-linux-uclibc/crosstool.config"
if [ -f "$SAMPLE" ]; then
    sed -i "s|^CT_PREFIX_DIR=.*|CT_PREFIX_DIR=\"$TC_DIR\"|" "$SAMPLE"
    grep -m1 '^CT_PREFIX_DIR=' "$SAMPLE" | sed 's/^/  sample: /'
fi

# ---------------------------------------------------------------- 2. 补丁（幂等）
say "应用功能补丁"
shopt -s nullglob
for p in "$PATCH_DIR"/*.patch; do
    name="$(basename "$p")"
    if git -C "$PADAVAN_DIR" apply --reverse --check "$p" >/dev/null 2>&1; then
        echo "  已打过，跳过：$name"
        continue
    fi
    if git -C "$PADAVAN_DIR" apply --check "$p" >/dev/null 2>&1; then
        git -C "$PADAVAN_DIR" apply "$p"
        echo "  已应用：$name"
    elif patch -p1 -d "$PADAVAN_DIR" -N -l -F3 --dry-run < "$p" >/dev/null 2>&1; then
        patch -p1 -d "$PADAVAN_DIR" -N -l -F3 < "$p"
        echo "  已应用（patch）：$name"
    else
        die "补丁无法应用：$name（上游改动后需重新生成补丁）"
    fi
done
shopt -u nullglob

if [ "${SKIP_BUILD:-0}" = "1" ]; then
    say "SKIP_BUILD=1，源码已就绪，退出"
    exit 0
fi

# ---------------------------------------------------------------- 3. 工具链
say "准备工具链"
GCC="$PADAVAN_DIR/toolchain/out/bin/mipsel-linux-uclibc-gcc"
if [ ! -x "$GCC" ]; then
    echo "  首次构建工具链（约 20-40 分钟）"
    ( cd "$PADAVAN_DIR/toolchain" && chmod +x build_toolchain.sh && \
      ROOTDIR="$PADAVAN_DIR/trunk" ./build_toolchain.sh ) > "$LOG_DIR/toolchain.log" 2>&1 \
        || { tail -40 "$LOG_DIR/toolchain.log"; die "工具链构建失败，见 $LOG_DIR/toolchain.log"; }
else
    echo "  命中缓存"
fi
if [ ! -x "$GCC" ]; then
    echo "  警告：toolchain/out/bin 下没有 gcc，回查实际安装位置"
    found="$(find "$PADAVAN_DIR/toolchain" -maxdepth 5 -type f -name 'mipsel-linux-uclibc-gcc' 2>/dev/null | head -1)"
    if [ -n "$found" ]; then
        echo "  实际位置：$found，软链回 toolchain/out"
        rm -rf "$TC_DIR"
        ln -sfn "$(cd "$(dirname "$found")/.." && pwd)" "$TC_DIR"
    else
        tail -40 "$LOG_DIR/toolchain.log" 2>/dev/null
        die "工具链没有产出 gcc：$GCC"
    fi
fi
"$GCC" --version | head -1

# ---------------------------------------------------------------- 4. 编译
say "编译固件"
cd "$PADAVAN_DIR/trunk"
chmod +x build_firmware.sh
BUILD_LOG="$LOG_DIR/build-$DATE.log"
set +e
# build_firmware.sh 里有内核 oldconfig 的交互提问，用 yes 全部回车（默认值）
yes '' | fakeroot ./build_firmware.sh > "$BUILD_LOG" 2>&1
rc=${PIPESTATUS[1]}
set -e
tail -40 "$BUILD_LOG"
if [ "$rc" -ne 0 ]; then
    echo "ERROR: build_firmware.sh 退出码 $rc，日志：$BUILD_LOG" >&2
    exit "$rc"
fi

# ---------------------------------------------------------------- 5. 收产物
say "收集产物"
trx="$(ls -1 "$PADAVAN_DIR"/trunk/images/*.trx 2>/dev/null | head -1)"
[ -n "$trx" ] || die "没有找到 trx 产物"
size=$(stat -c%s "$trx")
target="$OUT_DIR/K2-ng-$DATE.trx"
cp -f "$trx" "$target"
echo "  $target"
echo "  大小：$size 字节（上限 $FW_MAX）"
if [ "$size" -gt "$FW_MAX" ]; then
    die "固件超出 8MB flash 可用区，需要继续裁剪 CONFIG_FIRMWARE_INCLUDE_*"
fi
( cd "$OUT_DIR" && sha256sum "K2-ng-$DATE.trx" > SHA256SUMS.txt && cat SHA256SUMS.txt )
echo "  剩余余量：$((FW_MAX - size)) 字节"