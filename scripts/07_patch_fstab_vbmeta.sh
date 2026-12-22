#!/usr/bin/env bash
# Stage 07: Patch fstab.* in vendor/etc/ AND vendor_boot ramdisks (erofs -> ext4, strip avb)
#           and disable verity/verification (flags=3) in vbmeta*.img.
# MUST run AFTER 05b_integrate_kernel.sh.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 07: Dual-Location fstab Patching & vbmeta Disabling"

RW_MODE="${RW_MODE:-true}"
VENDOR_MNT="$(mount_ext4_rw_dir vendor)"

# Python helper to convert erofs -> ext4 and strip avb flags on converted partitions
patch_fstab_file() {
  local fstab_path="$1"
  local use_sudo="${2:-false}"
  local tmp_out
  tmp_out="$(mktemp)"

  python3 - "${fstab_path}" "${tmp_out}" <<'PYEOF'
import sys

src_path, dst_path = sys.argv[1], sys.argv[2]
CONVERTED_MOUNTS = {
    "system", "/system", "/",
    "system_ext", "/system_ext",
    "system_dlkm", "/system_dlkm",
    "product", "/product",
    "vendor", "/vendor",
    "mi_ext", "/mi_ext", "/mnt/vendor/mi_ext",
    "odm", "/odm",
    "vendor_dlkm", "/vendor_dlkm",
    "odm_dlkm", "/odm_dlkm",
}
CONVERTED_SRCS = {
    "system", "system_ext", "system_dlkm", "product", "vendor",
    "mi_ext", "/mnt/vendor/mi_ext", "odm", "vendor_dlkm", "odm_dlkm",
}

BAD_FS_FLAGS = {"avb", "verify"}
BAD_FS_PREFIXES = ("avb=", "avb_keys=", "verify=")

def clean_mnt_flags(flags_str, is_vendor_dlkm, is_bind=False):
    parts = [p.strip() for p in flags_str.split(",") if p.strip()]
    out = []
    seen = set()
    for p in parts:
        # Strip avb, verify, and erofs-specific options
        if (
            p in BAD_FS_FLAGS
            or p == "erofs_compress_hints"
            or p.startswith(BAD_FS_PREFIXES)
            or p.startswith("erofs")
        ):
            continue
        if is_bind and p.startswith("barrier="):
            continue
        if not is_bind and p == "rw":
            continue
        if p not in seen:
            out.append(p)
            seen.add(p)
    if is_bind:
        # Never inject ext4-only options like barrier=1 onto a bind mount
        if "ro" not in seen and "rw" not in seen:
            out.insert(0, "ro")
        return ",".join(out) if out else "ro,bind"
    # Keep first-stage logical mounts 'ro' with barrier=1 so early init/overlayfs
    # never hits dirty-journal replay issues; lp_attr=none + stripped AVB keeps all
    # EXT4 partitions immediately remountable RW at runtime and writable in recovery.
    reqs = ("barrier=1", "noatime", "ro") if is_vendor_dlkm else ("barrier=1", "ro")
    for req in reqs:
        if req not in seen:
            out.insert(0, req)
            seen.add(req)
    return ",".join(out)

def clean_fs_mgr_flags(flags_str):
    parts = [p.strip() for p in flags_str.split(",") if p.strip()]
    out = []
    for p in parts:
        if p in BAD_FS_FLAGS or p.startswith(BAD_FS_PREFIXES):
            continue
        out.append(p)
    return ",".join(out) if out else "defaults"

lines = open(src_path, "r", encoding="utf-8", errors="replace").read().splitlines()
new_lines = []
seen_entries = set()

for raw in lines:
    stripped = raw.strip()
    if not stripped or stripped.startswith("#"):
        new_lines.append(raw)
        continue
    cols = stripped.split()
    if len(cols) < 5:
        new_lines.append(raw)
        continue

    src, mnt, fstype, mnt_flags, fs_mgr_flags = cols[:5]
    extra = cols[5:]

    mnt_flag_tokens = {p.strip() for p in mnt_flags.split(",") if p.strip()}
    is_bind = "bind" in mnt_flag_tokens or "rbind" in mnt_flag_tokens
    is_target = (src in CONVERTED_SRCS or mnt in CONVERTED_MOUNTS) and (fstype in ("erofs", "ext4", "none"))
    is_vbmeta_emmc = fstype == "emmc" and mnt.startswith("/vbmeta")

    if is_target:
        is_vdlkm = (src == "vendor_dlkm" or mnt == "/vendor_dlkm")
        if is_bind:
            fstype = "none"
            mnt_flags = clean_mnt_flags(mnt_flags, is_vdlkm, is_bind=True)
            fs_mgr_flags = clean_fs_mgr_flags(fs_mgr_flags)
        else:
            fstype = "ext4"
            mnt_flags = clean_mnt_flags(mnt_flags, is_vdlkm, is_bind=False)
            fs_mgr_flags = clean_fs_mgr_flags(fs_mgr_flags)
        key = (src, mnt, fstype)
        if key in seen_entries:
            # Deduplicate after erofs -> ext4 conversion if stock had both ext4 & erofs lines
            continue
        seen_entries.add(key)
    elif is_vbmeta_emmc:
        # Also strip avb=/verify flags from /vbmeta* emmc entries (e.g. vbmeta_system avb=vbmeta)
        fs_mgr_flags = clean_fs_mgr_flags(fs_mgr_flags)

    rebuilt = "\t".join([src, mnt, fstype, mnt_flags, fs_mgr_flags] + extra)
    new_lines.append(rebuilt)

open(dst_path, "w", encoding="utf-8").write("\n".join(new_lines) + "\n")
PYEOF

  if [ "${use_sudo}" = "true" ]; then
    local orig_ctx
    orig_ctx="$(get_selinux_ctx "${fstab_path}" 2>/dev/null || echo "u:object_r:vendor_configs_file:s0")"
    sudo cp -f "${tmp_out}" "${fstab_path}"
    sudo chown 0:0 "${fstab_path}"
    sudo chmod 0644 "${fstab_path}"
    set_selinux_ctx "${fstab_path}" "${orig_ctx}"
  else
    cp -f "${tmp_out}" "${fstab_path}"
    chmod 0644 "${fstab_path}"
  fi
  rm -f "${tmp_out}"
}

