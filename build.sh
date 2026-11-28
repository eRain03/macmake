#!/bin/bash
#
# IPBar 一键编译脚本（macOS）
#   用法：  bash build.sh
#   产物：  dist/IPBar.dylib
#
set -uo pipefail

cd "$(dirname "$0")" || exit 1

blue()  { printf "\033[36m▶ %s\033[0m\n" "$*"; }
green() { printf "\033[32m%s\033[0m\n" "$*"; }
red()   { printf "\033[31m✗ %s\033[0m\n" "$*"; }
die()   { red "$*"; echo; exit 1; }

echo "======================================"
echo "  IPBar 编译器  (sy can.dylib 伴侣插件)"
echo "======================================"
echo

# ---------- 1. 环境 ----------
[ "$(uname -s)" = "Darwin" ] || die "这个脚本要在 macOS 上运行（当前系统：$(uname -s)）"

if ! xcode-select -p >/dev/null 2>&1; then
    red "缺少 Xcode 命令行工具。"
    echo "  请先在「终端」执行：  xcode-select --install"
    echo "  等弹窗装完，再重新运行本脚本。"
    echo
    exit 1
fi

for bin in git curl make shasum; do
    command -v "$bin" >/dev/null 2>&1 || die "缺少命令：$bin"
done

green "✓ 系统环境就绪"

# ---------- 2. Theos ----------
if [ -n "${THEOS:-}" ] && [ -f "$THEOS/makefiles/common.mk" ]; then
    blue "使用已有的 THEOS：$THEOS"
elif [ -f "$HOME/theos/makefiles/common.mk" ]; then
    THEOS="$HOME/theos"
    blue "使用已有的 THEOS：$THEOS"
elif [ -f "$PWD/.toolchain/theos/makefiles/common.mk" ]; then
    THEOS="$PWD/.toolchain/theos"
    blue "使用包内 THEOS：$THEOS"
else
    blue "未检测到 Theos，正在下载（首次约 1~3 分钟）"
    mkdir -p .toolchain
    git clone --recursive https://github.com/theos/theos.git .toolchain/theos \
        || die "Theos 下载失败。检查网络/代理后重试。"
    THEOS="$PWD/.toolchain/theos"
fi

export THEOS
export PATH="$THEOS/bin:$PATH"

# Theos 的 common.mk 会检查这两个目录是否存在；浅克隆/中断的克隆可能没有
mkdir -p "$THEOS/vendor/include" "$THEOS/vendor/lib"

if [ -z "$(ls -A "$THEOS/vendor/lib" 2>/dev/null)" ] && [ -x "$THEOS/bin/update-theos" ]; then
    blue "初始化 Theos vendor 目录（update-theos）"
    "$THEOS/bin/update-theos" 2>&1 | tail -n 3 || true
    mkdir -p "$THEOS/vendor/include" "$THEOS/vendor/lib"
fi

echo "    vendor/include: $([ -d "$THEOS/vendor/include" ] && echo 存在 || echo 缺失)"
echo "    vendor/lib:     $([ -d "$THEOS/vendor/lib" ] && echo 存在 || echo 缺失)"

[ -d "$THEOS/vendor/include" ] && [ -d "$THEOS/vendor/lib" ] \
    || die "vendor 目录补不出来。执行 rm -rf .toolchain 后重跑本脚本（会完整重新克隆）。"

green "✓ Theos: $THEOS"

# ---------- 3. iOS SDK ----------
# 取版本号最大的那个，别取首字母序（那样会挑到 iPhoneOS10.3）
sdk_path() {
    ls -d "$THEOS"/sdks/iPhoneOS*.sdk 2>/dev/null | sort -V | tail -n1
}
sdk_ver() {
    basename "$1" 2>/dev/null | sed -e 's/^iPhoneOS//' -e 's/\.sdk$//'
}
sdk_major() {
    echo "${1%%.*}"
}

SDK="$(sdk_path)"
SDK_VER="$(sdk_ver "$SDK")"

if [ -z "$SDK" ]; then
    blue "缺少 iOS SDK，下载 theos/sdks（较大，首次耐心等）"
    mkdir -p "$THEOS/sdks"
    TMP="$(mktemp -d)"
    for BR in master main; do
        if curl -L --fail --retry 2 --connect-timeout 20 \
                -o "$TMP/sdks.tar.gz" \
                "https://github.com/theos/sdks/archive/refs/heads/$BR.tar.gz"; then
            tar -xzf "$TMP/sdks.tar.gz" -C "$THEOS/sdks" --strip-components=1 2>/dev/null && break
        fi
    done
    rm -rf "$TMP"
    SDK="$(sdk_path)"
    SDK_VER="$(sdk_ver "$SDK")"
