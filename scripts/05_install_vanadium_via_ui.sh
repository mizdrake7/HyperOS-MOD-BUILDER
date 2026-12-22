#!/usr/bin/env bash
# Stage 05: Install GrapheneOS Vanadium WebView, Via Browser Global, Gboard (user app), and UI.zip sounds

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 05: Vanadium WebView, Via Browser, Gboard (User App) & UI Sounds"

INSTALL_VANADIUM="${INSTALL_VANADIUM:-true}"
INSTALL_VIA_BROWSER="${INSTALL_VIA_BROWSER:-true}"
VIA_APK_URL="${VIA_APK_URL:-}"
INSTALL_GBOARD_USER="${INSTALL_GBOARD_USER:-true}"
GBOARD_APK_URL="${GBOARD_APK_URL:-}"
INSTALL_UI_SOUNDS="${INSTALL_UI_SOUNDS:-true}"
UI_SOUNDS_ZIP_URL="${UI_SOUNDS_ZIP_URL:-}"

SYS_MNT="$(mount_ext4_rw_dir system)"
SYS_ROOT="$(resolve_sys_root "${SYS_MNT}")"
PRODUCT_MNT="$(mount_ext4_rw_dir product)"
MI_EXT_MNT="$(mount_ext4_rw_dir mi_ext 2>/dev/null || true)"
SYSTEM_EXT_MNT="$(mount_ext4_rw_dir system_ext 2>/dev/null || true)"

# Locate reference SELinux contexts from existing APKs
find_ref_apk_ctx() {
  local search_dir="$1"
  local ref
  ref="$(sudo find "${search_dir}" -maxdepth 3 -type f -name "*.apk" 2>/dev/null | head -n1 || true)"
  if [ -n "${ref}" ]; then
    get_selinux_ctx "${ref}" 2>/dev/null || echo "u:object_r:system_file:s0"
  else
    echo "u:object_r:system_file:s0"
  fi
}

PRODUCT_APP_CTX="$(find_ref_apk_ctx "${PRODUCT_MNT}/app")"
PRODUCT_OVERLAY_CTX="$(find_ref_apk_ctx "${PRODUCT_MNT}/overlay")"

detect_rom_versions "${SYS_ROOT}" "${PRODUCT_MNT}" "${MI_EXT_MNT}" "${SYSTEM_EXT_MNT}"

# Helper: extract arm64-v8a native .so libs only when extractNativeLibs != false
extract_arm64_libs() {
  local apk_path="$1"
  local dest_lib_dir="$2"
  local ctx="$3"
  # Avoid pipefail + SIGPIPE from `aapt | grep -q` by capturing output first
  local manifest_tree=""
  manifest_tree="$(aapt dump xmltree "${apk_path}" AndroidManifest.xml 2>/dev/null || true)"
  if printf '%s\n' "${manifest_tree}" | grep -qE 'extractNativeLibs.*0x0$'; then
    log_info "Skipping lib/ extraction for $(basename "${apk_path}") (extractNativeLibs=false)"
    sudo rm -rf "${dest_lib_dir%/arm64}" 2>/dev/null || true
    return 0
  fi
  local libs_list
  libs_list="$(unzip -Z1 "${apk_path}" 2>/dev/null | grep -E '^lib/arm64-v8a/.*\.so$' || true)"
  if [ -n "${libs_list}" ]; then
    local tmp_lib="${WORK_DIR}/tmp_libs_extract"
    rm -rf "${tmp_lib}"
    mkdir -p "${tmp_lib}"
    unzip -q -o "${apk_path}" "lib/arm64-v8a/*.so" -d "${tmp_lib}"
    sudo mkdir -p "${dest_lib_dir}"
    sudo chmod 0755 "${dest_lib_dir}"
    sudo chown 0:0 "${dest_lib_dir}"
    set_selinux_ctx "${dest_lib_dir}" "${ctx}"
    local so_file dst
    for so_file in "${tmp_lib}/lib/arm64-v8a/"*.so; do
      [ -e "${so_file}" ] || continue
      dst="${dest_lib_dir}/$(basename "${so_file}")"
      sudo cp -f "${so_file}" "${dst}"
      sudo chmod 0644 "${dst}"
      sudo chown 0:0 "${dst}"
      set_selinux_ctx "${dst}" "${ctx}"
    done
    rm -rf "${tmp_lib}"
  fi
}

