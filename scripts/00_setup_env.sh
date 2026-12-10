#!/usr/bin/env bash
# Stage 00: Runner disk cleanup, Ubuntu 26.04 apt toolchain, and external Android binaries

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
log_stage "Stage 00: Environment & Toolchain Setup (Ubuntu 26.04)"
print_disk_space "Before cleanup"

if [ "${GITHUB_ACTIONS:-false}" = "true" ]; then
  log_info "GitHub Actions detected: reclaiming runner disk space..."
  sudo rm -rf /usr/share/dotnet /opt/ghc /usr/local/lib/android /opt/hostedtoolcache/CodeQL || true
  if command -v docker >/dev/null 2>&1; then
    sudo docker system prune -af >/dev/null 2>&1 || true
  fi
  print_disk_space "After runner cleanup"
fi

log_info "Checking Ubuntu 26.04 apt packages..."
REQUIRED_APT_PKGS=(
  erofs-utils e2fsprogs android-sdk-libsparse-utils apksigner aapt zipalign
  attr aria2 zstd jq xmlstarlet cpio lz4 xz-utils
  unzip zip file kmod python3 python3-pip curl wget git
  ca-certificates shellcheck build-essential clang lld libssl-dev
  zlib1g-dev libzstd-dev libprotobuf-dev protobuf-compiler
)
if ! command -v java >/dev/null 2>&1 || ! command -v keytool >/dev/null 2>&1; then
  REQUIRED_APT_PKGS+=(default-jdk-headless)
fi
MISSING_PKGS=()
for pkg in "${REQUIRED_APT_PKGS[@]}"; do
  if ! dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null | grep -q "install ok installed"; then
    MISSING_PKGS+=("${pkg}")
  fi
done
if ! command -v 7z >/dev/null 2>&1 && ! command -v 7za >/dev/null 2>&1; then
  MISSING_PKGS+=(p7zip-full)
fi

if [ "${#MISSING_PKGS[@]}" -eq 0 ]; then
  log_info "All required Ubuntu 26.04 apt packages are already installed."
elif [ "${OFFLINE_MODE:-false}" = "true" ]; then
  die "OFFLINE_MODE=true and missing required apt packages: ${MISSING_PKGS[*]}"
