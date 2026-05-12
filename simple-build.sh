#!/bin/bash
# Simple Flatpak build for Claude Desktop with bundled Electron

set -e

echo "🔨 Claude Desktop Flatpak Builder (with Electron)"
echo ""

APP_ID="com.anthropic.Claude"
RUNTIME_VERSION="24.08"
CLAUDE_RELEASE_API="https://api.github.com/repos/aaddrick/claude-desktop-debian/releases/latest"

# Check prerequisites
for cmd in flatpak curl jq dpkg-deb; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "❌ Error: $cmd is not installed"
        exit 1
    fi
done

case "$(uname -m)" in
    x86_64)
        DEB_ARCH="amd64"
        ;;
    aarch64|arm64)
        DEB_ARCH="arm64"
        ;;
    *)
        echo "❌ Error: unsupported architecture: $(uname -m)"
        exit 1
        ;;
esac

# Install required runtimes if missing
echo "📦 Checking runtimes and SDK..."
if ! flatpak list | grep -q "org.freedesktop.Platform/.*/${RUNTIME_VERSION}"; then
    echo "Installing Platform runtime ${RUNTIME_VERSION}..."
    flatpak install -y flathub org.freedesktop.Platform//${RUNTIME_VERSION}
fi

if ! flatpak list | grep -q "org.freedesktop.Sdk/.*/${RUNTIME_VERSION}"; then
    echo "Installing SDK ${RUNTIME_VERSION}..."
    flatpak install -y flathub org.freedesktop.Sdk//${RUNTIME_VERSION}
fi

if ! flatpak list | grep -q "org.electronjs.Electron2.BaseApp/.*/${RUNTIME_VERSION}"; then
    echo "Installing Electron BaseApp ${RUNTIME_VERSION}..."
    flatpak install -y flathub org.electronjs.Electron2.BaseApp//${RUNTIME_VERSION}
fi

echo ""
echo "⬇️  Fetching Claude Desktop package info..."
CLAUDE_DEB_URL="$(curl -fsSL "$CLAUDE_RELEASE_API" | jq -r --arg arch "$DEB_ARCH" '.assets[] | select(.name | test("_" + $arch + "\\.deb$")) | .browser_download_url' | head -n 1)"
if [ -z "$CLAUDE_DEB_URL" ]; then
    echo "❌ Failed to find Claude Desktop .deb for ${DEB_ARCH}"
    exit 1
fi

CLAUDE_DEB_FILE="${CLAUDE_DEB_URL##*/}"
if [ ! -f "$CLAUDE_DEB_FILE" ]; then
    echo "⬇️  Downloading ${CLAUDE_DEB_FILE}..."
    curl -fL --retry 3 --progress-bar "$CLAUDE_DEB_URL" -o "$CLAUDE_DEB_FILE"
else
    echo "✓ ${CLAUDE_DEB_FILE} already downloaded"
fi

PAYLOAD_DIR="$(mktemp -d)"
trap 'rm -rf "$PAYLOAD_DIR"' EXIT

echo "📦 Extracting Claude Desktop package..."
dpkg-deb -x "$CLAUDE_DEB_FILE" "$PAYLOAD_DIR"

CLAUDE_DIST="$PAYLOAD_DIR/usr/lib/claude-desktop/node_modules/electron/dist"
CLAUDE_ICON_ROOT="$PAYLOAD_DIR/usr/share/icons/hicolor"
CLAUDE_ICON="$CLAUDE_ICON_ROOT/256x256/apps/claude-desktop.png"

if [ ! -f "$CLAUDE_DIST/resources/app.asar" ]; then
    echo "❌ Extracted package is missing resources/app.asar"
    exit 1
fi

if [ ! -f "$CLAUDE_ICON" ]; then
    echo "❌ Extracted package is missing 256x256 icon"
    exit 1
fi

# Clean and create build directory
BUILD_DIR="simple-build"
rm -rf "$BUILD_DIR"

echo ""
echo "📦 Initializing flatpak..."

# Initialize the build directory
flatpak build-init "$BUILD_DIR" \
    ${APP_ID} \
    org.freedesktop.Sdk \
    org.freedesktop.Platform \
    ${RUNTIME_VERSION} \
    --base=org.electronjs.Electron2.BaseApp \
    --base-version=${RUNTIME_VERSION}

echo ""
echo "📁 Setting up application files..."

