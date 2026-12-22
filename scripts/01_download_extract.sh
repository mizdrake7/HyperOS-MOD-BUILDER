#!/usr/bin/env bash
# Stage 01: Multi-connection ROM (.tgz / .zip) download, validation, extraction, and cleanup
# Supports:
#   - Xiaomi Fastboot .tgz / .tar.gz (images/super.img)
#   - Xiaomi Fastboot repack .zip (images/super.img or firmware-update/<super>.img, e.g. greeshan.img)
#   - Xiaomi Recovery Full OTA .zip (payload.bin)

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
log_stage "Stage 01: Download & Extract HyperOS Fastboot ROM"

ROM_URL="${ROM_URL:-${1:-}}"
[ -n "${ROM_URL}" ] || die "ROM_URL is required (pass via env ROM_URL or first argument)"

EXTRACT_DIR="${WORK_DIR}/rom_extract"
rm -rf "${EXTRACT_DIR}" "${IMAGES_DIR}"
mkdir -p "${EXTRACT_DIR}" "${IMAGES_DIR}"

ARCHIVE_PATH="${WORK_DIR}/rom_input.archive"
DELETE_ARCHIVE=true

if [[ "${ROM_URL}" == file://* ]] && [ -f "${ROM_URL#file://}" ]; then
  ARCHIVE_PATH="${ROM_URL#file://}"
  DELETE_ARCHIVE=false
  log_info "Using local ROM archive: ${ARCHIVE_PATH}"
elif [ -f "${ROM_URL}" ]; then
  ARCHIVE_PATH="${ROM_URL}"
  DELETE_ARCHIVE=false
  log_info "Using local ROM archive: ${ARCHIVE_PATH}"
else
  # Preserve extension hint (.zip / .tgz) for clear diagnostics
  url_no_q="${ROM_URL%%\?*}"
  case "${url_no_q,,}" in
    *.zip) ARCHIVE_PATH="${WORK_DIR}/rom_input.zip" ;;
    *.tgz|*.tar.gz) ARCHIVE_PATH="${WORK_DIR}/rom_input.tgz" ;;
    *) ARCHIVE_PATH="${WORK_DIR}/rom_input.archive" ;;
  esac
  log_info "Downloading ROM archive (.tgz/.zip) via aria2c..."
  rm -f "${ARCHIVE_PATH}"
  download_file "${ROM_URL}" "${ARCHIVE_PATH}"
fi

[ -s "${ARCHIVE_PATH}" ] || die "Downloaded ROM archive is missing or empty: ${ARCHIVE_PATH}"

FILE_DESC="$(file -b "${ARCHIVE_PATH}")"
MAGIC_4="$(od -An -tx1 -N4 "${ARCHIVE_PATH}" | tr -d ' \n')"
log_info "Archive type: ${FILE_DESC} (magic=${MAGIC_4})"

if [[ "${MAGIC_4}" == 1f8b* ]] || [[ "${FILE_DESC}" == *gzip* ]] || [[ "${ARCHIVE_PATH,,}" == *.tgz ]] || [[ "${ARCHIVE_PATH,,}" == *.tar.gz ]]; then
  log_info "Validating gzip integrity..."
  gzip -t "${ARCHIVE_PATH}" || die "ROM .tgz failed gzip integrity check"
  log_info "Extracting ROM .tgz..."
  tar -xzf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"
elif [[ "${MAGIC_4}" == 504b* ]] || [[ "${FILE_DESC}" == *Zip* ]] || [[ "${ARCHIVE_PATH,,}" == *.zip ]]; then
  log_info "Validating zip integrity..."
  unzip -tq "${ARCHIVE_PATH}" >/dev/null || die "ROM .zip failed integrity check"
  log_info "Extracting ROM .zip..."
  unzip -q "${ARCHIVE_PATH}" -d "${EXTRACT_DIR}"
else
  die "Unsupported ROM archive format (expected .tgz/.tar.gz or .zip): ${FILE_DESC}"
fi

if [ "${DELETE_ARCHIVE}" = "true" ]; then
  log_info "Removing downloaded archive to save disk space..."
  rm -f "${ARCHIVE_PATH}"
fi

# Locate images directory, firmware-update directory (e.g. greeshan repack), or OTA payload.bin
FOUND_IMAGES_DIR="$(find "${EXTRACT_DIR}" -type d -name "images" | head -n1 || true)"
if [ -z "${FOUND_IMAGES_DIR}" ]; then
  FOUND_SUPER="$(find "${EXTRACT_DIR}" -maxdepth 3 -type f -name "super.img" | head -n1 || true)"
  if [ -n "${FOUND_SUPER}" ]; then
    FOUND_IMAGES_DIR="$(dirname "${FOUND_SUPER}")"
  fi