else
  log_info "Installing missing Ubuntu 26.04 apt packages: ${MISSING_PKGS[*]}"
  export DEBIAN_FRONTEND=noninteractive
  APT_OPTS=(
    -o Acquire::http::Timeout=30
    -o Acquire::https::Timeout=30
    -o Acquire::Retries=5
    -o Acquire::ForceIPv4=true
  )
  install_apt_pkgs() {
    sudo -E apt-get "${APT_OPTS[@]}" update -qq
    sudo -E apt-get "${APT_OPTS[@]}" install -y --no-install-recommends "${MISSING_PKGS[@]}"
  }
  if ! install_apt_pkgs; then
    log_warn "Primary apt mirror stalled or failed; switching azure.archive.ubuntu.com -> archive.ubuntu.com and retrying..."
    sudo sed -i 's|https\?://azure\.archive\.ubuntu\.com/ubuntu|http://archive.ubuntu.com/ubuntu|g' \
      /etc/apt/sources.list /etc/apt/sources.list.d/* /etc/apt/apt-mirrors.txt 2>/dev/null || true
    install_apt_pkgs
  fi
fi

TOOLS_BIN="${TOOLS_DIR}/bin"
TOOLS_LIB="${TOOLS_DIR}/lib"
mkdir -p "${TOOLS_BIN}" "${TOOLS_LIB}"

if [ -n "${GITHUB_PATH:-}" ]; then
  echo "${TOOLS_BIN}" >> "${GITHUB_PATH}"
fi
export PATH="${TOOLS_BIN}:${PATH}"

check_lp_bin() {
  local bin="$1" rc=0
  "${bin}" --help >/dev/null 2>&1 || rc=$?
  # AOSP partition tools exit 0 or 64 (EX_USAGE) on --help; never >=126 (crash/missing)
  if [ "${rc}" -ne 0 ] && [ "${rc}" -ne 64 ]; then
    return 1
  fi
  return 0
}

# 1) lpunpack, lpmake, lpdump (compile cleanly from LonelyFool/lpunpack_and_lpmake if absent)
install_lp_tools() {
  if [ -x "${TOOLS_BIN}/lpdump" ] && [ -x "${TOOLS_BIN}/lpmake" ] && [ -x "${TOOLS_BIN}/lpunpack" ]; then
    if check_lp_bin "${TOOLS_BIN}/lpdump" && check_lp_bin "${TOOLS_BIN}/lpmake" && check_lp_bin "${TOOLS_BIN}/lpunpack"; then
      log_info "lpunpack/lpmake/lpdump already present in ${TOOLS_BIN}"
      return 0
    fi
  fi

  local lp_src="${WORK_DIR}/src_lptools"
  rm -rf "${lp_src}"
  log_info "Cloning and building lpunpack/lpmake/lpdump from LonelyFool/lpunpack_and_lpmake..."
  git clone --depth=1 https://github.com/LonelyFool/lpunpack_and_lpmake.git "${lp_src}"

  # Ensure modern GCC 15 / Clang 21 on Ubuntu 26.04 compiles C++17 sources cleanly
  # and links dynamically against system glibc/libstdc++ (static glibc segfaults in lpmake)
  python3 - "${lp_src}" <<'PYEOF'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
make_sh = root / "make.sh"
text = make_sh.read_text()
text = text.replace("-std=c++17", "-std=c++17 -include cstdint -include algorithm")
text = text.replace("-static", "")
# Avoid clang failing on quoted empty CFLAGS if unset
text = text.replace('"$CFLAGS"', '${CFLAGS}')
make_sh.write_text(text)

# Fix upstream typo in lpmake.cc where --help mapped to Option::kOutput (null optarg segfault)
lpmake_cc = root / "partition_tools" / "lpmake.cc"
if lpmake_cc.is_file():
    lm_txt = lpmake_cc.read_text()
    lm_txt = lm_txt.replace(
        '{ "help", no_argument, nullptr, (int)Option::kOutput }',
        '{ "help", no_argument, nullptr, (int)Option::kHelp }'
    )
    lpmake_cc.write_text(lm_txt)
PYEOF

  (
    cd "${lp_src}"
    export HOSTTYPE
    HOSTTYPE="$(uname -m)"
    bash ./make.sh
  )

  local bin_name found_bin
  for bin_name in lpdump lpmake lpunpack; do
    found_bin="$(find "${lp_src}" -type f -name "${bin_name}" -executable | head -n1 || true)"
    [ -n "${found_bin}" ] || die "Failed to build ${bin_name} from lpunpack_and_lpmake"
    cp -f "${found_bin}" "${TOOLS_BIN}/${bin_name}"
    chmod +x "${TOOLS_BIN}/${bin_name}"
  done
  rm -rf "${lp_src}"
}

# 2) magiskboot from latest topjohnwu/Magisk release
install_magiskboot() {
  if [ -x "${TOOLS_BIN}/magiskboot" ]; then
    local mb_out
    mb_out="$("${TOOLS_BIN}/magiskboot" --help 2>&1 || true)"
    if printf '%s' "${mb_out}" | grep -q "MagiskBoot"; then
      log_info "magiskboot already present in ${TOOLS_BIN}"
      return 0
    fi
  fi
  [ "${OFFLINE_MODE:-false}" != "true" ] || die "OFFLINE_MODE=true and magiskboot missing from ${TOOLS_BIN}"
  log_info "Fetching latest magiskboot from topjohnwu/Magisk..."
  local magisk_url tmp_apk
  magisk_url="$(curl -fsSL "https://api.github.com/repos/topjohnwu/Magisk/releases/latest" \
    | jq -r '.assets[] | select(.name | test("^Magisk-v.*\\.apk$")) | .browser_download_url' | head -n1)"
  [ -n "${magisk_url}" ] || die "Unable to resolve Magisk APK download URL"
  tmp_apk="${WORK_DIR}/magisk_latest.apk"
  download_file "${magisk_url}" "${tmp_apk}"
  unzip -p "${tmp_apk}" "lib/x86_64/libmagiskboot.so" > "${TOOLS_BIN}/magiskboot"
  chmod +x "${TOOLS_BIN}/magiskboot"
  rm -f "${tmp_apk}"
}

# 3) avbtool from AOSP main
install_avbtool() {
  if [ -x "${TOOLS_BIN}/avbtool" ] && python3 "${TOOLS_BIN}/avbtool" version >/dev/null 2>&1; then
    log_info "avbtool already present in ${TOOLS_BIN}"
    return 0
  fi
  log_info "Fetching avbtool.py from AOSP external/avb..."
  curl -fsSL "https://android.googlesource.com/platform/external/avb/+/refs/heads/main/avbtool.py?format=TEXT" \
    | base64 -d > "${TOOLS_BIN}/avbtool"
  chmod +x "${TOOLS_BIN}/avbtool"
}

# 4) Latest Apktool (never apt's outdated 2.7.0)
install_apktool() {
  if [ -x "${TOOLS_BIN}/apktool" ] && "${TOOLS_BIN}/apktool" --version >/dev/null 2>&1; then
    log_info "apktool already present in ${TOOLS_BIN}"
    return 0
  fi
  log_info "Fetching latest Apktool from iBotPeaches/Apktool..."
  local apktool_url
  apktool_url="$(curl -fsSL "https://api.github.com/repos/iBotPeaches/Apktool/releases/latest" \
    | jq -r '.assets[] | select(.name | test("^apktool_.*\\.jar$")) | .browser_download_url' | head -n1)"
  [ -n "${apktool_url}" ] || die "Unable to resolve latest Apktool JAR URL"
  download_file "${apktool_url}" "${TOOLS_LIB}/apktool.jar"
  cat > "${TOOLS_BIN}/apktool" <<EOF
#!/usr/bin/env bash
exec java -Xmx2048m -jar "${TOOLS_LIB}/apktool.jar" "\$@"
EOF
  chmod +x "${TOOLS_BIN}/apktool"
}

# 5) Latest smali / baksmali
install_smali_baksmali() {
  if [ -x "${TOOLS_BIN}/smali" ] && [ -x "${TOOLS_BIN}/baksmali" ] \
     && "${TOOLS_BIN}/smali" --version >/dev/null 2>&1 \
     && "${TOOLS_BIN}/baksmali" --version >/dev/null 2>&1; then
    log_info "smali/baksmali already present in ${TOOLS_BIN}"
    return 0
  fi
  log_info "Fetching latest smali & baksmali JARs..."
  local json smali_url baksmali_url
  json="$(curl -fsSL "https://api.github.com/repos/baksmali/smali/releases/latest" || true)"
  if [ -z "${json}" ] || [ "$(printf '%s' "${json}" | jq -r '.assets | length // 0')" -eq 0 ]; then
    json="$(curl -fsSL "https://api.github.com/repos/google/smali/releases/latest")"
  fi
  smali_url="$(printf '%s' "${json}" | jq -r '.assets[] | select(.name | test("^smali-.*-fat\\.jar$")) | .browser_download_url' | head -n1)"
  baksmali_url="$(printf '%s' "${json}" | jq -r '.assets[] | select(.name | test("^baksmali-.*-fat\\.jar$")) | .browser_download_url' | head -n1)"
  [ -n "${smali_url}" ] || smali_url="$(printf '%s' "${json}" | jq -r '.assets[] | select(.name | test("^smali-.*\\.jar$")) | .browser_download_url' | head -n1)"
  [ -n "${baksmali_url}" ] || baksmali_url="$(printf '%s' "${json}" | jq -r '.assets[] | select(.name | test("^baksmali-.*\\.jar$")) | .browser_download_url' | head -n1)"
  [ -n "${smali_url}" ] && [ -n "${baksmali_url}" ] || die "Unable to resolve smali/baksmali JAR URLs"

  download_file "${smali_url}" "${TOOLS_LIB}/smali.jar"
  download_file "${baksmali_url}" "${TOOLS_LIB}/baksmali.jar"

  cat > "${TOOLS_BIN}/smali" <<EOF
#!/usr/bin/env bash
exec java -Xmx2048m -jar "${TOOLS_LIB}/smali.jar" "\$@"
EOF
  cat > "${TOOLS_BIN}/baksmali" <<EOF
#!/usr/bin/env bash
exec java -Xmx2048m -jar "${TOOLS_LIB}/baksmali.jar" "\$@"
EOF
  chmod +x "${TOOLS_BIN}/smali" "${TOOLS_BIN}/baksmali"
}

# 6) payload-dumper-go (for HyperOS OTA zip payload.bin extraction)
install_payload_dumper() {
  if [ -x "${TOOLS_BIN}/payload-dumper-go" ] && "${TOOLS_BIN}/payload-dumper-go" -h >/dev/null 2>&1; then
    log_info "payload-dumper-go already present in ${TOOLS_BIN}"
    return 0
  fi
  log_info "Fetching latest payload-dumper-go..."
  local pd_url tmp_tgz tmp_dir found_pd
  pd_url="$(curl -fsSL "https://api.github.com/repos/ssut/payload-dumper-go/releases/latest" \
    | jq -r '.assets[] | select(.name | test("linux_amd64\\.tar\\.gz$")) | .browser_download_url' | head -n1)"
  [ -n "${pd_url}" ] || die "Unable to resolve payload-dumper-go download URL"
  tmp_tgz="${WORK_DIR}/payload-dumper-go.tar.gz"
  tmp_dir="${WORK_DIR}/pd_extract"
  rm -rf "${tmp_tgz}" "${tmp_dir}"
  mkdir -p "${tmp_dir}"
  download_file "${pd_url}" "${tmp_tgz}"
  tar -xzf "${tmp_tgz}" -C "${tmp_dir}"
  found_pd="$(find "${tmp_dir}" -type f -name "payload-dumper-go" | head -n1 || true)"
  [ -n "${found_pd}" ] || die "payload-dumper-go binary not found in archive"
  mv -f "${found_pd}" "${TOOLS_BIN}/payload-dumper-go"
  chmod +x "${TOOLS_BIN}/payload-dumper-go"
  rm -rf "${tmp_tgz}" "${tmp_dir}"
}

install_lp_tools
install_magiskboot
install_avbtool
install_apktool
install_smali_baksmali
install_payload_dumper

log_info "Verifying external Android binaries..."
check_lp_bin lpdump || die "lpdump health check failed"
check_lp_bin lpmake || die "lpmake health check failed"
check_lp_bin lpunpack || die "lpunpack health check failed"
mb_help="$(magiskboot --help 2>&1 || true)"
if ! printf '%s' "${mb_help}" | grep -q "MagiskBoot"; then
  die "magiskboot health check failed"
fi
python3 "${TOOLS_BIN}/avbtool" version || die "avbtool health check failed"
apktool --version || die "apktool health check failed"
smali --version || die "smali health check failed"
baksmali --version || die "baksmali health check failed"
payload-dumper-go -h >/dev/null 2>&1 || die "payload-dumper-go health check failed"

log_info "All Ubuntu 26.04 packages and Android binary tools verified successfully."
print_disk_space "After Stage 00"