# ==============================================================================
# 1. GrapheneOS Vanadium WebView + Dynamic-Signature Overlay
# ==============================================================================
install_vanadium_webview() {
  log_info "Installing GrapheneOS Vanadium WebView (Android ${ANDROID_RELEASE}, SDK ${ANDROID_SDK})..."

  # Remove stock WebView APKs
  local p_root sub_dir
  for p_root in "${SYS_ROOT}" "${PRODUCT_MNT}" "${MI_EXT_MNT}" "${SYSTEM_EXT_MNT}"; do
    [ -n "${p_root}" ] && [ -d "${p_root}" ] || continue
    for sub_dir in app priv-app product/app product/priv-app; do
      [ -d "${p_root}/${sub_dir}" ] || continue
      sudo find "${p_root}/${sub_dir}" -maxdepth 1 -type d \
        \( -name "WebViewGoogle*" -o -name "TrichromeLibrary*" -o -name "TrichromeWebView*" -o -name "AndroidSystemWebView*" \) \
        -exec rm -rf {} +
    done
  done

  local van_dl="${WORK_DIR}/vanadium_dl"
  rm -rf "${van_dl}"
  mkdir -p "${van_dl}"

  if [ -f "${PREBUILTS_DIR}/VanadiumWebView.apk" ]; then
    log_info "Using local prebuilt Vanadium APKs from ${PREBUILTS_DIR}..."
    cp -f "${PREBUILTS_DIR}/VanadiumWebView.apk" "${van_dl}/VanadiumWebView.apk"
    [ -f "${PREBUILTS_DIR}/VanadiumTrichromeLibrary.apk" ] && cp -f "${PREBUILTS_DIR}/VanadiumTrichromeLibrary.apk" "${van_dl}/VanadiumTrichromeLibrary.apk"
    [ -f "${PREBUILTS_DIR}/VanadiumConfig.apk" ] && cp -f "${PREBUILTS_DIR}/VanadiumConfig.apk" "${van_dl}/VanadiumConfig.apk"
  else
    [ "${OFFLINE_MODE:-false}" != "true" ] || die "OFFLINE_MODE=true and ${PREBUILTS_DIR}/VanadiumWebView.apk not found"
    # Resolve closest available arm64 branch in grapheneos/platform_external_vanadium for ANDROID_RELEASE (14-17)
    local proj_id="grapheneos%2Fplatform_external_vanadium"
    local default_branch branches_json ref_branch
    default_branch="$(curl -fsSL "https://gitlab.com/api/v4/projects/${proj_id}" | jq -r '.default_branch')"
    branches_json="$(curl -fsSL "https://gitlab.com/api/v4/projects/${proj_id}/repository/branches?per_page=100" || echo "[]")"

    ref_branch="$(python3 - "${ANDROID_RELEASE}" "${default_branch}" "${branches_json}" <<'PYEOF'
import json, re, sys
target_rel = int(sys.argv[1]) if sys.argv[1].isdigit() else 15
default_br = sys.argv[2]
branches = [b["name"] for b in json.loads(sys.argv[3])]

if str(target_rel) in branches:
    print(str(target_rel))
    sys.exit(0)

prefix_matches = sorted([b for b in branches if b.startswith(f"{target_rel}-")])
if prefix_matches:
    print(prefix_matches[-1])
    sys.exit(0)

numeric = []
for b in branches:
    m = re.match(r"^(\d+)(?:-|$)", b)
    if m:
        numeric.append((abs(int(m.group(1)) - target_rel), -int(m.group(1)), b))
if numeric:
    numeric.sort()
    print(numeric[0][2])
else:
    print(default_br)
PYEOF
)"
    [ -n "${ref_branch}" ] || ref_branch="${default_branch}"
    log_info "Matched Vanadium GitLab branch '${ref_branch}' for Android ${ANDROID_RELEASE} (default=${default_branch})"

    local tree_json
    tree_json="$(curl -fsSL "https://gitlab.com/api/v4/projects/${proj_id}/repository/tree?ref=${ref_branch}&path=prebuilt&recursive=true&per_page=100")"

    local webview_remote="" lib_remote="" cfg_remote=""
    if printf '%s' "${tree_json}" | jq -e '.[] | select(.path == "prebuilt/arm64/TrichromeWebView.apk")' >/dev/null 2>&1; then
      webview_remote="prebuilt/arm64/TrichromeWebView.apk"
      lib_remote="prebuilt/arm64/TrichromeLibrary.apk"
    elif printf '%s' "${tree_json}" | jq -e '.[] | select(.path == "prebuilt/arm64/VanadiumWebView.apk")' >/dev/null 2>&1; then
      webview_remote="prebuilt/arm64/VanadiumWebView.apk"
    elif printf '%s' "${tree_json}" | jq -e '.[] | select(.path == "prebuilt/arm64-multilib/VanadiumWebView.apk")' >/dev/null 2>&1; then
      webview_remote="prebuilt/arm64-multilib/VanadiumWebView.apk"
    else
      die "Could not locate arm64 Vanadium WebView APK in grapheneos/platform_external_vanadium (${ref_branch})"
    fi

    if printf '%s' "${tree_json}" | jq -e '.[] | select(.path == "prebuilt/VanadiumConfig.apk")' >/dev/null 2>&1; then
      cfg_remote="prebuilt/VanadiumConfig.apk"
    fi

    download_file "https://gitlab.com/grapheneos/platform_external_vanadium/-/raw/${ref_branch}/${webview_remote}" "${van_dl}/VanadiumWebView.apk"
    [ -n "${lib_remote}" ] && download_file "https://gitlab.com/grapheneos/platform_external_vanadium/-/raw/${ref_branch}/${lib_remote}" "${van_dl}/VanadiumTrichromeLibrary.apk"
    [ -n "${cfg_remote}" ] && download_file "https://gitlab.com/grapheneos/platform_external_vanadium/-/raw/${ref_branch}/${cfg_remote}" "${van_dl}/VanadiumConfig.apk"
  fi

  apksigner verify "${van_dl}/VanadiumWebView.apk" >/dev/null || die "VanadiumWebView.apk signature verification failed"

  local wv_dir="${PRODUCT_MNT}/app/VanadiumWebView"
  sudo mkdir -p "${wv_dir}"
  sudo chmod 0755 "${wv_dir}"
  sudo chown 0:0 "${wv_dir}"
  set_selinux_ctx "${wv_dir}" "${PRODUCT_APP_CTX}"
  sudo cp -f "${van_dl}/VanadiumWebView.apk" "${wv_dir}/VanadiumWebView.apk"
  sudo chmod 0644 "${wv_dir}/VanadiumWebView.apk"
  sudo chown 0:0 "${wv_dir}/VanadiumWebView.apk"
  set_selinux_ctx "${wv_dir}/VanadiumWebView.apk" "${PRODUCT_APP_CTX}"
  extract_arm64_libs "${van_dl}/VanadiumWebView.apk" "${wv_dir}/lib/arm64" "${PRODUCT_APP_CTX}"

  if [ -f "${van_dl}/VanadiumTrichromeLibrary.apk" ]; then
    local lib_dir="${PRODUCT_MNT}/app/VanadiumTrichromeLibrary"
    sudo mkdir -p "${lib_dir}"
    sudo chmod 0755 "${lib_dir}"
    sudo chown 0:0 "${lib_dir}"
    set_selinux_ctx "${lib_dir}" "${PRODUCT_APP_CTX}"
    sudo cp -f "${van_dl}/VanadiumTrichromeLibrary.apk" "${lib_dir}/VanadiumTrichromeLibrary.apk"
    sudo chmod 0644 "${lib_dir}/VanadiumTrichromeLibrary.apk"
    sudo chown 0:0 "${lib_dir}/VanadiumTrichromeLibrary.apk"
    set_selinux_ctx "${lib_dir}/VanadiumTrichromeLibrary.apk" "${PRODUCT_APP_CTX}"
  fi

  if [ -f "${van_dl}/VanadiumConfig.apk" ]; then
    local cfg_dir="${PRODUCT_MNT}/app/VanadiumConfig"
    sudo mkdir -p "${cfg_dir}"
    sudo chmod 0755 "${cfg_dir}"
    sudo chown 0:0 "${cfg_dir}"
    set_selinux_ctx "${cfg_dir}" "${PRODUCT_APP_CTX}"
    sudo cp -f "${van_dl}/VanadiumConfig.apk" "${cfg_dir}/VanadiumConfig.apk"
    sudo chmod 0644 "${cfg_dir}/VanadiumConfig.apk"
    sudo chown 0:0 "${cfg_dir}/VanadiumConfig.apk"
    set_selinux_ctx "${cfg_dir}/VanadiumConfig.apk" "${PRODUCT_APP_CTX}"
  fi

  # Dynamically extract exact Base64 DER signing certificate from VanadiumWebView.apk
  local van_sig_b64
  van_sig_b64="$(python3 - "${van_dl}/VanadiumWebView.apk" <<'PYEOF'