if [ "${RW_MODE}" = "true" ]; then
  # 1. Patch every fstab.* in vendor/etc/
  log_info "Patching fstab.* in ${VENDOR_MNT}/etc/..."
  FOUND_VENDOR_FSTABS=0
  while IFS= read -r vf; do
    [ -n "${vf}" ] || continue
    patch_fstab_file "${vf}" "true"
    log_info "Patched vendor fstab: $(basename "${vf}")"
    FOUND_VENDOR_FSTABS=$((FOUND_VENDOR_FSTABS + 1))
  done < <(sudo find "${VENDOR_MNT}/etc" -maxdepth 2 -type f -name "fstab.*" | sort)
  [ "${FOUND_VENDOR_FSTABS}" -gt 0 ] || log_warn "No fstab.* found in ${VENDOR_MNT}/etc"

  # 2. Patch every fstab.* inside vendor_boot.img (all ramdisk / vendor_ramdisk cpio fragments)
  VB_WORK="${WORK_DIR}/vendor_boot_fstab_work"
  rm -rf "${VB_WORK}"
  mkdir -p "${VB_WORK}"
  cp -f "${IMAGES_DIR}/vendor_boot.img" "${VB_WORK}/vendor_boot.img"
  (
    cd "${VB_WORK}"
    rc=0
    magiskboot unpack vendor_boot.img || rc=$?
    [ "${rc}" -eq 0 ] || [ "${rc}" -eq 3 ] || exit "${rc}"
  )

  CPIO_PATCHED=0
  while IFS= read -r cpio_f; do
    [ -n "${cpio_f}" ] || continue
    cpio_list="$(cpio -t --quiet < "${cpio_f}" 2>/dev/null || true)"
    fstab_entries="$(printf '%s\n' "${cpio_list}" | grep -E '(^|/)fstab\.[^/]+$' || true)"
    [ -n "${fstab_entries}" ] || continue

    cpio_ext="${WORK_DIR}/fstab_cpio_ext_$(basename "${cpio_f}")"
    rm -rf "${cpio_ext}"
    mkdir -p "${cpio_ext}"
    (
      cd "${cpio_ext}"
      cpio -idmu --quiet < "${cpio_f}" 2>/dev/null || true
    )

    while IFS= read -r rel_fstab; do
      [ -n "${rel_fstab}" ] || continue
      rel_fstab="${rel_fstab#/}"
      local_fstab="${cpio_ext}/${rel_fstab}"
      if [ -f "${local_fstab}" ]; then
        patch_fstab_file "${local_fstab}" "false"
        magiskboot cpio "${cpio_f}" "add 0644 ${rel_fstab} ${local_fstab}" >/dev/null 2>&1 \
          || magiskboot cpio "${cpio_f}" "add 0644 ${rel_fstab} ${local_fstab}"
        log_info "Patched ${rel_fstab} inside $(basename "${cpio_f}")"
        CPIO_PATCHED=$((CPIO_PATCHED + 1))
      fi
    done <<< "${fstab_entries}"
    rm -rf "${cpio_ext}"
  done < <(find "${VB_WORK}" -maxdepth 2 -type f -name "*.cpio" | sort)

  (
    cd "${VB_WORK}"
    magiskboot repack vendor_boot.img vendor_boot_patched.img
  )
  mv -f "${VB_WORK}/vendor_boot_patched.img" "${IMAGES_DIR}/vendor_boot.img"
  rm -rf "${VB_WORK}"

  # Verify persistence by re-unpacking vendor_boot.img and checking fstab.*
  log_info "Re-extracting vendor_boot.img ramdisk to verify persisted fstab edits..."
  VB_VERIFY="${WORK_DIR}/vendor_boot_verify"
  rm -rf "${VB_VERIFY}"
  mkdir -p "${VB_VERIFY}"
  cp -f "${IMAGES_DIR}/vendor_boot.img" "${VB_VERIFY}/vendor_boot.img"
  (
    cd "${VB_VERIFY}"
    rc=0
    magiskboot unpack vendor_boot.img >/dev/null 2>&1 || rc=$?
    [ "${rc}" -eq 0 ] || [ "${rc}" -eq 3 ] || exit "${rc}"
    while IFS= read -r cpio_f; do
      [ -n "${cpio_f}" ] || continue
      mkdir -p ext
      ( cd ext && cpio -idmu --quiet < "${cpio_f}" 2>/dev/null || true )
    done < <(find "${VB_VERIFY}" -maxdepth 2 -type f -name "*.cpio" | sort)
  )
  while IFS= read -r vf_check; do
    [ -n "${vf_check}" ] || continue
    python3 - "${vf_check}" <<'PYEOF' || die "Persisted vendor_boot fstab ${vf_check} failed verification!"