# Create directory structure
mkdir -p "$BUILD_DIR/files/lib/claude-desktop"
mkdir -p "$BUILD_DIR/files/bin"
mkdir -p "$BUILD_DIR/files/share/applications"
mkdir -p "$BUILD_DIR/files/share/icons/hicolor/256x256/apps"
mkdir -p "$BUILD_DIR/files/share/metainfo"

# Copy bundled Electron and Claude resources
echo "  → Copying bundled Electron and Claude resources..."
cp -a "$CLAUDE_DIST/." "$BUILD_DIR/files/lib/claude-desktop/"
flatpak build "$BUILD_DIR" patch-desktop-filename /app/lib/claude-desktop/resources/app.asar
flatpak build "$BUILD_DIR" python3 - <<'PY'
import os
import shutil
import tempfile

import asarPy

asar_path = "/app/lib/claude-desktop/resources/app.asar"
extract_dir = tempfile.mktemp()
asarPy.extract_asar(asar_path, extract_dir)

wrapper_path = os.path.join(extract_dir, "frame-fix-wrapper.js")
with open(wrapper_path, "r", encoding="utf-8") as f:
    wrapper = f.read()

patches = [
    (
        """let popup = false;
          if (process.platform === 'linux') {""",
        """let popup = false;
          let linuxWindowIcon = null;
          if (process.platform === 'linux') {""",
    ),
    (
        """options = options || {};
            const originalFrame = options.frame;""",
        """options = options || {};
            const iconCandidates = [
              '/app/share/icons/hicolor/256x256/apps/com.anthropic.Claude.png',
            ];
            for (const iconPath of iconCandidates) {
              const image = result.nativeImage.createFromPath(iconPath);
              if (!image.isEmpty()) {
                linuxWindowIcon = image;
                console.log('[Frame Fix] Linux window icon:', iconPath);
                break;
              }
            }
            if (linuxWindowIcon && !options.icon) {
              options.icon = linuxWindowIcon;
            }
            const originalFrame = options.frame;""",
    ),
    (
        """super(options);

          if (process.platform === 'linux') {""",
        """super(options);

          if (process.platform === 'linux' && linuxWindowIcon && typeof this.setIcon === 'function') {
            this.setIcon(linuxWindowIcon);
          }

          if (process.platform === 'linux') {""",
    ),
    (
        """if (process.platform === 'linux') {
        result.app.on('web-contents-created', (_evt, wc) => {
          if (TITLEBAR_STYLE !== 'native') {""",
        """if (process.platform === 'linux') {
        result.app.on('web-contents-created', (_evt, wc) => {
          // Interactive cursor CSS is applied to every webContents because
          // Claude's main UI is hosted in a BrowserView, not the outer
          // BrowserWindow that receives LINUX_CSS.
          let interactiveCursorCssInserted = false;
          const injectInteractiveCursorCSS = () => {
            if (interactiveCursorCssInserted || wc.isDestroyed()) return;
            interactiveCursorCssInserted = true;
            wc.insertCSS(`
              :is(
                a[href],
                button:not(:disabled),
                select,
                summary,
                label[for],
                input[type="button"],
                input[type="submit"],
                input[type="reset"],
                [role="button"]:not([aria-disabled="true"]),
                [role="link"],
                [role="menuitem"],
                [role="tab"],
                [role="option"],
                [role="switch"],
                [role="checkbox"],
                [aria-haspopup]
              ) {
                cursor: pointer !important;
              }
              :is(button:disabled, [disabled], [aria-disabled="true"]) {
                cursor: not-allowed !important;
              }
              :is(
                input:not([type]),
                input[type="text"],
                input[type="search"],
                input[type="email"],
                input[type="password"],
                input[type="url"],
                input[type="number"],
                textarea,
                [contenteditable="true"]
              ) {
                cursor: text !important;
              }
            `).catch(() => {
              interactiveCursorCssInserted = false;
            });
          };
          wc.on('dom-ready', injectInteractiveCursorCSS);
          wc.on('did-finish-load', injectInteractiveCursorCSS);

          if (TITLEBAR_STYLE !== 'native') {""",
    ),
]

for needle, replacement in patches:
    if replacement in wrapper:
        continue
    if needle not in wrapper:
        raise SystemExit("failed to patch BrowserWindow icon: constructor pattern not found")
    wrapper = wrapper.replace(needle, replacement, 1)

with open(wrapper_path, "w", encoding="utf-8") as f:
    f.write(wrapper)

asarPy.pack_asar(extract_dir, asar_path)
shutil.rmtree(extract_dir)
PY