import base64, hashlib, struct, subprocess, sys, zipfile

apk_path = sys.argv[1]

def extract_from_sig_block(path):
    with open(path, "rb") as f:
        data = f.read()
    eocd = data.rfind(b"PK\x05\x06")
    if eocd < 0:
        return None
    cd_offset = struct.unpack_from("<I", data, eocd + 16)[0]
    if cd_offset < 24 or data[cd_offset - 16:cd_offset] != b"APK Sig Block 42":
        return None
    block_size = struct.unpack_from("<Q", data, cd_offset - 24)[0]
    pos = cd_offset - block_size - 8 + 8
    end = cd_offset - 24
    certs = []
    while pos + 12 <= end:
        pair_len = struct.unpack_from("<Q", data, pos)[0]
        pair_id = struct.unpack_from("<I", data, pos + 8)[0]
        val = data[pos + 12:pos + 8 + pair_len]
        pos += 8 + pair_len
        if pair_id in (0x7109871a, 0xf05368c0, 0x1b93ad61):  # v2, v3, v3.1
            # Signers length-prefixed sequence -> first signer -> signed_data -> digests, certificates
            _, s_len = 0, struct.unpack_from("<I", val, 0)[0]
            signer = val[8:8 + struct.unpack_from("<I", val, 4)[0]]
            sd_len = struct.unpack_from("<I", signer, 0)[0]
            sd = signer[4:4 + sd_len]
            p = 0
            digests_len = struct.unpack_from("<I", sd, p)[0]
            p += 4 + digests_len
            certs_len = struct.unpack_from("<I", sd, p)[0]
            p += 4
            c_end = p + certs_len
            while p + 4 <= c_end:
                clen = struct.unpack_from("<I", sd, p)[0]
                p += 4
                certs.append(sd[p:p + clen])
                p += clen
    return certs[0] if certs else None