import sys
CONVERTED = {
    "system", "/system", "/", "system_ext", "/system_ext", "system_dlkm", "/system_dlkm",
    "product", "/product", "vendor", "/vendor", "mi_ext", "/mi_ext", "/mnt/vendor/mi_ext",
    "odm", "/odm", "vendor_dlkm", "/vendor_dlkm", "odm_dlkm", "/odm_dlkm",
}
BAD_FLAGS = {"avb", "verify"}
BAD_PREFIXES = ("avb=", "avb_keys=", "verify=")

def has_bad_flag(flags_str):
    for tok in flags_str.split(","):
        t = tok.strip()
        if t in BAD_FLAGS or t.startswith(BAD_PREFIXES):
            return t
    return None

for raw in open(sys.argv[1], "r", encoding="utf-8", errors="replace"):
    s = raw.strip()
    if not s or s.startswith("#"):
        continue
    cols = s.split()
    if len(cols) >= 5 and (cols[0] in CONVERTED or cols[1] in CONVERTED):
        if cols[2] == "erofs":
            raise SystemExit(f"erofs found on converted partition: {s}")
        bad = has_bad_flag(cols[3]) or has_bad_flag(cols[4])
        if bad:
            raise SystemExit(f"forbidden flag '{bad}' found on converted partition: {s}")
        if "bind" in cols[3].split(",") and "barrier=" in cols[3]:
            raise SystemExit(f"invalid barrier= option on bind mount: {s}")
    elif len(cols) >= 5 and cols[2] == "emmc" and cols[1].startswith("/vbmeta"):
        bad = has_bad_flag(cols[4])
        if bad:
            raise SystemExit(f"forbidden flag '{bad}' found on vbmeta entry: {s}")
PYEOF
  done < <(find "${VB_VERIFY}/ext" -type f -name "fstab.*" 2>/dev/null)
  rm -rf "${VB_VERIFY}"
  log_info "Verified ${CPIO_PATCHED} ramdisk fstab(s) persisted cleanly in vendor_boot.img."
else
  log_info "RW_MODE=false; skipping fstab erofs->ext4 edits."
fi

# 3. Disable verity & verification (flags = 3) in vbmeta*.img
log_info "Patching vbmeta*.img with flags=3 (disable verity & verification)..."
for vb_name in vbmeta.img vbmeta_system.img vbmeta_vendor.img; do
  vb_path="${IMAGES_DIR}/${vb_name}"
  [ -f "${vb_path}" ] || continue
  python3 - "${vb_path}" <<'PYEOF'
import struct, sys
p = sys.argv[1]
with open(p, "r+b") as f:
    magic = f.read(4)
    if magic != b"AVB0":
        raise SystemExit(f"{p} does not start with AVB0 magic")
    # AvbVBMetaImageHeader.flags is uint32 big-endian at byte offset 120
    f.seek(120)
    f.write(struct.pack("!L", 3))
PYEOF
  python3 "${TOOLS_DIR}/bin/avbtool" info_image --image "${vb_path}" | grep -E 'Flags:\s*3' >/dev/null \
    || die "avbtool info_image failed to confirm Flags: 3 on ${vb_name}"
  log_info "Patched and verified Flags: 3 on ${vb_name}"
done

log_info "Stage 07 complete."
