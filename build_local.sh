#!/usr/bin/env bash
# Local Ubuntu 26.04 runner entrypoint for EXT4-RW-MOD-DEBLOAT-ROM-BUILDER

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$#" -ge 1 ] && [ -z "${ROM_URL:-}" ]; then
  export ROM_URL="$1"
fi

[ -n "${ROM_URL:-}" ] || {
  echo "Usage: ROM_URL=<rom_tgz_or_zip_url_or_path> $0"
  echo "   or: $0 <rom_tgz_or_zip_url_or_path>"
  exit 1
}

export UPLOAD_ENABLED="${UPLOAD_ENABLED:-false}"
chmod +x "${SCRIPT_DIR}/scripts/"*.sh

"${SCRIPT_DIR}/scripts/00_setup_env.sh"
"${SCRIPT_DIR}/scripts/01_download_extract.sh"
"${SCRIPT_DIR}/scripts/02_unpack_super.sh"
"${SCRIPT_DIR}/scripts/03_erofs_to_ext4_rw.sh"
"${SCRIPT_DIR}/scripts/04_debloat.sh"
"${SCRIPT_DIR}/scripts/05_install_vanadium_via_ui.sh"
"${SCRIPT_DIR}/scripts/05b_integrate_kernel.sh"
"${SCRIPT_DIR}/scripts/06_apply_mods.sh"
"${SCRIPT_DIR}/scripts/07_patch_fstab_vbmeta.sh"
"${SCRIPT_DIR}/scripts/08_repack_ext4_super.sh"
"${SCRIPT_DIR}/scripts/08b_audit_rom.sh"
"${SCRIPT_DIR}/scripts/09_package_upload.sh"