der = extract_from_sig_block(apk_path)
if not der:
    with zipfile.ZipFile(apk_path) as z:
        for name in z.namelist():
            if name.startswith("META-INF/") and name.endswith((".RSA", ".DSA", ".EC")):
                p7 = z.read(name)
                pem = subprocess.check_output(
                    ["openssl", "pkcs7", "-inform", "DER", "-print_certs"],
                    input=p7, stderr=subprocess.DEVNULL
                )
                der = subprocess.check_output(
                    ["openssl", "x509", "-outform", "DER"],
                    input=pem, stderr=subprocess.DEVNULL
                )
                break
if not der:
    raise SystemExit("Failed to extract DER certificate from VanadiumWebView.apk")

print(base64.b64encode(der).decode("ascii"))
PYEOF
)"
  [ -n "${van_sig_b64}" ] || die "Extracted empty Vanadium signing certificate"

  local van_pkg
  van_pkg="$(aapt dump badging "${van_dl}/VanadiumWebView.apk" | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -n1)"
  [ -n "${van_pkg}" ] || van_pkg="app.vanadium.webview"
  log_info "Vanadium WebView package=${van_pkg}, dynamic cert extracted (${#van_sig_b64} b64 chars)"

  # Build, zipalign, and sign VanadiumWebViewOverlay.apk
  local ov_src="${WORK_DIR}/vanadium_overlay_src"
  rm -rf "${ov_src}"
  mkdir -p "${ov_src}/res/xml"

  cat > "${ov_src}/AndroidManifest.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="app.vanadium.webview.overlay">
    <uses-sdk android:minSdkVersion="30" android:targetSdkVersion="${ANDROID_SDK}" />
    <application android:hasCode="false" />
    <overlay
        android:targetPackage="android"
        android:isStatic="true"
        android:priority="999" />
