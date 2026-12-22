#!/usr/bin/env bash
# Stage 03: Convert EROFS dynamic partitions to MT6835-compatible EXT4 RW with SELinux xattrs

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 03: EROFS -> EXT4 RW Conversion (Kernel-Compatible)"

RW_MODE="${RW_MODE:-true}"
VENDOR_DLKM_EXTRA_MB="${VENDOR_DLKM_EXTRA_MB:-128}"
OTHER_PART_EXTRA_MB="${OTHER_PART_EXTRA_MB:-48}"

rm -rf "${EXT4_PARTS_DIR}"
mkdir -p "${EXT4_PARTS_DIR}"

is_erofs_img() {
  local img="$1"
  local magic
  magic="$(od -An -tx1 -j1024 -N4 "${img}" 2>/dev/null | tr -d ' \n')"
  # EROFS superblock magic 0xE0F5E1E2 (LE: e2 e1 f5 e0)
  [ "${magic}" = "e2e1f5e0" ]
}

is_ext4_img() {
  local img="$1"
  local magic
  magic="$(od -An -tx1 -j1080 -N2 "${img}" 2>/dev/null | tr -d ' \n')"
  # EXT4 magic 0xEF53 (LE: 53 ef)
  [ "${magic}" = "53ef" ]
}

verify_no_bad_ext4_features() {
  local img="$1"
  local feat_line
  feat_line="$(tune2fs -l "${img}" | grep -E '^Filesystem features:' || true)"
  for bad_feat in metadata_csum_seed orphan_file shared_blocks; do
    if printf '%s\n' "${feat_line}" | grep -qw "${bad_feat}"; then
      die "Forbidden EXT4 feature '${bad_feat}' detected on ${img}: ${feat_line}"
    fi
  done
}

verify_partition_selinux_samples() {
  local part="$1"
  local mnt="$2"
  verify_selinux_ctx "${mnt}" || die "SELinux xattr missing on root directory of ${part}"
  if [ "${part}" = "system" ]; then
    local init_bin=""
    [ -f "${mnt}/system/bin/init" ] && init_bin="${mnt}/system/bin/init"
    [ -z "${init_bin}" ] && [ -f "${mnt}/bin/init" ] && init_bin="${mnt}/bin/init"
    if [ -n "${init_bin}" ]; then
      local init_ctx
      init_ctx="$(get_selinux_ctx "${init_bin}" 2>/dev/null || true)"
      [ "${init_ctx}" = "u:object_r:init_exec:s0" ] \
        || die "Critical SELinux context mismatch on ${init_bin}: got '${init_ctx}', expected u:object_r:init_exec:s0"
    fi
  fi
  local checked=0
  local sample
  while IFS= read -r sample; do
    [ -n "${sample}" ] || continue
    verify_selinux_ctx "${sample}" || die "SELinux xattr missing after copy on ${sample} (${part})"
    checked=$((checked + 1))
    [ "${checked}" -ge 5 ] && break
  done < <(sudo find "${mnt}" -maxdepth 4 \( -name "init" -o -name "*.ko" -o -name "fstab.*" -o -name "build.prop" -o -name "*.apk" \) 2>/dev/null | head -n 10)

  if [ "${checked}" -eq 0 ]; then
    local any_file
    any_file="$(sudo find "${mnt}" -maxdepth 3 -type f 2>/dev/null | head -n1 || true)"
    if [ -n "${any_file}" ]; then
      verify_selinux_ctx "${any_file}" || die "SELinux xattr missing on fallback sample ${any_file} (${part})"
    fi
  fi
}

