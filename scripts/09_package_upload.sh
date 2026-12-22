#!/usr/bin/env bash
# Stage 09: Package flashable fastboot archive, upload to sendit.sh (auto-split >9.5 GB),
#           and write complete build report to $GITHUB_STEP_SUMMARY

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 09: Package Flashable ROM & Upload to sendit.sh"

OUTPUT_FORMAT="${OUTPUT_FORMAT:-tgz}"
DEVICE_TAG="HyperOSLite"
if [ -f "${WORK_DIR}/rom_versions.env" ]; then
  # shellcheck source=/dev/null
  source "${WORK_DIR}/rom_versions.env"
  [ -n "${HYPEROS_INCREMENTAL:-}" ] && DEVICE_TAG="HyperOSLite_${HYPEROS_INCREMENTAL}"
fi
ROM_NAME_PREFIX="${DEVICE_TAG}_EXT4-RW_$(date -u +'%Y%m%d_%H%M')"
PKG_STAGE="${WORK_DIR}/package_stage/${ROM_NAME_PREFIX}"
UPLOAD_ENABLED="${UPLOAD_ENABLED:-true}"

rm -rf "${WORK_DIR}/package_stage" "${OUT_DIR:?}"/*
mkdir -p "${PKG_STAGE}/images"

# Copy HyperOSLite-* safe flash scripts and non-critical ROM images
cp -f "${WORK_DIR}/flash_scripts/"HyperOSLite-* "${PKG_STAGE}/"
mv "${IMAGES_DIR}"/* "${PKG_STAGE}/images/"
# Double-guarantee critical/preloader images are never packaged
rm -f "${PKG_STAGE}/images/"{preloader*,xbl*,abl*,tz*,hyp*,devcfg*,keymaster*,lk*,tee*,gz*,nvram*,nvdata*,nvcfg*,persist*,protect*,proinfo*,frp*,seccfg*,otp*} 2>/dev/null || true

ARCHIVE_PATH="${OUT_DIR}/${ROM_NAME_PREFIX}.${OUTPUT_FORMAT}"
log_info "Creating final fastboot archive: ${ARCHIVE_PATH}..."
if [ "${OUTPUT_FORMAT}" = "zip" ]; then
  (
    cd "${WORK_DIR}/package_stage"
    zip -r -1 "${ARCHIVE_PATH}" "${ROM_NAME_PREFIX}"
  )
else
  tar -C "${WORK_DIR}/package_stage" -I "pigz -6" -cf "${ARCHIVE_PATH}" "${ROM_NAME_PREFIX}" 2>/dev/null \
    || tar -C "${WORK_DIR}/package_stage" -czf "${ARCHIVE_PATH}" "${ROM_NAME_PREFIX}"
fi

rm -rf "${WORK_DIR}/package_stage"
[ -s "${ARCHIVE_PATH}" ] || die "Failed to create output archive ${ARCHIVE_PATH}"

# Compute SHA-256
(
  cd "${OUT_DIR}"
  sha256sum "$(basename "${ARCHIVE_PATH}")" > SHA256SUMS.txt
)
ARCHIVE_SHA256="$(awk '{print $1}' "${OUT_DIR}/SHA256SUMS.txt")"
ARCHIVE_BYTES="$(stat -c%s "${ARCHIVE_PATH}")"
ARCHIVE_GB="$(python3 -c "print(f'{${ARCHIVE_BYTES} / (1024**3):.2f}')")"
log_info "Archive ready: ${ARCHIVE_PATH} (${ARCHIVE_GB} GB, SHA256=${ARCHIVE_SHA256})"

# Copy reports into OUT_DIR for local users too
mkdir -p "${OUT_DIR}/reports"
cp -f "${REPORT_DIR}"/* "${OUT_DIR}/reports/" 2>/dev/null || true

UPLOAD_URLS=()
SPLIT_USED=false
MAX_SINGLE_BYTES=$(( 9500 * 1024 * 1024 ))

upload_to_sendit() {
  local file_path="$1"
  local raw url
  raw="$(curl --fail --retry 3 --retry-delay 5 -sS -F "file=@${file_path}" https://sendit.sh || true)"
  url="$(printf '%s\n' "${raw}" | grep -oE 'https?://[^[:space:]=]+' | head -n1 || true)"
  [ -n "${url}" ] || die "sendit.sh upload returned unexpected response: ${raw}"
  printf '%s\n' "${url}"
}

if [ "${UPLOAD_ENABLED}" = "true" ]; then
  if [ "${ARCHIVE_BYTES}" -gt "${MAX_SINGLE_BYTES}" ]; then
    SPLIT_USED=true
    log_warn "Archive (${ARCHIVE_GB} GB) exceeds 9.5 GB; splitting into 4000M parts..."
    SPLIT_DIR="${OUT_DIR}/split_parts"
    mkdir -p "${SPLIT_DIR}"
    split -b 4000M -d -a 3 "${ARCHIVE_PATH}" "${SPLIT_DIR}/$(basename "${ARCHIVE_PATH}").part"
    rm -f "${ARCHIVE_PATH}"
    (
      cd "${SPLIT_DIR}"
      sha256sum ./* > "${OUT_DIR}/SHA256SUMS.txt"
    )
    for part_f in "${SPLIT_DIR}"/*; do
      [ -e "${part_f}" ] || continue
      log_info "Uploading part $(basename "${part_f}")..."
      u="$(upload_to_sendit "${part_f}")"
      UPLOAD_URLS+=("$(basename "${part_f}"): ${u}")
    done
    u_sha="$(upload_to_sendit "${OUT_DIR}/SHA256SUMS.txt")"
    UPLOAD_URLS+=("SHA256SUMS.txt: ${u_sha}")
  else
    log_info "Uploading ${ARCHIVE_PATH} to sendit.sh..."
    u="$(upload_to_sendit "${ARCHIVE_PATH}")"
    UPLOAD_URLS+=("$(basename "${ARCHIVE_PATH}"): ${u}")
  fi
fi

# Publish rich summary to $GITHUB_STEP_SUMMARY (and save locally to reports/summary.md)
SUMMARY_MD="${OUT_DIR}/reports/BUILD_SUMMARY.md"
{
  if [ -f "${WORK_DIR}/rom_versions.env" ]; then
    # shellcheck source=/dev/null
    source "${WORK_DIR}/rom_versions.env"
    echo "## HyperOSLite ${HYPEROS_MAJOR:-?} EXT4-RW ROM Build Summary"
    echo ""
    echo "- **Detected HyperOS:** \`HyperOS ${HYPEROS_MAJOR:-unknown}\` (\`${HYPEROS_VERSION:-unknown}\`)"
    echo "- **Detected Android / SDK:** \`Android ${ANDROID_RELEASE:-unknown}\` (\`SDK ${ANDROID_SDK:-unknown}\`)"
  else
    echo "## HyperOSLite EXT4-RW ROM Build Summary"
  fi
  echo ""
  echo "### Download & Integrity"
  if [ "${#UPLOAD_URLS[@]}" -gt 0 ]; then
    for u in "${UPLOAD_URLS[@]}"; do
      echo "- **${u}**"
    done
  else
    echo "- Local archive: \`${ARCHIVE_PATH}\`"
  fi
  echo "- **Archive Size:** \`${ARCHIVE_GB} GB\` (Split: \`${SPLIT_USED}\`)"
  echo "- **Archive SHA-256:** \`${ARCHIVE_SHA256}\`"
  echo ""
  echo "### Partition Size Table (\`lpdump\` vs Rebuilt EXT4)"
  if [ -f "${REPORT_DIR}/partition_sizes.txt" ]; then
    cat "${REPORT_DIR}/partition_sizes.txt"
  fi
  echo ""
  echo "### Debloat Summary"
  if [ -f "${WORK_DIR}/debloat_stats.env" ]; then
    # shellcheck source=/dev/null
    source "${WORK_DIR}/debloat_stats.env"
    echo "- Removed entries: **${DEBLOAT_REMOVED_COUNT:-0}** (~**${DEBLOAT_RECLAIMED_MB:-0} MB** reclaimed)"
  fi
  echo ""
  echo "### Custom Kernel & Module Compatibility"
  if [ -f "${REPORT_DIR}/kernel_report.txt" ]; then
    sed 's/^/- /' "${REPORT_DIR}/kernel_report.txt"
  fi
  if [ -s "${REPORT_DIR}/stage2_module_warnings.txt" ] && [ "$(cat "${REPORT_DIR}/stage2_module_warnings.txt")" != "None" ]; then
    echo ""
    echo "> **Warning:** Unreplaced Stage-2 stock \`vendor_dlkm\` modules with \`vermagic\`/CRC mismatch:"
    echo ""
    cat "${REPORT_DIR}/stage2_module_warnings.txt"
  fi
  echo ""
  echo "### Apps & Audio Status"
  echo "- **Vanadium WebView + Dynamic Overlay:** \`${INSTALL_VANADIUM:-true}\` (\`com.google.android.webview\` kept whitelisted)"
  echo "- **Via Browser Global (\`mark.via.gp\`):** \`${INSTALL_VIA_BROWSER:-true}\`"
  echo "- **Gboard Latest User App (\`data-app\`):** \`${INSTALL_GBOARD_USER:-true}\`"
  echo "- **Custom UI Sounds (\`UI.zip\`):** \`${INSTALL_UI_SOUNDS:-true}\`"
  if [ -f "${REPORT_DIR}/ui_sounds_report.txt" ]; then
    head -n 3 "${REPORT_DIR}/ui_sounds_report.txt" | sed 's/^/  - /'
  fi
  echo ""
  echo "### Applied / Skipped Mods"
  if [ -f "${REPORT_DIR}/mods_report.txt" ]; then
    sed 's/^/- /' "${REPORT_DIR}/mods_report.txt"
  fi
  echo ""
  echo "### 12-Point Pre-Package Safety Audit"
  if [ -f "${REPORT_DIR}/audit_12point.txt" ]; then
    sed 's/^/- /' "${REPORT_DIR}/audit_12point.txt"
  fi
} > "${SUMMARY_MD}"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "${SUMMARY_MD}" >> "${GITHUB_STEP_SUMMARY}"
fi

log_info "Stage 09 complete! Summary written to ${SUMMARY_MD}"
print_disk_space "Final disk space"
