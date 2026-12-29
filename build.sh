#!/bin/bash
set -e

echo ""
echo "╔══════════════════════════════════════════╗"
echo "║          HyperMac — Build Script         ║"
echo "╚══════════════════════════════════════════╝"
echo ""

# Parse CLI flags BEFORE Step 0 so flag order (`--universal --no-run` vs `--no-run --universal`) never matters.
BUILD_UNIVERSAL=false
NO_RUN=false
if [ "$CI" = "true" ]; then
    NO_RUN=true
fi
for arg in "$@"; do
    case "$arg" in
        --universal) BUILD_UNIVERSAL=true ;;
        --no-run) NO_RUN=true ;;
    esac
done

read_bundle_id() {
    local app_path="$1"
    if [ ! -f "${app_path}/Contents/Info.plist" ]; then
        return 0
    fi
    plutil -extract CFBundleIdentifier raw "${app_path}/Contents/Info.plist" 2>/dev/null || true
}

graceful_quit_app() {
    local bundle_id="$1"
    local rc=0
    # Single in-process Swift helper (never 150 forks) that terminates matching apps by bundle ID,
    # pumps RunLoop.main AND verifies PID liveness via kill(pid, 0) up to 15s (covering 2-fan 4s
    # helper timeouts + verification + battery cleanup).
    # Exit codes: 0 = exited or not running, 2 = timeout, any other nonzero = Swift runtime error.
    TARGET_BUNDLE_ID="$bundle_id" swift -e '
import AppKit
import Darwin

guard let bundleID = ProcessInfo.processInfo.environment["TARGET_BUNDLE_ID"], !bundleID.isEmpty else {
    fputs("❌ Missing TARGET_BUNDLE_ID\n", stderr)
    exit(1)
}
let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
if apps.isEmpty {
    exit(0)
}
let pids = apps.map(\.processIdentifier).filter { $0 > 0 }
for app in apps {
    _ = app.terminate()
}
if pids.isEmpty {
    exit(0)
}
let deadline = Date().addingTimeInterval(15.0)
while Date() < deadline {
    Thread.sleep(forTimeInterval: 0.1)
    let allDead = pids.allSatisfy { pid in
        if kill(pid, 0) == 0 { return false }
        return errno == ESRCH
    }
    if allDead {
        exit(0)
    }
}
fputs("❌ \(bundleID) did not finish graceful cleanup within 15s\n", stderr)
exit(2)
' || rc=$?

    if [ "$rc" -eq 0 ]; then
        return 0
    elif [ "$rc" -eq 2 ]; then
        echo "❌ ${bundle_id} vẫn đang hoàn tất dọn dẹp phần cứng sau 15 giây — hủy cài đặt để tránh cắt ngang cleanup." >&2
        exit 1
    else
        echo "❌ Không kiểm tra được trạng thái tiến trình ${bundle_id} (swift exit ${rc}) — hủy cài đặt để tránh ghi đè app đang chạy." >&2
        exit 1
    fi
}

# ── Step 1: Build (Default: Apple Silicon chip M / Optional: --universal) ──
# Existing HyperMac / PresenceLock stay running until Step 4 (after build & bundle-ID checks pass).

if [ "$BUILD_UNIVERSAL" = "true" ]; then
    echo "🔨 Building HyperMac (Release - Universal 2: arm64 + x86_64)..."
    BUILD_ROOT=".build/universal"
    mkdir -p "$BUILD_ROOT/slices"
    rm -f "$BUILD_ROOT/slices/HyperMac.arm64" "$BUILD_ROOT/slices/HyperMac.x86_64" "$BUILD_ROOT/HyperMac"

    for ARCH in arm64 x86_64; do
        echo "  -> Compiling $ARCH..."
        swift build -c release -debug-info-format none --scratch-path "$BUILD_ROOT/$ARCH" --triple "${ARCH}-apple-macosx"
        BIN_DIR=$(swift build -c release -debug-info-format none --scratch-path "$BUILD_ROOT/$ARCH" --triple "${ARCH}-apple-macosx" --show-bin-path)
        lipo "$BIN_DIR/HyperMac" -verify_arch "$ARCH"
        cp "$BIN_DIR/HyperMac" "$BUILD_ROOT/slices/HyperMac.$ARCH"
    done

    BINARY="$BUILD_ROOT/HyperMac"
    echo "  -> Merging with lipo (Universal 2)..."
    lipo -create "$BUILD_ROOT/slices/HyperMac.arm64" "$BUILD_ROOT/slices/HyperMac.x86_64" -output "$BINARY"
    for ARCH in arm64 x86_64; do
        lipo "$BINARY" -verify_arch "$ARCH"
        lipo Resources/smc -verify_arch "$ARCH"
    done