convert_one_partition() {
  local raw_img="$1"
  local part
  part="$(basename "${raw_img}" .img)"
  local out_img="${EXT4_PARTS_DIR}/${part}.img"
  local extra_mb="${OTHER_PART_EXTRA_MB}"
  local extra_inodes=1024

  if [ "${part}" = "vendor_dlkm" ]; then
    extra_mb="${VENDOR_DLKM_EXTRA_MB}"
    extra_inodes=4096
  fi

  if [ "${RW_MODE}" != "true" ]; then
    log_info "RW_MODE=false: keeping ${part}.img as-is."
    mv -f "${raw_img}" "${out_img}"
    return 0
  fi

  if is_ext4_img "${raw_img}"; then
    log_info "${part}.img is already EXT4; stripping incompatible features if needed and adding ${extra_mb} MB headroom..."
    cp -f "${raw_img}" "${out_img}"
    e2fsck -fy "${out_img}" >/dev/null 2>&1 || true
    # If shared_blocks or forbidden features exist, rebuild cleanly via mount copy
    local feat_line
    feat_line="$(tune2fs -l "${out_img}" | grep -E '^Filesystem features:' || true)"
    if printf '%s\n' "${feat_line}" | grep -qE 'metadata_csum_seed|orphan_file|shared_blocks'; then
      log_warn "${part}.img has incompatible EXT4 features (${feat_line}); rebuilding cleanly..."
      rm -f "${out_img}"
    else
      local cur_bytes target_mb
      cur_bytes="$(stat -c%s "${out_img}")"
      target_mb=$(( (cur_bytes + 1048575) / 1048576 + extra_mb ))
      resize2fs "${out_img}" "${target_mb}M"
      verify_no_bad_ext4_features "${out_img}"
      rm -f "${raw_img}"
      return 0
    fi
  fi

  if ! is_erofs_img "${raw_img}" && ! is_ext4_img "${raw_img}"; then
    log_warn "${part}.img is neither EROFS nor EXT4 ($(file -b "${raw_img}")); preserving raw image."
    mv -f "${raw_img}" "${out_img}"
    return 0
  fi

  local src_mnt="${MNT_ROOT}/src_${part}"
  local dst_mnt="${MNT_ROOT}/dst_${part}"
  local extract_fallback="${WORK_DIR}/erofs_extract_${part}"
  local used_fallback=false
  local fstype="erofs"
  is_ext4_img "${raw_img}" && fstype="ext4"

  log_info "Mounting source ${part}.img (${fstype}, ro)..."
  if [ "${fstype}" = "erofs" ]; then
    sudo modprobe erofs 2>/dev/null || true
  fi
  if ! mount_ro "${raw_img}" "${src_mnt}" "${fstype}"; then
    untrack_mount "${src_mnt}"
    if [ "${fstype}" = "erofs" ] && [ "${ALLOW_EROFS_EXTRACT_FALLBACK:-false}" = "true" ] && command -v fsck.erofs >/dev/null 2>&1; then
      log_warn "ALLOW_EROFS_EXTRACT_FALLBACK=true: falling back to fsck.erofs --extract for ${part} (SELinux contexts will be LOST!)."
      rm -rf "${extract_fallback}"
      mkdir -p "${extract_fallback}"
      sudo fsck.erofs --extract="${extract_fallback}" "${raw_img}" || die "fsck.erofs --extract failed for ${part}"
      src_mnt="${extract_fallback}"
      used_fallback=true
    else
      die "Failed to mount ${raw_img} (${fstype}) via loop. Refusing silent fsck.erofs --extract fallback because it strips security.selinux xattrs (e.g. init_exec) and causes a static Mi logo hang. Load the kernel erofs module or set ALLOW_EROFS_EXTRACT_FALLBACK=true only for non-boot inspection."
    fi
  fi

  local used_app_kb used_blk_kb used_kb existing_inodes total_inodes target_bytes target_blocks label
  used_app_kb="$(sudo du -sk --apparent-size "${src_mnt}" | awk '{print $1}')"
  used_blk_kb="$(sudo du -sk "${src_mnt}" | awk '{print $1}')"
  used_kb=$(( used_app_kb > used_blk_kb ? used_app_kb : used_blk_kb ))
  existing_inodes="$(sudo find "${src_mnt}" | wc -l)"
  total_inodes=$(( existing_inodes + extra_inodes ))
  # Add 15% EXT4 metadata overhead + requested MB headroom, aligned to 4096 bytes
  target_bytes=$(( (used_kb * 1024 * 115 / 100) + (extra_mb * 1048576) + (32 * 1048576) ))
  target_blocks=$(( (target_bytes + 4095) / 4096 ))
  label="${part}"
  if [ "${#label}" -gt 16 ]; then
    label="${label:0:16}"
  fi

  log_info "Creating kernel-compatible EXT4 RW ${part}.img (${target_blocks} x 4K blocks = $((target_blocks * 4 / 1024)) MB, inodes=${total_inodes})..."
  truncate -s "$((target_blocks * 4096))" "${out_img}"
  # Note: mke2fs 1.47.2 never enables shared_blocks and rejects ^shared_blocks in -O;
  # verify_no_bad_ext4_features asserts all three (metadata_csum_seed, orphan_file, shared_blocks) are absent.
  mke2fs -t ext4 -b 4096 -O ^metadata_csum_seed,^orphan_file \
    -L "${label}" -N "${total_inodes}" -F "${out_img}" >/dev/null
  tune2fs -c 0 -i 0 "${out_img}" >/dev/null

  verify_no_bad_ext4_features "${out_img}"

  mount_rw "${out_img}" "${dst_mnt}"
  log_info "Copying ${part} payload with preserved UID/GID, modes, symlinks, capabilities & security.selinux..."
  sudo cp -a --preserve=all "${src_mnt}/." "${dst_mnt}/"
  sync

  if [ "${used_fallback}" = "true" ]; then
    log_warn "Applying fallback security.selinux contexts from partition defaults for ${part}..."
    local default_ctx="u:object_r:system_file:s0"
    if [[ "${part}" == vendor* ]] || [[ "${part}" == odm* ]]; then
      default_ctx="u:object_r:vendor_file:s0"
    fi
    sudo python3 - "${dst_mnt}" "${default_ctx}" <<'PYEOF'
import os, sys
root, default_ctx = sys.argv[1], (sys.argv[2] + "\x00").encode("ascii")
for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
    for name in dirnames + filenames:
        p = os.path.join(dirpath, name)
        try:
            os.getxattr(p, "security.selinux", follow_symlinks=False)
        except OSError:
            try:
                os.setxattr(p, "security.selinux", default_ctx, follow_symlinks=False)
            except OSError:
                pass
PYEOF
    rm -rf "${extract_fallback}"
  else
    verify_partition_selinux_samples "${part}" "${dst_mnt}"
    umount_tracked "${src_mnt}"
  fi

  umount_tracked "${dst_mnt}"

  log_info "Deleting raw source ${raw_img} to save disk space..."
  rm -f "${raw_img}"
}

for raw_img in "${RAW_PARTS_DIR}"/*.img; do
  [ -e "${raw_img}" ] || continue
  convert_one_partition "${raw_img}"
done

log_info "Converted EXT4 RW partitions:"
ls -lh "${EXT4_PARTS_DIR}"
print_disk_space "After Stage 03"