fi
if [ -z "${FOUND_IMAGES_DIR}" ]; then
  FOUND_FW_DIR="$(find "${EXTRACT_DIR}" -maxdepth 3 -type d -name "firmware-update" | head -n1 || true)"
  if [ -n "${FOUND_FW_DIR}" ] && [ -f "${FOUND_FW_DIR}/boot.img" ]; then
    FOUND_IMAGES_DIR="${FOUND_FW_DIR}"
  fi
fi

if [ -n "${FOUND_IMAGES_DIR}" ]; then
  log_info "Staging firmware images from ${FOUND_IMAGES_DIR} -> ${IMAGES_DIR}"
  mv "${FOUND_IMAGES_DIR}"/* "${IMAGES_DIR}/"

  # Detect renamed super partition image (e.g. greeshan.img in Greeshan repacks)
  if [ ! -f "${IMAGES_DIR}/super.img" ]; then
    DETECTED_SUPER="$(python3 - "${IMAGES_DIR}" <<'PYEOF'
import os, sys

img_dir = sys.argv[1]
skip = {
    "boot.img", "vendor_boot.img", "init_boot.img", "recovery.img",
    "dtbo.img", "vbmeta.img", "vbmeta_system.img", "vbmeta_vendor.img",
    "cust.img", "md1img.img", "modem.img", "mcf_ota.img", "logo.img",
}
candidates = []
for fn in sorted(os.listdir(img_dir)):
    if not fn.endswith(".img") or fn in skip:
        continue
    fp = os.path.join(img_dir, fn)
    if not os.path.isfile(fp):
        continue
    sz = os.path.getsize(fp)
    if sz < 512 * 1024 * 1024:
        continue
    with open(fp, "rb") as f:
        magic0 = f.read(4)
        f.seek(4096)
        magic4k = f.read(4)
    # Raw LP super has magic "gDla" at offset 4096; sparse super has 0xed26ff3a (LE: 3a ff 26 ed)
    if magic4k == b"gDla" or magic0 == b"\x3a\xff\x26\xed":
        priority = 0 if "greeshan" in fn.lower() or "super" in fn.lower() else 1
        candidates.append((priority, -sz, fp))

if candidates:
    candidates.sort()
    print(candidates[0][2])
PYEOF
)"
    if [ -n "${DETECTED_SUPER}" ] && [ -f "${DETECTED_SUPER}" ]; then
      log_info "Detected renamed super partition image: $(basename "${DETECTED_SUPER}") -> super.img"
      mv -f "${DETECTED_SUPER}" "${IMAGES_DIR}/super.img"
    fi
  fi

  # Preserve stock misc/flash metadata if present outside images/
  STOCK_ROOT="$(dirname "${FOUND_IMAGES_DIR}")"
  mkdir -p "${WORK_DIR}/stock_meta"
  for meta in "${STOCK_ROOT}"/flash_*.sh "${STOCK_ROOT}"/flash_*.bat \
              "${STOCK_ROOT}"/*fastboot*.sh "${STOCK_ROOT}"/*fastboot*.bat \
              "${STOCK_ROOT}"/*.txt; do
    [ -e "${meta}" ] || continue
    cp -f "${meta}" "${WORK_DIR}/stock_meta/" || true
  done
  [ -f "${EXTRACT_DIR}/META-INF/com/android/metadata" ] && cp -f "${EXTRACT_DIR}/META-INF/com/android/metadata" "${WORK_DIR}/stock_meta/ota_metadata.txt" || true
  rm -rf "${EXTRACT_DIR}"

  # Sanity check critical fastboot images
  for req in super.img boot.img vendor_boot.img vbmeta.img; do
    [ -f "${IMAGES_DIR}/${req}" ] || die "Missing required fastboot image: ${IMAGES_DIR}/${req}"
  done

  log_info "Extracted fastboot images:"
  ls -lh "${IMAGES_DIR}"
else
  FOUND_PAYLOAD="$(find "${EXTRACT_DIR}" -maxdepth 3 -type f -name "payload.bin" | head -n1 || true)"
  [ -n "${FOUND_PAYLOAD}" ] || die "Could not find images/super.img or payload.bin in extracted ROM archive"
  log_info "Detected HyperOS OTA payload.bin: staging to ${WORK_DIR}/payload.bin"
  mv -f "${FOUND_PAYLOAD}" "${WORK_DIR}/payload.bin"
  mkdir -p "${WORK_DIR}/stock_meta"
  [ -f "${EXTRACT_DIR}/META-INF/com/android/metadata" ] && cp -f "${EXTRACT_DIR}/META-INF/com/android/metadata" "${WORK_DIR}/stock_meta/ota_metadata.txt" || true
  rm -rf "${EXTRACT_DIR}"
  ls -lh "${WORK_DIR}/payload.bin"
fi

print_disk_space "After Stage 01"