</manifest>
EOF

  cat > "${ov_src}/res/xml/config_webview_packages.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<webviewproviders>
    <webviewprovider
        description="Vanadium WebView"
        packageName="${van_pkg}"
        availableByDefault="true"
        isFallback="false">
        <signature>${van_sig_b64}</signature>
    </webviewprovider>
    <webviewprovider
        description="Android System WebView"
        packageName="com.google.android.webview"
        availableByDefault="false"
        isFallback="false" />
</webviewproviders>
EOF

  # Build via apktool 3.0.3 using detected ANDROID_SDK as targetSdkVersion
  cat > "${ov_src}/apktool.yml" <<EOF
version: 3.0.3
apkFileName: unsigned.apk
isFrameworkApk: false
usesFramework:
  ids:
  - 1
sdkInfo:
  minSdkVersion: 30
  targetSdkVersion: ${ANDROID_SDK}
doNotCompress:
- arsc
EOF

  apktool b "${ov_src}" -o "${ov_src}/unsigned.apk" >/dev/null
  zipalign -p -f 4 "${ov_src}/unsigned.apk" "${ov_src}/aligned.apk"

  keytool -genkeypair -noprompt -keystore "${ov_src}/overlay.p12" -storetype PKCS12 \
    -storepass android -alias overlay -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=VanadiumOverlay, O=Builder, C=US" >/dev/null 2>&1
  apksigner sign --ks "${ov_src}/overlay.p12" --ks-pass pass:android \
    --out "${ov_src}/VanadiumWebViewOverlay.apk" "${ov_src}/aligned.apk"
  apksigner verify "${ov_src}/VanadiumWebViewOverlay.apk" >/dev/null

  sudo mkdir -p "${PRODUCT_MNT}/overlay"
  sudo cp -f "${ov_src}/VanadiumWebViewOverlay.apk" "${PRODUCT_MNT}/overlay/VanadiumWebViewOverlay.apk"
  sudo chmod 0644 "${PRODUCT_MNT}/overlay/VanadiumWebViewOverlay.apk"
  sudo chown 0:0 "${PRODUCT_MNT}/overlay/VanadiumWebViewOverlay.apk"
  set_selinux_ctx "${PRODUCT_MNT}/overlay/VanadiumWebViewOverlay.apk" "${PRODUCT_OVERLAY_CTX}"

  rm -rf "${van_dl}" "${ov_src}"
  log_info "Vanadium WebView + VanadiumWebViewOverlay.apk installed."
}