fi

# 版本太低（<14）就找 Xcode 自带的
if [ -z "$SDK" ] || [ "$(sdk_major "$SDK_VER")" -lt 14 ] 2>/dev/null; then
    for DEV in "$(xcode-select -p 2>/dev/null || true)" "/Applications/Xcode.app/Contents/Developer"; do
        [ -n "$DEV" ] || continue
        XSDK="$(ls -d "$DEV/Platforms/iPhoneOS.platform/Developer/SDKs/"*.sdk 2>/dev/null | sort -V | tail -n1)"
        if [ -n "$XSDK" ]; then
            V="$(/usr/libexec/PlistBuddy -c 'Print :Version' "$XSDK/SDKSettings.plist" 2>/dev/null || echo '')"
            [ -n "$V" ] || V="$(basename "$XSDK" | sed -e 's/^iPhoneOS//' -e 's/\.sdk$//')"
            if [ "$(sdk_major "$V")" -ge 14 ] 2>/dev/null; then
                blue "复用 Xcode 自带 SDK：$XSDK"
                mkdir -p "$THEOS/sdks"
                ln -sfn "$XSDK" "$THEOS/sdks/iPhoneOS$V.sdk"
                SDK="$(sdk_path)"
                SDK_VER="$(sdk_ver "$SDK")"
                break
            fi
        fi
    done
fi

[ -n "$SDK" ] || die "iOS SDK 准备失败。手动把 iPhoneOS14+ 的 sdk 放进 \"$THEOS/sdks/\" 后重跑。"
[ "$(sdk_major "$SDK_VER")" -ge 14 ] 2>/dev/null \
    || die "找到的 SDK 太老：${SDK_VER}（需要 14+）。删掉 $THEOS/sdks 里的旧 SDK 或装 Xcode 后重跑。"

green "✓ SDK: $(basename "$SDK")（用它编译，目标 iOS 14.0）"

# ---------- 4. 编译 ----------
blue "开始编译…"
make clean >/dev/null 2>&1 || true

BUILD_LOG="$(mktemp)"
if make TARGET="iphone:clang:${SDK_VER}:14.0" 2>&1 | tee "$BUILD_LOG"; then
    rm -f "$BUILD_LOG"
else
    if grep -q "vendor/include" "$BUILD_LOG"; then
        blue "vendor 报错，尝试 update-theos 后重试"
        "$THEOS/bin/update-theos" >/dev/null 2>&1 || true
        mkdir -p "$THEOS/vendor/include" "$THEOS/vendor/lib"
        rm -f "$BUILD_LOG"
        make TARGET="iphone:clang:${SDK_VER}:14.0" || die "仍然失败，见上面的输出。"
    else
        rm -f "$BUILD_LOG"
        die "编译失败（错误在上面）。把完整输出发我，我按行改。"
    fi
fi

DYLIB="$(find .theos/obj -name 'IPBar.dylib' -type f 2>/dev/null | head -n1)"
[ -n "$DYLIB" ] || die "没找到编译产物 IPBar.dylib。"

mkdir -p dist
cp "$DYLIB" dist/IPBar.dylib

# ---------- 5. 签名 ----------
# Theos 的 make 直接用 PATH 里的 ldid 签中间产物；这里优先用 Theos 自带的，
# 没有再退回 PATH（CI 里用 brew install ldid 装的就是后者）。
LDID=""
if [ -x "$THEOS/bin/ldid" ]; then
    LDID="$THEOS/bin/ldid"
elif command -v ldid >/dev/null 2>&1; then
    LDID="$(command -v ldid)"
fi

if [ -n "$LDID" ]; then
    if "$LDID" -S dist/IPBar.dylib; then
        green "✓ 已用 ldid 完成 ad-hoc 签名（${LDID}）"
    else
        red "ldid 签名失败（不致命，全能签会重新签）"
    fi
else
    red "未找到 ldid，跳过签名（全能签会重新签）"
fi

# ---------- 6. 报告 ----------
echo
echo "======================================"
green "  完成：$(pwd)/dist/IPBar.dylib"
echo "======================================"
echo
file dist/IPBar.dylib
echo
echo "install_name:"
otool -D dist/IPBar.dylib 2>/dev/null | tail -n +2 | sed 's/^/  /'
echo
echo "依赖库："
otool -L dist/IPBar.dylib 2>/dev/null | tail -n +2 | sed 's/^/  /'
echo
shasum -a 256 dist/IPBar.dylib | sed 's/^/sha256: /'
echo
echo "下一步：dist/IPBar.dylib 放进全能签，注入路径填"
echo "        @executable_path/Frameworks/IPBar.dylib"
echo
