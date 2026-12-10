#!/usr/bin/env bash
# Stage 01: Multi-connection fastboot .tgz download, validation, extraction, and cleanup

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

ARCHIVE_PATH="${WORK_DIR}/fastboot_rom.tgz"
DELETE_ARCHIVE=true

if [[ "${ROM_URL}" == file://* ]] && [ -f "${ROM_URL#file://}" ]; then
  ARCHIVE_PATH="${ROM_URL#file://}"
  DELETE_ARCHIVE=false
  log_info "Using local fastboot archive: ${ARCHIVE_PATH}"
elif [ -f "${ROM_URL}" ]; then
  ARCHIVE_PATH="${ROM_URL}"
  DELETE_ARCHIVE=false
  log_info "Using local fastboot archive: ${ARCHIVE_PATH}"
else
  log_info "Downloading fastboot ROM via aria2c..."
  rm -f "${ARCHIVE_PATH}"
  download_file "${ROM_URL}" "${ARCHIVE_PATH}"
fi

[ -s "${ARCHIVE_PATH}" ] || die "Downloaded fastboot archive is missing or empty: ${ARCHIVE_PATH}"

FILE_DESC="$(file -b "${ARCHIVE_PATH}")"
log_info "Archive type: ${FILE_DESC}"

if [[ "${FILE_DESC}" == *gzip* ]] || [[ "${ARCHIVE_PATH}" == *.tgz ]] || [[ "${ARCHIVE_PATH}" == *.tar.gz ]]; then
  log_info "Validating gzip integrity..."
  gzip -t "${ARCHIVE_PATH}" || die "Fastboot .tgz failed gzip integrity check"
  log_info "Extracting fastboot .tgz..."
  tar -xzf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"
elif [[ "${FILE_DESC}" == *Zip* ]] || [[ "${ARCHIVE_PATH}" == *.zip ]]; then
  log_info "Validating zip integrity..."
  unzip -tq "${ARCHIVE_PATH}" >/dev/null || die "Fastboot .zip failed integrity check"
  unzip -q "${ARCHIVE_PATH}" -d "${EXTRACT_DIR}"
else
  die "Unsupported fastboot archive format: ${FILE_DESC}"
fi

if [ "${DELETE_ARCHIVE}" = "true" ]; then
  log_info "Removing downloaded archive to save disk space..."
  rm -f "${ARCHIVE_PATH}"
fi

# Locate images directory or OTA payload.bin inside extracted tree
FOUND_IMAGES_DIR="$(find "${EXTRACT_DIR}" -type d -name "images" | head -n1 || true)"
if [ -z "${FOUND_IMAGES_DIR}" ]; then
  FOUND_SUPER="$(find "${EXTRACT_DIR}" -maxdepth 3 -type f -name "super.img" | head -n1 || true)"
  if [ -n "${FOUND_SUPER}" ]; then
    FOUND_IMAGES_DIR="$(dirname "${FOUND_SUPER}")"
  fi
fi

if [ -n "${FOUND_IMAGES_DIR}" ]; then
  log_info "Staging firmware images from ${FOUND_IMAGES_DIR} -> ${IMAGES_DIR}"
  mv "${FOUND_IMAGES_DIR}"/* "${IMAGES_DIR}/"

  # Preserve stock misc/flash metadata if present outside images/
  STOCK_ROOT="$(dirname "${FOUND_IMAGES_DIR}")"
  mkdir -p "${WORK_DIR}/stock_meta"
  for meta in "${STOCK_ROOT}"/flash_*.sh "${STOCK_ROOT}"/flash_*.bat "${STOCK_ROOT}"/*.txt; do
    [ -e "${meta}" ] || continue
    cp -f "${meta}" "${WORK_DIR}/stock_meta/" || true
  done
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