# ==============================================================================
# 2. Via Browser Global (mark.via.gp) Replacing Chrome & Mi Browser
# ==============================================================================
install_via_browser() {
  log_info "Installing Via Browser Global (mark.via.gp)..."

  local p_root sub_dir
  for p_root in "${SYS_ROOT}" "${PRODUCT_MNT}" "${MI_EXT_MNT}" "${SYSTEM_EXT_MNT}"; do
    [ -n "${p_root}" ] && [ -d "${p_root}" ] || continue
    for sub_dir in app priv-app data-app product/app product/priv-app product/data-app; do
      [ -d "${p_root}/${sub_dir}" ] || continue
      sudo find "${p_root}/${sub_dir}" -maxdepth 1 -type d \
        \( -name "Chrome*" -o -name "MiBrowser*" -o -name "Browser" \) \
        -exec rm -rf {} +
    done
  done

  local via_apk="${WORK_DIR}/ViaBrowser.apk"
  rm -f "${via_apk}"
  if [ -n "${VIA_APK_URL}" ]; then
    download_file "${VIA_APK_URL}" "${via_apk}" "curl"
  elif [ -f "${PREBUILTS_DIR}/Via.apk" ]; then
    cp -f "${PREBUILTS_DIR}/Via.apk" "${via_apk}"
  else
    local resolved_via=""
    resolved_via="$(curl -fsSL -A "Mozilla/5.0" --connect-timeout 10 --max-time 20 "https://viayoo.com/en/" \
      | grep -oiE 'https://[^"'\'' ]+\.apk' | head -n1 || true)"
    [ -n "${resolved_via}" ] || resolved_via="https://res.viayoo.com/v1/via-release.apk"
    log_info "Resolved Via Browser Global APK URL: ${resolved_via}"
    if ! curl -fsSL --connect-timeout 10 --max-time 30 --speed-limit 15000 --speed-time 10 \
         -A "Mozilla/5.0" -o "${via_apk}" "${resolved_via}"; then
      log_warn "Official viayoo origin throttled/timed out; falling back to mark.via.gp mirror..."
      rm -f "${via_apk}"
      download_file "https://d.apkpure.com/b/APK/mark.via.gp?version=latest" "${via_apk}" "curl"
    fi
  fi

  local via_pkg
  via_pkg="$(aapt dump badging "${via_apk}" | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -n1)"
  case "${via_pkg}" in
    mark.via.gp|mark.via) ;;
    *) die "Unexpected Via Browser package name '${via_pkg}' (expected mark.via.gp or mark.via)" ;;
  esac
  apksigner verify "${via_apk}" >/dev/null || die "Via Browser APK signature verification failed"

  local via_dir="${PRODUCT_MNT}/app/ViaBrowser"
  sudo mkdir -p "${via_dir}"
  sudo chmod 0755 "${via_dir}"
  sudo chown 0:0 "${via_dir}"
  set_selinux_ctx "${via_dir}" "${PRODUCT_APP_CTX}"
  sudo cp -f "${via_apk}" "${via_dir}/ViaBrowser.apk"
  sudo chmod 0644 "${via_dir}/ViaBrowser.apk"
  sudo chown 0:0 "${via_dir}/ViaBrowser.apk"
  set_selinux_ctx "${via_dir}/ViaBrowser.apk" "${PRODUCT_APP_CTX}"
  extract_arm64_libs "${via_apk}" "${via_dir}/lib/arm64" "${PRODUCT_APP_CTX}"

  rm -f "${via_apk}"
  log_info "Via Browser (${via_pkg}) installed to product/app/ViaBrowser/ViaBrowser.apk."
}

# ==============================================================================
# 3. Latest Gboard APK Installed as User App (data-app)
# ==============================================================================
install_gboard_user_app() {
  log_info "Installing latest Gboard APK as user app (product/data-app/Gboard)..."

  local gboard_apk="${WORK_DIR}/Gboard.apk"
  rm -f "${gboard_apk}"
  if [ -n "${GBOARD_APK_URL}" ]; then
    download_file "${GBOARD_APK_URL}" "${gboard_apk}" "curl"
  elif [ -f "${PREBUILTS_DIR}/Gboard.apk" ]; then
    cp -f "${PREBUILTS_DIR}/Gboard.apk" "${gboard_apk}"
  else
    local default_gboard_url="https://d.apkpure.com/b/APK/com.google.android.inputmethod.latin?version=latest"
    log_info "Downloading latest Gboard arm64 APK from ${default_gboard_url}..."
    download_file "${default_gboard_url}" "${gboard_apk}" "curl"
  fi

  local gb_pkg
  gb_pkg="$(aapt dump badging "${gboard_apk}" | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -n1)"
  [ "${gb_pkg}" = "com.google.android.inputmethod.latin" ] \
    || die "Downloaded Gboard APK package mismatch: '${gb_pkg}'"
  apksigner verify "${gboard_apk}" >/dev/null || die "Gboard APK signature verification failed"

  local gb_dir="${PRODUCT_MNT}/data-app/Gboard"
  sudo mkdir -p "${PRODUCT_MNT}/data-app" "${gb_dir}"
  sudo chmod 0755 "${PRODUCT_MNT}/data-app" "${gb_dir}"
  sudo chown 0:0 "${PRODUCT_MNT}/data-app" "${gb_dir}"
  set_selinux_ctx "${PRODUCT_MNT}/data-app" "${PRODUCT_APP_CTX}"
  set_selinux_ctx "${gb_dir}" "${PRODUCT_APP_CTX}"
  sudo cp -f "${gboard_apk}" "${gb_dir}/Gboard.apk"
  sudo chmod 0644 "${gb_dir}/Gboard.apk"
  sudo chown 0:0 "${gb_dir}/Gboard.apk"
  set_selinux_ctx "${gb_dir}/Gboard.apk" "${PRODUCT_APP_CTX}"
  extract_arm64_libs "${gboard_apk}" "${gb_dir}/lib/arm64" "${PRODUCT_APP_CTX}"

  rm -f "${gboard_apk}"
  log_info "Latest Gboard (${gb_pkg}) installed as user app in product/data-app/Gboard/Gboard.apk."
}