else
    echo "⚡ Building HyperMac (Tốc độ cao - Chip M: M1/M2/M3/M4)..."
    swift build -c release
    BINARY=".build/release/HyperMac"
fi

if [ ! -f "$BINARY" ]; then
    echo "❌ Build failed – binary not found."
    exit 1
fi
echo "🧹 Stripping non-global symbols..."
strip -x "$BINARY" 2>/dev/null || true
echo "✅ Build succeeded: $(file "$BINARY")"

# ── Step 2: Create .app bundle ──
APP_NAME="HyperMac"
BUILD_DIR="build"
APP_DIR="${BUILD_DIR}/${APP_NAME}.app"
CONTENTS="${APP_DIR}/Contents"
MACOS="${CONTENTS}/MacOS"
RESOURCES="${CONTENTS}/Resources"

echo "📦 Creating app bundle..."
rm -rf "${BUILD_DIR}"
mkdir -p "${MACOS}" "${RESOURCES}"

cp "$BINARY" "${MACOS}/"

# Copy Resources (AppIcon.icns, SMC tools, etc.)
if [ -d "Resources" ]; then
    echo "🎨 Copying app resources (icons, SMC tools)..."
    cp -R Resources/* "${RESOURCES}/"
    chmod +x "${RESOURCES}/smc" "${RESOURCES}/displaycontrol-power" "${RESOURCES}/install-helper.sh" 2>/dev/null || true
fi
if [ -f "LICENSE" ]; then
    cp "LICENSE" "${RESOURCES}/LICENSE"
fi
if [ -f "THIRD_PARTY_NOTICES.md" ]; then
    cp "THIRD_PARTY_NOTICES.md" "${RESOURCES}/THIRD_PARTY_NOTICES.md"
fi

# Info.plist — LSUIElement hides dock icon (menu-bar only)
cat > "${CONTENTS}/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>HyperMac</string>
    <key>CFBundleIdentifier</key>
    <string>com.opensource.hypermac</string>
    <key>CFBundleName</key>
    <string>HyperMac</string>
    <key>CFBundleDisplayName</key>
    <string>HyperMac</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleVersion</key>
    <string>2.0.7</string>
    <key>CFBundleShortVersionString</key>
    <string>2.0.7</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Nguyễn Khắc Đại. All rights reserved.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>HyperMac cần quyền ghi màn hình để hiển thị ảnh xem trước các cửa sổ trong trình chuyển đổi Alt+Tab.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>HyperMac cần quyền ghi âm thanh hệ thống để điều chỉnh âm lượng và tắt tiếng riêng cho từng ứng dụng.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>HyperMac sử dụng AppleEvents để điều khiển các ứng dụng và màn hình.</string>
    <key>NSCameraUsageDescription</key>
    <string>HyperMac lấy mẫu ngắn tối đa 3 khung hình cục bộ bằng Apple Vision (~0,7 giây làm nóng, không ghi video hay gửi ra ngoài) khi bàn phím/chuột đứng yên đủ thời gian bạn cấu hình hoặc khi bạn bấm Kiểm tra ngay, để tự khóa màn hình (Command+Control+Q) khi bạn rời đi.</string>
    <key>NSCameraUseContinuityCameraDeviceType</key>
    <true/>
</dict>
</plist>
PLIST

# ── Step 3: Code sign ──
# Dùng chứng chỉ self-signed cố định nếu có (scripts/setup-signing-identity.sh).
# Ký ad-hoc tạo cdhash mới mỗi lần build → macOS thu hồi quyền Accessibility
# sau mỗi lần rebuild. Identity cố định giữ nguyên Designated Requirement.
SIGN_IDENTITY="${HYPERMAC_SIGN_IDENTITY:-HyperMac Self-Signed}"
SIGN_KEYCHAIN="${HYPERMAC_SIGN_KEYCHAIN:-}"
FIND_ARGS=()
if [[ -n "${SIGN_KEYCHAIN}" ]]; then
    FIND_ARGS=("${SIGN_KEYCHAIN}")
fi
# Không dùng -v: trên runner CI, cert tự ký không được trust nên -v (valid only)
# sẽ báo 0 identity dù vẫn ký được. codesign chỉ cần identity + private key.
SIGNED_WITH_IDENTITY=false
if security find-identity -p codesigning "${FIND_ARGS[@]}" 2>/dev/null | grep -qF "${SIGN_IDENTITY}"; then
    echo "🔏 Code signing (${SIGN_IDENTITY})..."
    CODESIGN_ARGS=(--force --deep --sign "${SIGN_IDENTITY}" --identifier "com.opensource.hypermac")
    if [[ -n "${SIGN_KEYCHAIN}" ]]; then
        CODESIGN_ARGS+=(--keychain "${SIGN_KEYCHAIN}")
    fi
    codesign "${CODESIGN_ARGS[@]}" "${APP_DIR}"
    SIGNED_WITH_IDENTITY=true
else
    echo "🔏 Code signing (ad-hoc — quyền Accessibility sẽ mất sau mỗi lần build)..."
    echo "   → Chạy ./scripts/setup-signing-identity.sh một lần để hết bị."
    codesign --force --deep --sign - --identifier "com.opensource.hypermac" "${APP_DIR}" 2>/dev/null || true
fi

# ── Step 3.1: Create release zip package ──
echo "📦 Packaging ${BUILD_DIR}/HyperMac.zip for distribution..."
COPYFILE_DISABLE=1 ditto -c -k --norsrc --keepParent "${APP_DIR}" "${BUILD_DIR}/HyperMac.zip"
echo "✅ Package created: ${BUILD_DIR}/HyperMac.zip"

# ── Step 3.2: Create release DMG package ──
echo "📀 Packaging ${BUILD_DIR}/HyperMac.dmg for distribution..."
DMG_TEMP="${BUILD_DIR}/dmg_temp"
rm -rf "${DMG_TEMP}" "${BUILD_DIR}/HyperMac.dmg"
mkdir -p "${DMG_TEMP}"
cp -R "${APP_DIR}" "${DMG_TEMP}/"
ln -s /Applications "${DMG_TEMP}/Applications"
hdiutil create -volname "HyperMac" -srcfolder "${DMG_TEMP}" -ov -format UDZO "${BUILD_DIR}/HyperMac.dmg" >/dev/null 2>&1 || true
rm -rf "${DMG_TEMP}"
if [ -f "${BUILD_DIR}/HyperMac.dmg" ]; then
    echo "✅ Package created: ${BUILD_DIR}/HyperMac.dmg"
fi

if [ "$NO_RUN" = "true" ]; then
    echo "📦 CI build completed. Artifacts are ready at: ${BUILD_DIR}/HyperMac.zip & ${BUILD_DIR}/HyperMac.dmg"
    exit 0
fi

# ── Step 4: Install to /Applications/ ──
# Note: Do NOT delete standalone /Applications/PresenceLock.app or its login item here —
# HyperMac reads its preferences & login status on launch, migrates Launch at Login first,
# and only then safely retires the verified com.local.PresenceLock bundle and login item.
echo "🚀 Installing to /Applications/HyperMac.app..."
if [ -e /Applications/HyperMac.app ] || [ -L /Applications/HyperMac.app ]; then
    if [ -e /Applications/HyperMac.app ]; then
        EXISTING_ID="$(read_bundle_id /Applications/HyperMac.app)"
        if [ "$EXISTING_ID" != "com.opensource.hypermac" ]; then
            echo "❌ /Applications/HyperMac.app có CFBundleIdentifier='${EXISTING_ID}' (không phải com.opensource.hypermac) — hủy cài đặt." >&2
            exit 1
        fi
    fi
fi
codesign --verify --deep --strict "${APP_DIR}"
if [ "${HYPERMAC_ALLOW_ADHOC_INSTALL:-0}" != "1" ]; then
    APP_SIG="$(codesign -dv --verbose=4 "${APP_DIR}" 2>&1 || true)"
    if [ "$SIGNED_WITH_IDENTITY" != "true" ] || ! grep -qE "^Authority=${SIGN_IDENTITY}$" <<< "$APP_SIG"; then
        echo "❌ Bản build mới chưa được ký bằng '${SIGN_IDENTITY}' — hủy cài đặt để không làm mất quyền TCC. (Đặt HYPERMAC_ALLOW_ADHOC_INSTALL=1 để ghi đè)." >&2
        exit 1
    fi
    if [ -e /Applications/HyperMac.app ] && [ "${HYPERMAC_ALLOW_CERT_CHANGE:-0}" != "1" ]; then
        OLD_DR="$(codesign -d -r- /Applications/HyperMac.app 2>/dev/null | grep -E '^designated =>' || true)"
        NEW_DR="$(codesign -d -r- "${APP_DIR}" 2>/dev/null | grep -E '^designated =>' || true)"
        if grep -q "certificate root = H\"" <<< "$OLD_DR" && [ "$OLD_DR" != "$NEW_DR" ]; then
            echo "❌ Chứng chỉ ký mới thay đổi Designated Requirement so với /Applications/HyperMac.app hiện tại — hủy để tránh mất quyền TCC. (Đặt HYPERMAC_ALLOW_CERT_CHANGE=1 để ghi đè)." >&2
            exit 1
        fi
    fi
fi

list_running_bundle_paths() {
    local bundle_id="$1"
    TARGET_BUNDLE_ID="$bundle_id" swift -e '
import AppKit
guard let id = ProcessInfo.processInfo.environment["TARGET_BUNDLE_ID"] else { exit(0) }
for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) where !app.isTerminated {
    if let path = app.bundleURL?.path, !path.isEmpty { print("\(app.processIdentifier)\t\(path)") }
}
'
}

PRESENCELOCK_RUNNING_RAW="$(list_running_bundle_paths "com.local.PresenceLock")"
PRESENCELOCK_RUNNING_PATHS=(); PRESENCELOCK_RUNNING_PIDS=()
while IFS=$'\t' read -r pid p; do [ -n "$p" ] && PRESENCELOCK_RUNNING_PIDS+=("$pid") && PRESENCELOCK_RUNNING_PATHS+=("$p"); done <<< "$PRESENCELOCK_RUNNING_RAW"
HYPERMAC_RUNNING_RAW="$(list_running_bundle_paths "com.opensource.hypermac")"
HYPERMAC_RUNNING_PATHS=(); HYPERMAC_RUNNING_PIDS=()
while IFS=$'\t' read -r pid p; do [ -n "$p" ] && HYPERMAC_RUNNING_PIDS+=("$pid") && HYPERMAC_RUNNING_PATHS+=("$p"); done <<< "$HYPERMAC_RUNNING_RAW"
DC_RUNNING_PATHS=(); DC_RUNNING_PIDS=()
DC_ID=""
REMOVE_LEGACY_DISPLAYCONTROL=false
if [ -d /Applications/DisplayControl.app ]; then
    DC_ID="$(read_bundle_id /Applications/DisplayControl.app)"
    if [ "$DC_ID" = "com.local.DisplayControl" ]; then
        DC_RUNNING_RAW="$(list_running_bundle_paths "$DC_ID")"
        while IFS=$'\t' read -r pid p; do [ -n "$p" ] && DC_RUNNING_PIDS+=("$pid") && DC_RUNNING_PATHS+=("$p"); done <<< "$DC_RUNNING_RAW"
        REMOVE_LEGACY_DISPLAYCONTROL=true
    elif [ "$DC_ID" = "com.opensource.hypermac" ]; then
        REMOVE_LEGACY_DISPLAYCONTROL=true
    fi
fi

STAGE="/Applications/HyperMac.app.new.$$"
BACKUP="/Applications/HyperMac.app.bak.$$"
INSTALL_COMPLETE=false
SWAP_DONE=false
HYPERMAC_STOPPED=false
PRESENCELOCK_STOPPED=false
DC_STOPPED=false

cleanup_on_install_failure() {
    if [ "$INSTALL_COMPLETE" = "true" ]; then
        return 0
    fi
    rm -rf "${STAGE}" 2>/dev/null || true
    if [ -e "${BACKUP}" ] || [ -L "${BACKUP}" ]; then
        if [ "$SWAP_DONE" = "true" ] || [ -e /Applications/HyperMac.app ] || [ -L /Applications/HyperMac.app ]; then
            rm -rf /Applications/HyperMac.app 2>/dev/null || true
        fi
        mv "${BACKUP}" /Applications/HyperMac.app 2>/dev/null || true
    elif [ "$SWAP_DONE" = "true" ]; then
        rm -rf /Applications/HyperMac.app 2>/dev/null || true
    fi
    relaunch_app_group() {
        local stop_flag="$1"; shift
        [ "$stop_flag" = "true" ] || return 0
        local pids=() paths=() in_paths=false
        for arg in "$@"; do
            if [ "$arg" = "--" ]; then in_paths=true; continue; fi
            if [ "$in_paths" = "true" ]; then paths+=("$arg"); else pids+=("$arg"); fi
        done
        for _ in $(seq 1 20); do
            local any_alive=false
            for pid in "${pids[@]+"${pids[@]}"}"; do [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && any_alive=true; done
            [ "$any_alive" = "false" ] && break
            sleep 0.5
        done
        for p in "${paths[@]+"${paths[@]}"}"; do [ -e "$p" ] && open "$p" >/dev/null 2>&1 || true; done
    }
    relaunch_app_group "$HYPERMAC_STOPPED" "${HYPERMAC_RUNNING_PIDS[@]+"${HYPERMAC_RUNNING_PIDS[@]}"}" -- "${HYPERMAC_RUNNING_PATHS[@]+"${HYPERMAC_RUNNING_PATHS[@]}"}"
    relaunch_app_group "$PRESENCELOCK_STOPPED" "${PRESENCELOCK_RUNNING_PIDS[@]+"${PRESENCELOCK_RUNNING_PIDS[@]}"}" -- "${PRESENCELOCK_RUNNING_PATHS[@]+"${PRESENCELOCK_RUNNING_PATHS[@]}"}"
    relaunch_app_group "$DC_STOPPED" "${DC_RUNNING_PIDS[@]+"${DC_RUNNING_PIDS[@]}"}" -- "${DC_RUNNING_PATHS[@]+"${DC_RUNNING_PATHS[@]}"}"
}
trap cleanup_on_install_failure EXIT

# Persist any custom-path standalone PresenceLock paths for HyperMac's post-install migration.
if [ "${#PRESENCELOCK_RUNNING_PATHS[@]}" -gt 0 ]; then
    swift -e '
import Foundation
let key = "hypermac_presence_pending_standalone_paths_v1"
guard let ud = UserDefaults(suiteName: "com.opensource.hypermac") else { exit(1) }
var merged = Set(ud.stringArray(forKey: key) ?? [])
for p in CommandLine.arguments.dropFirst() where !p.isEmpty { merged.insert(p) }
ud.set(Array(merged), forKey: key)
' "${PRESENCELOCK_RUNNING_PATHS[@]}"
fi

# Stage copy BEFORE shutting down running apps so an unwritable /Applications or low disk space
# fails cleanly without stopping the user's running HyperMac or PresenceLock.
rm -rf "${STAGE}" "${BACKUP}"
cp -R "${APP_DIR}" "${STAGE}"

# Quit PresenceLock first, then legacy DisplayControl (only if distinct bundle ID), then HyperMac last.
PRESENCELOCK_STOPPED=true; graceful_quit_app "com.local.PresenceLock"
if [ "$DC_ID" = "com.local.DisplayControl" ]; then DC_STOPPED=true; graceful_quit_app "$DC_ID"; fi
HYPERMAC_STOPPED=true; graceful_quit_app "com.opensource.hypermac"

if [ -e /Applications/HyperMac.app ] || [ -L /Applications/HyperMac.app ]; then
    mv /Applications/HyperMac.app "${BACKUP}"
fi
mv "${STAGE}" /Applications/HyperMac.app
SWAP_DONE=true

# ── Step 5: Launch ──
echo "▶️ Launching /Applications/HyperMac.app..."
open /Applications/HyperMac.app
INSTALL_COMPLETE=true

if [ "$REMOVE_LEGACY_DISPLAYCONTROL" = "true" ]; then
    rm -rf /Applications/DisplayControl.app 2>/dev/null || true
fi
if [ -e "${BACKUP}" ] || [ -L "${BACKUP}" ]; then
    rm -rf "${BACKUP}" || true
fi

sleep 1
PID=$(pgrep -x HyperMac || true)
if [ -n "$PID" ]; then
    echo "✅ HyperMac is running with PID: $PID"
else
    echo "⚠️ HyperMac not detected yet, please check Console."
fi

echo ""
echo "══════════════════════════════════════════"
echo "  ✅  HyperMac updated & running!"
echo "══════════════════════════════════════════"
echo ""