# Copy icon
echo "  → Copying icons..."
while IFS= read -r icon; do
	rel_icon="${icon#"$CLAUDE_ICON_ROOT"/}"
	icon_dir="${rel_icon%/claude-desktop.png}"
	mkdir -p "$BUILD_DIR/files/share/icons/hicolor/$icon_dir"
	cp "$icon" "$BUILD_DIR/files/share/icons/hicolor/$icon_dir/${APP_ID}.png"
done < <(find "$CLAUDE_ICON_ROOT" -path "*/apps/claude-desktop.png" -type f)

echo "  → Replacing tray template icons..."
copy_tray_icon() {
	local size="$1"
	local filename="$2"
	local icon="$CLAUDE_ICON_ROOT/$size/apps/claude-desktop.png"

	if [[ ! -f "$icon" ]]; then
		icon="$CLAUDE_ICON"
	fi

	cp "$icon" "$BUILD_DIR/files/lib/claude-desktop/resources/$filename"
}

copy_tray_icon 24x24 TrayIconTemplate.png
copy_tray_icon 24x24 TrayIconTemplate-Dark.png
copy_tray_icon 48x48 TrayIconTemplate@2x.png
copy_tray_icon 48x48 TrayIconTemplate-Dark@2x.png
copy_tray_icon 64x64 TrayIconTemplate@3x.png
copy_tray_icon 64x64 TrayIconTemplate-Dark@3x.png

# Create launcher script
echo "  → Creating launcher..."
cat > "$BUILD_DIR/files/bin/claude-desktop" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail

export TMPDIR="$XDG_RUNTIME_DIR/app/$FLATPAK_ID"
mkdir -p "$TMPDIR"

export ELECTRON_FORCE_IS_PACKAGED=true
export ELECTRON_USE_SYSTEM_TITLE_BAR=1
export CHROME_DESKTOP="$FLATPAK_ID.desktop"

electron_args=(
    --disable-features=CustomTitlebar
)

if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
    electron_args+=(--no-sandbox)
    if [[ "${CLAUDE_USE_WAYLAND:-}" == "1" ]]; then
        electron_args+=(
            --enable-features=UseOzonePlatform,WaylandWindowDecorations
            --ozone-platform=wayland
            --enable-wayland-ime
            --wayland-text-input-version=3
        )
        export GDK_BACKEND=wayland
    else
        electron_args+=(--ozone-platform=x11)
    fi
fi

cd /app/lib/claude-desktop
exec zypak-wrapper /app/lib/claude-desktop/electron "${electron_args[@]}" /app/lib/claude-desktop/resources/app.asar "$@"
EOF
chmod +x "$BUILD_DIR/files/bin/claude-desktop"

# Copy desktop file
echo "  → Installing desktop file..."
cp ${APP_ID}.desktop "$BUILD_DIR/files/share/applications/"

# Copy metainfo
echo "  → Installing metainfo..."
cp ${APP_ID}.metainfo.xml "$BUILD_DIR/files/share/metainfo/"

echo ""
echo "🔧 Finishing build..."

# Finish the flatpak with all permissions
flatpak build-finish "$BUILD_DIR" \
    --share=network \
    --share=ipc \
    --socket=x11 \
    --socket=wayland \
    --socket=pulseaudio \
    --socket=session-bus \
    --device=dri \
    --filesystem=home \
    --filesystem=xdg-config/claude:create \
    --talk-name=org.freedesktop.Notifications \
    --talk-name=org.kde.StatusNotifierWatcher \
    --talk-name=org.freedesktop.portal.FileChooser \
    --command=claude-desktop

# Export to repository
echo "📤 Exporting to repository..."
rm -rf repo
mkdir -p repo
flatpak build-export repo "$BUILD_DIR"

# Create bundle
echo "🎁 Creating bundle..."
flatpak build-bundle repo claude-desktop.flatpak ${APP_ID}

echo ""
echo "✅ Build complete!"
echo ""
echo "📦 Created: claude-desktop.flatpak"
echo "   Size: $(du -h claude-desktop.flatpak | cut -f1)"
echo ""
echo "To update your installation, run:"
echo "  flatpak update --user ${APP_ID}"
echo "  # or reinstall:"
echo "  flatpak uninstall --user ${APP_ID}"
echo "  flatpak install --user claude-desktop.flatpak"
echo ""
echo "To run:"
echo "  flatpak run ${APP_ID}"
echo ""