# ==============================================================================
# 4. Custom UI Sounds Replacement (UI.zip)
# ==============================================================================
install_ui_sounds() {
  log_info "Integrating custom UI sounds from UI.zip..."
  local ui_zip="${WORK_DIR}/UI.zip"
  local ui_report="${REPORT_DIR}/ui_sounds_report.txt"
  rm -f "${ui_zip}"

  resolve_asset "${UI_SOUNDS_ZIP_URL}" "UI.zip" "${ui_zip}" "*UI*.zip" \
    || die "install_ui_sounds=true but no UI.zip found via ui_sounds_zip_url, ./UI.zip, or ./prebuilts/UI.zip"

  local ui_ext="${WORK_DIR}/ui_sounds_extract"
  rm -rf "${ui_ext}"
  mkdir -p "${ui_ext}"
  if ! unzip -q -o "${ui_zip}" -d "${ui_ext}" 2>/dev/null; then
    log_warn "unzip rejected overlapped zip entries in UI.zip; extracting safely via Python zipfile..."
    rm -rf "${ui_ext}"
    mkdir -p "${ui_ext}"
    python3 - "${ui_zip}" "${ui_ext}" <<'PYEOF'
import os, sys, zipfile
zpath, out_dir = sys.argv[1], os.path.abspath(sys.argv[2])
with zipfile.ZipFile(zpath) as z:
    for info in z.infolist():
        if info.is_dir():
            continue
        target = os.path.abspath(os.path.join(out_dir, info.filename))
        if not target.startswith(out_dir + os.sep):
            raise SystemExit(f"Unsafe zip path: {info.filename}")
    z.extractall(out_dir)
PYEOF
  fi

  # Discover active media/audio/ui directories across all mounted partitions
  local ui_dirs=()
  local cand
  for cand in \
    "${MI_EXT_MNT}/product/media/audio/ui" \
    "${MI_EXT_MNT}/media/audio/ui" \
    "${PRODUCT_MNT}/media/audio/ui" \
    "${SYSTEM_EXT_MNT}/media/audio/ui" \
    "${SYS_ROOT}/media/audio/ui"; do
    [ -n "${cand}" ] && [ -d "${cand}" ] && ui_dirs+=("${cand}")
  done
  if [ "${#ui_dirs[@]}" -eq 0 ]; then
    sudo mkdir -p "${PRODUCT_MNT}/media/audio/ui"
    sudo chmod 0755 "${PRODUCT_MNT}/media/audio/ui"
    sudo chown 0:0 "${PRODUCT_MNT}/media/audio/ui"
    set_selinux_ctx "${PRODUCT_MNT}/media/audio/ui" "u:object_r:system_file:s0"
    ui_dirs+=("${PRODUCT_MNT}/media/audio/ui")
  fi

  sudo python3 - "${ui_ext}" "${ui_report}" "${ui_dirs[@]}" <<'PYEOF'
import os, shutil, subprocess, sys

src_root = sys.argv[1]
report_path = sys.argv[2]
ui_dirs = sys.argv[3:]

VALID_EXTS = {".ogg", ".wav", ".mp3", ".m4a", ".flac"}
SUBAUDIO_CATS = ("notifications", "ringtones", "alarms")

# Collect valid audio files from extracted UI.zip
ui_files = []
extra_audio = []  # (cat, filepath)

for dp, dirnames, filenames in os.walk(src_root):
    # Ignore __MACOSX
    dirnames[:] = [d for d in dirnames if d != "__MACOSX"]
    rel_dp = os.path.relpath(dp, src_root).replace("\\", "/")
    parts = [p.lower() for p in rel_dp.split("/") if p and p != "."]
    for fn in sorted(filenames):
        if fn.startswith(".") or fn in ("Thumbs.db", ".DS_Store"):
            continue
        ext = os.path.splitext(fn)[1].lower()
        if ext not in VALID_EXTS:
            continue
        full = os.path.join(dp, fn)
        if os.path.getsize(full) == 0:
            raise SystemExit(f"Zero-byte audio file in UI.zip: {full}")
        matched_cat = None
        for cat in SUBAUDIO_CATS:
            if cat in parts:
                matched_cat = cat
                break
        if matched_cat:
            extra_audio.append((matched_cat, full))
        else:
            ui_files.append(full)

if not ui_files and not extra_audio:
    raise SystemExit("UI.zip contained no valid audio files (.ogg/.wav/.mp3/.m4a/.flac)")

def get_ref_ctx(directory):
    for fn in os.listdir(directory):
        fp = os.path.join(directory, fn)
        if os.path.isfile(fp) and os.path.splitext(fn)[1].lower() in VALID_EXTS:
            try:
                val = os.getxattr(fp, "security.selinux")
                if val and b"unlabeled" not in val:
                    return val
            except OSError:
                pass
    return b"u:object_r:system_file:s0\x00"

def stamp_audio(dst, ctx_bytes):
    os.chown(dst, 0, 0)
    os.chmod(dst, 0o644)
    os.setxattr(dst, "security.selinux", ctx_bytes)
    out = subprocess.check_output(["file", "-b", dst], text=True).strip()
    if os.path.getsize(dst) == 0 or ("empty" in out.lower()):
        raise SystemExit(f"Invalid audio output: {dst} ({out})")
    got = os.getxattr(dst, "security.selinux")
    if not got or b"unlabeled" in got:
        raise SystemExit(f"Invalid SELinux context on {dst}")

dir_ctx = {d: get_ref_ctx(d) for d in ui_dirs}
replaced_logs = []
added_logs = []

for src in ui_files:
    bn = os.path.basename(src)
    stem = os.path.splitext(bn)[0]
    matched_any = False
    for d in ui_dirs:
        existing = [f for f in os.listdir(d) if os.path.splitext(f)[0] == stem]
        if existing:
            matched_any = True
            for old in existing:
                os.remove(os.path.join(d, old))
            dst = os.path.join(d, bn)
            shutil.copy2(src, dst)
            stamp_audio(dst, dir_ctx[d])
            replaced_logs.append(f"REPLACED {dst} (was {', '.join(existing)})")
    if not matched_any:
        target_dir = ui_dirs[0]  # highest priority: mi_ext -> product -> system
        dst = os.path.join(target_dir, bn)
        shutil.copy2(src, dst)
        stamp_audio(dst, dir_ctx[target_dir])
        added_logs.append(f"ADDED {dst}")

# Optional notifications/ringtones/alarms
for cat, src in extra_audio:
    bn = os.path.basename(src)
    stem = os.path.splitext(bn)[0]
    base_audio = os.path.dirname(ui_dirs[0])
    cat_dir = os.path.join(base_audio, cat)
    os.makedirs(cat_dir, exist_ok=True)
    os.chown(cat_dir, 0, 0)
    os.chmod(cat_dir, 0o755)
    ctx = get_ref_ctx(cat_dir)
    for old in [f for f in os.listdir(cat_dir) if os.path.splitext(f)[0] == stem]:
        os.remove(os.path.join(cat_dir, old))
    dst = os.path.join(cat_dir, bn)
    shutil.copy2(src, dst)
    stamp_audio(dst, ctx)
    added_logs.append(f"EXTRA({cat}) {dst}")

with open(report_path, "w", encoding="utf-8") as rf:
    rf.write(f"UI sound directories scanned: {', '.join(ui_dirs)}\n")
    rf.write(f"Total UI audio files in UI.zip: {len(ui_files)} (+{len(extra_audio)} extra)\n")
    rf.write(f"Replaced: {len(replaced_logs)}, Added new: {len(added_logs)}\n\n")
    for line in replaced_logs + added_logs:
        rf.write(line + "\n")
print(f"UI sounds applied: {len(replaced_logs)} replaced, {len(added_logs)} added")
PYEOF

  rm -rf "${ui_ext}" "${ui_zip}"
}

[ "${INSTALL_VANADIUM}" = "true" ] && install_vanadium_webview
[ "${INSTALL_VIA_BROWSER}" = "true" ] && install_via_browser
[ "${INSTALL_GBOARD_USER}" = "true" ] && install_gboard_user_app
[ "${INSTALL_UI_SOUNDS}" = "true" ] && install_ui_sounds

log_info "Stage 05 complete."
