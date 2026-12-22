#!/usr/bin/env bash
# Stage 08b: Mandatory 12-Point Pre-Package Automated Safety Audit
# Aborts build immediately if any check fails.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 08b: 12-Point Pre-Package Automated Safety Audit"

RW_MODE="${RW_MODE:-true}"
REMOVE_SECURITY_CENTER="${REMOVE_SECURITY_CENTER:-false}"
INSTALL_VANADIUM="${INSTALL_VANADIUM:-true}"
INSTALL_VIA_BROWSER="${INSTALL_VIA_BROWSER:-true}"
INSTALL_GBOARD_USER="${INSTALL_GBOARD_USER:-true}"
INSTALL_UI_SOUNDS="${INSTALL_UI_SOUNDS:-true}"
INSTALL_CUSTOM_KERNEL="${INSTALL_CUSTOM_KERNEL:-true}"

GEOM_ENV="${WORK_DIR}/super_geometry.env"
# shellcheck source=/dev/null
source "${GEOM_ENV}"

AUDIT_REPORT="${REPORT_DIR}/audit_12point.txt"
: > "${AUDIT_REPORT}"

pass_check() {
  local num="$1" msg="$2"
  log_info "[PASS ${num}/12] ${msg}"
  printf '[PASS %02d/12] %s\n' "${num}" "${msg}" >> "${AUDIT_REPORT}"
}

fail_check() {
  local num="$1" msg="$2"
  log_error "[FAIL ${num}/12] ${msg}"
  printf '[FAIL %02d/12] %s\n' "${num}" "${msg}" >> "${AUDIT_REPORT}"
  exit 1
}

# Make sure all EXT4 images are unmounted cleanly before Check 1-3
umount_all_ext4

# Check 1 & 2: e2fsck -fn == 0 and NO metadata_csum_seed/orphan_file/shared_blocks
if [ "${RW_MODE}" = "true" ]; then
  checked_ext4=0
  for img in "${EXT4_PARTS_DIR}"/*.img; do
    [ -e "${img}" ] || continue
    magic="$(od -An -tx1 -j1080 -N2 "${img}" 2>/dev/null | tr -d ' \n')"
    [ "${magic}" = "53ef" ] || continue
    part="$(basename "${img}" .img)"
    e2fsck -fn "${img}" >/dev/null 2>&1 || fail_check 1 "e2fsck -fn failed on ${part}.img"
    feat_line="$(tune2fs -l "${img}" | grep -E '^Filesystem features:' || true)"
    for bad in metadata_csum_seed orphan_file shared_blocks; do
      if printf '%s' "${feat_line}" | grep -qw "${bad}"; then
        fail_check 2 "${part}.img contains forbidden EXT4 feature '${bad}'"
      fi
    done
    checked_ext4=$((checked_ext4 + 1))
  done
  [ "${checked_ext4}" -gt 0 ] || fail_check 1 "No EXT4 images found in ${EXT4_PARTS_DIR}"
  pass_check 1 "All ${checked_ext4} converted EXT4 images passed e2fsck -fn"
  pass_check 2 "Zero forbidden EXT4 features (metadata_csum_seed, orphan_file, shared_blocks)"
else
  pass_check 1 "Skipped EXT4 e2fsck (RW_MODE=false)"
  pass_check 2 "Skipped EXT4 feature check (RW_MODE=false)"
fi

# Check 3: vendor_dlkm >= 64 MB actual free space and >= 2000 free inodes
if [ -f "${EXT4_PARTS_DIR}/vendor_dlkm.img" ] && [ "${RW_MODE}" = "true" ]; then
  vdlkm_info="$(tune2fs -l "${EXT4_PARTS_DIR}/vendor_dlkm.img")"
  free_blocks="$(printf '%s\n' "${vdlkm_info}" | awk -F: '/^Free blocks:/ {gsub(/ /,"",$2); print $2}')"
  free_inodes="$(printf '%s\n' "${vdlkm_info}" | awk -F: '/^Free inodes:/ {gsub(/ /,"",$2); print $2}')"
  free_mb=$(( (free_blocks * 4096) / 1048576 ))
  [ "${free_mb}" -ge 64 ] || fail_check 3 "vendor_dlkm free space ${free_mb} MB < 64 MB"
  [ "${free_inodes}" -ge 2000 ] || fail_check 3 "vendor_dlkm free inodes ${free_inodes} < 2000"
  pass_check 3 "vendor_dlkm has ${free_mb} MB free space (>=64 MB) and ${free_inodes} free inodes (>=2000)"
else
  pass_check 3 "vendor_dlkm check skipped (absent or RW_MODE=false)"
fi

# Check 4: lpdump on rebuilt super.img succeeds, preserves Virtual A/B layout, total <= GROUP_MAX_SIZE
SUPER_CHECK_LOG="${REPORT_DIR}/lpdump_rebuilt.txt"
if ! lpdump "${IMAGES_DIR}/super.img" > "${SUPER_CHECK_LOG}" 2>/dev/null; then
  # If lpdump expects unsparsed raw image, temporarily unsparse to verify
  TMP_SUPER_RAW="${WORK_DIR}/super_audit.raw"
  simg2img "${IMAGES_DIR}/super.img" "${TMP_SUPER_RAW}"
  lpdump "${TMP_SUPER_RAW}" > "${SUPER_CHECK_LOG}" || fail_check 4 "lpdump failed on rebuilt super.img"
  rm -f "${TMP_SUPER_RAW}"
fi
if [ "${VIRTUAL_AB}" = "true" ]; then
  grep -q "virtual_ab_device" "${SUPER_CHECK_LOG}" || fail_check 4 "Rebuilt super.img lost virtual_ab_device flag"
fi
REBUILT_TOTAL_BYTES="$(python3 - "${SUPER_CHECK_LOG}" <<'PYEOF'
import re, sys
txt = open(sys.argv[1]).read()
m = re.search(r"Partition table:\n(.*?)(?:\nSuper partition layout|\nGroup table:|\nBlock device table:|\Z)", txt, re.S)
if not m:
    print(0)
else:
    sec = m.group(1)
    psizes = [int(x) for x in re.findall(r"^\s*Size:\s*(\d+)\s*bytes", sec, re.M)]
    if psizes:
        print(sum(psizes))
    else:
        extents = re.findall(r"^\s*(\d+)\s*\.\.\s*(\d+)\s+linear\s+super\b", sec, re.M)
        print(sum((int(e) - int(s) + 1) * 512 for s, e in extents))
PYEOF
)"
[ "${REBUILT_TOTAL_BYTES}" -le "${GROUP_MAX_SIZE}" ] \
  || fail_check 4 "Total logical size ${REBUILT_TOTAL_BYTES} > GROUP_MAX_SIZE ${GROUP_MAX_SIZE}"
pass_check 4 "lpdump verified Virtual A/B super.img (${REBUILT_TOTAL_BYTES} <= ${GROUP_MAX_SIZE} bytes)"

# Check 5: avbtool info_image confirms Flags: 3 on every patched vbmeta*.img
VBMETA_CHECKED=0
for vb in vbmeta.img vbmeta_system.img vbmeta_vendor.img; do
  [ -f "${IMAGES_DIR}/${vb}" ] || continue
  python3 "${TOOLS_DIR}/bin/avbtool" info_image --image "${IMAGES_DIR}/${vb}" | grep -E 'Flags:\s*3' >/dev/null \
    || fail_check 5 "${vb} does not have Flags: 3"
  VBMETA_CHECKED=$((VBMETA_CHECKED + 1))
done
[ "${VBMETA_CHECKED}" -gt 0 ] || fail_check 5 "No vbmeta*.img images verified"
pass_check 5 "avbtool confirmed Flags: 3 on ${VBMETA_CHECKED} vbmeta image(s)"

# Now mount EXT4 partitions RO for checks 6..11
mount_ro_part() {
  local p="$1"
  local img="${EXT4_PARTS_DIR}/${p}.img"
  local mnt="${MNT_ROOT}/audit_${p}"
  [ -f "${img}" ] || return 1
  mount_ro "${img}" "${mnt}" "ext4" >&2
  printf '%s\n' "${mnt}"
}

SYS_MNT="$(mount_ro_part system)"
SYS_ROOT="$(resolve_sys_root "${SYS_MNT}")"
PRODUCT_MNT="$(mount_ro_part product)"
VENDOR_MNT="$(mount_ro_part vendor)"
MI_EXT_MNT="$(mount_ro_part mi_ext 2>/dev/null || true)"
SYSTEM_EXT_MNT="$(mount_ro_part system_ext 2>/dev/null || true)"
VDLKM_MNT="$(mount_ro_part vendor_dlkm 2>/dev/null || true)"

# Check 6: Both vendor/etc/fstab.* AND re-extracted vendor_boot.img ramdisk fstab.* show ext4 and NO avb= on converted partitions
check_fstab_clean() {
  local fp="$1"
  sudo python3 - "${fp}" <<'PYEOF'
import sys
CONVERTED = {
    "system", "/system", "/", "system_ext", "/system_ext", "system_dlkm", "/system_dlkm",
    "product", "/product", "vendor", "/vendor", "mi_ext", "/mi_ext", "/mnt/vendor/mi_ext",
    "odm", "/odm", "vendor_dlkm", "/vendor_dlkm", "odm_dlkm", "/odm_dlkm",
}
BAD_FLAG_PREFIXES = ("avb=", "avb_keys=", "verify=")
BAD_FLAGS = {"avb", "verify"}

def has_bad_flag(flags_str):
    for tok in flags_str.split(","):
        t = tok.strip()
        if t in BAD_FLAGS or t.startswith(BAD_FLAG_PREFIXES):
            return t
    return None

for raw in open(sys.argv[1], "r", encoding="utf-8", errors="replace"):
    s = raw.strip()
    if not s or s.startswith("#"):
        continue
    cols = s.split()
    if len(cols) >= 5 and (cols[0] in CONVERTED or cols[1] in CONVERTED):
        if cols[2] == "erofs":
            raise SystemExit(f"erofs found in {sys.argv[1]}: {s}")
        bad = has_bad_flag(cols[3]) or has_bad_flag(cols[4])
        if bad:
            raise SystemExit(f"forbidden flag '{bad}' found in {sys.argv[1]}: {s}")
        if "bind" in cols[3].split(",") and "barrier=" in cols[3]:
            raise SystemExit(f"invalid barrier= option on bind mount in {sys.argv[1]}: {s}")
    elif len(cols) >= 5 and cols[2] == "emmc" and cols[1].startswith("/vbmeta"):
        bad = has_bad_flag(cols[4])
        if bad:
            raise SystemExit(f"forbidden flag '{bad}' found on vbmeta entry in {sys.argv[1]}: {s}")
PYEOF
}

if [ "${RW_MODE}" = "true" ]; then
  while IFS= read -r vf; do
    [ -n "${vf}" ] || continue
    check_fstab_clean "${vf}" || fail_check 6 "vendor/etc fstab ${vf} has erofs or avb on converted partition"
  done < <(sudo find "${VENDOR_MNT}/etc" -maxdepth 2 -type f -name "fstab.*")

  VB_AUDIT="${WORK_DIR}/audit_vendor_boot"
  rm -rf "${VB_AUDIT}"
  mkdir -p "${VB_AUDIT}"
  cp -f "${IMAGES_DIR}/vendor_boot.img" "${VB_AUDIT}/vendor_boot.img"
  (
    cd "${VB_AUDIT}"
    rc=0
    magiskboot unpack vendor_boot.img >/dev/null 2>&1 || rc=$?
    [ "${rc}" -eq 0 ] || [ "${rc}" -eq 3 ] || exit "${rc}"
    mkdir -p ext
    for cpio_f in *.cpio vendor_ramdisk/*.cpio; do
      [ -e "${cpio_f}" ] || continue
      ( cd ext && cpio -idmu --quiet < "${VB_AUDIT}/${cpio_f}" 2>/dev/null || true )
    done
  )
  while IFS= read -r rf; do
    [ -n "${rf}" ] || continue
    check_fstab_clean "${rf}" || fail_check 6 "vendor_boot ramdisk fstab ${rf} has erofs or avb on converted partition"
  done < <(find "${VB_AUDIT}/ext" -type f -name "fstab.*")
  pass_check 6 "Dual-location fstab.* verified (ext4, no erofs, no avb=)"
else
  pass_check 6 "Skipped fstab check (RW_MODE=false)"
fi

# Check 7: If install_custom_kernel=true, UTS_RELEASE from repacked boot.img matches AirStorm .ko vermagic & Stage-1 ramdisk clean
if [ "${INSTALL_CUSTOM_KERNEL}" = "true" ]; then
  # Extract UTS_RELEASE directly from repacked boot.img
  BOOT_AUDIT="${WORK_DIR}/audit_boot"
  rm -rf "${BOOT_AUDIT}"
  mkdir -p "${BOOT_AUDIT}"
  cp -f "${IMAGES_DIR}/boot.img" "${BOOT_AUDIT}/boot.img"
  (
    cd "${BOOT_AUDIT}"
    magiskboot unpack boot.img >/dev/null 2>&1
    gzip -dc kernel > kernel_raw 2>/dev/null || lz4 -dc kernel > kernel_raw 2>/dev/null || cp -f kernel kernel_raw
  )
  BOOT_UTS="$(python3 - "${BOOT_AUDIT}/kernel_raw" <<'PYEOF'
import re, sys
data = open(sys.argv[1], "rb").read()
m = re.search(rb"Linux version ([0-9]+\.[0-9]+\.[0-9]+[^\s\x00]*)", data)
print(m.group(1).decode("ascii", errors="replace") if m else "")
PYEOF
)"
  rm -rf "${BOOT_AUDIT}"
  [ -n "${BOOT_UTS}" ] || fail_check 7 "Could not extract UTS_RELEASE from repacked boot.img"

  # Verify Stage-1 vendor_boot ramdisk .ko modules match BOOT_UTS or GKI KMI CRCs
  if [ -d "${VB_AUDIT:-}/ext" ]; then
    python3 - "${VB_AUDIT}/ext" "${BOOT_UTS}" "${VDLKM_MNT}/lib/modules" <<'PYEOF' || fail_check 7 "Incompatible Stage-1 vendor_boot ramdisk module detected"
import os, re, subprocess, sys
ext_dir, uts, vdlkm_mod_dir = sys.argv[1:4]

def read_modversions(ko_path):
    try:
        out = subprocess.check_output(["modprobe", "--dump-modversions", ko_path], text=True, stderr=subprocess.DEVNULL)
        return {l.split()[1]: l.split()[0].lower() for l in out.splitlines() if len(l.split()) >= 2}
    except Exception:
        return {}

ref_crcs = {}
if os.path.isdir(vdlkm_mod_dir):
    cnt = 0
    for fn in sorted(os.listdir(vdlkm_mod_dir)):
        if fn.endswith(".ko"):
            fp = os.path.join(vdlkm_mod_dir, fn)
            vm = subprocess.check_output(["modinfo", "-F", "vermagic", fp], text=True).strip()
            if vm.startswith(uts):
                ref_crcs.update(read_modversions(fp))
                cnt += 1
                if cnt >= 25:
                    break

for dp, _, fns in os.walk(ext_dir):
    for fn in fns:
        if not fn.endswith(".ko"):
            continue
        fp = os.path.join(dp, fn)
        vm = subprocess.check_output(["modinfo", "-F", "vermagic", fp], text=True).strip()
        if vm.startswith(uts):
            continue
        m_s = re.match(r"^(\d+\.\d+)\.\d+-(?:.*?-)?(android\d+)", vm)
        m_u = re.match(r"^(\d+\.\d+)\.\d+-(?:.*?-)?(android\d+)", uts)
        sc = read_modversions(fp)
        if not (m_s and m_u and m_s.groups() == m_u.groups() and sc):
            raise SystemExit(f"Incompatible Stage-1 {fn}: vermagic='{vm}' != '{uts}'")
        if "module_layout" in sc and "module_layout" in ref_crcs and sc["module_layout"] != ref_crcs["module_layout"]:
            raise SystemExit(f"module_layout CRC mismatch on {fn}")
        mism = [k for k, v in sc.items() if k in ref_crcs and ref_crcs[k] != v]
        if mism:
            raise SystemExit(f"Symbol CRC mismatch on {fn}: {mism[:3]}")
PYEOF
  fi
  rm -rf "${VB_AUDIT:-}"

  # Verify at least the injected AirStorm modules in vendor_dlkm match BOOT_UTS
  if [ -n "${VDLKM_MNT}" ] && [ -d "${VDLKM_MNT}/lib/modules" ]; then
    match_cnt=0
    while IFS= read -r vko; do
      [ -n "${vko}" ] || continue
      vm="$(modinfo -F vermagic "${vko}" 2>/dev/null || true)"
      [[ "${vm}" == "${BOOT_UTS}"* ]] && match_cnt=$((match_cnt + 1))
    done < <(sudo find "${VDLKM_MNT}/lib/modules" -maxdepth 1 -type f -name "*.ko" | head -n 40)
    [ "${match_cnt}" -gt 0 ] || fail_check 7 "No .ko files in vendor_dlkm matched UTS_RELEASE=${BOOT_UTS}"
  fi
  pass_check 7 "boot.img UTS_RELEASE (${BOOT_UTS}) matches injected .ko modules & 0 Stage-1 mismatches"
else
  rm -rf "${VB_AUDIT:-}"
  pass_check 7 "Custom kernel check skipped (install_custom_kernel=false)"
fi

# Check 8: modules.dep and modules.load inside vendor_dlkm/lib/modules/ reference only existing .ko files
if [ -n "${VDLKM_MNT}" ] && [ -d "${VDLKM_MNT}/lib/modules" ]; then
  sudo python3 - "${VDLKM_MNT}/lib/modules" <<'PYEOF'
import os, sys
mod_dir = sys.argv[1]
existing = {f for f in os.listdir(mod_dir) if f.endswith(".ko")}
dep_file = os.path.join(mod_dir, "modules.dep")
load_file = os.path.join(mod_dir, "modules.load")

if os.path.isfile(dep_file):
    for line in open(dep_file, "r", encoding="utf-8"):
        line = line.strip()
        if not line or ":" not in line:
            continue
        tgt, deps = line.split(":", 1)
        for tok in [tgt] + deps.split():
            bn = os.path.basename(tok.strip())
            if bn and bn not in existing:
                raise SystemExit(f"modules.dep references missing .ko: {bn}")

if os.path.isfile(load_file):
    for line in open(load_file, "r", encoding="utf-8"):
        bn = os.path.basename(line.strip())
        if bn and not bn.startswith("#") and bn not in existing:
            raise SystemExit(f"modules.load references missing .ko: {bn}")
PYEOF
  pass_check 8 "modules.dep and modules.load reference only existing .ko files"
else
  pass_check 8 "vendor_dlkm/lib/modules not present (skipped)"
fi

# Check 9: verify_selinux_ctx across sample files
SE_SAMPLES=()
[ -f "${SYS_ROOT}/bin/init" ] && SE_SAMPLES+=("${SYS_ROOT}/bin/init")
[ -f "${SYS_MNT}/init" ] && SE_SAMPLES+=("${SYS_MNT}/init")
first_vfstab="$(sudo find "${VENDOR_MNT}/etc" -maxdepth 2 -type f -name "fstab.*" | head -n1 || true)"
[ -n "${first_vfstab}" ] && SE_SAMPLES+=("${first_vfstab}")
if [ -n "${VDLKM_MNT}" ] && [ -d "${VDLKM_MNT}/lib/modules" ]; then
  first_ko="$(sudo find "${VDLKM_MNT}/lib/modules" -maxdepth 1 -type f -name "*.ko" | head -n1 || true)"
  [ -n "${first_ko}" ] && SE_SAMPLES+=("${first_ko}")
  [ -f "${VDLKM_MNT}/lib/modules/modules.dep" ] && SE_SAMPLES+=("${VDLKM_MNT}/lib/modules/modules.dep")
fi
[ "${INSTALL_VANADIUM}" = "true" ] && {
  SE_SAMPLES+=("${PRODUCT_MNT}/app/VanadiumWebView/VanadiumWebView.apk")
  SE_SAMPLES+=("${PRODUCT_MNT}/overlay/VanadiumWebViewOverlay.apk")
}
[ "${INSTALL_VIA_BROWSER}" = "true" ] && SE_SAMPLES+=("${PRODUCT_MNT}/app/ViaBrowser/ViaBrowser.apk")
[ "${INSTALL_GBOARD_USER}" = "true" ] && SE_SAMPLES+=("${PRODUCT_MNT}/data-app/Gboard/Gboard.apk")
if [ "${INSTALL_UI_SOUNDS}" = "true" ]; then
  first_ui="$(sudo find "${MI_EXT_MNT:-${PRODUCT_MNT}}" "${PRODUCT_MNT}" "${SYS_ROOT}" -path "*/media/audio/ui/*" -type f 2>/dev/null | head -n1 || true)"
  [ -n "${first_ui}" ] && SE_SAMPLES+=("${first_ui}")
fi
for sp in "${SE_SAMPLES[@]}"; do
  verify_selinux_ctx "${sp}" || fail_check 9 "SELinux xattr invalid/missing on ${sp}"
done
# Verify init was NOT flattened to system_file (catches silent fsck.erofs --extract context loss)
if [ -f "${SYS_ROOT}/bin/init" ]; then
  init_ctx="$(get_selinux_ctx "${SYS_ROOT}/bin/init" 2>/dev/null || true)"
  [ "${init_ctx}" = "u:object_r:init_exec:s0" ] \
    || fail_check 9 "SELinux context on ${SYS_ROOT}/bin/init is '${init_ctx}' (expected u:object_r:init_exec:s0)"
fi
pass_check 9 "verify_selinux_ctx passed on all ${#SE_SAMPLES[@]} cross-partition sample files (init_exec verified)"

# Check 10: Protected core packages exist
find_any_pkg_dir() {
  local found=1
  local name root
  for name in "$@"; do
    for root in "${SYS_ROOT}" "${PRODUCT_MNT}" "${SYSTEM_EXT_MNT}" "${MI_EXT_MNT}"; do
      [ -n "${root}" ] && [ -d "${root}" ] || continue
      if sudo find "${root}" -maxdepth 4 -type d -name "${name}" 2>/dev/null | grep -q .; then
        return 0
      fi
    done
  done
  return "${found}"
}

find_any_pkg_dir "Phonesky" || fail_check 10 "Protected core package missing: Phonesky"
find_any_pkg_dir "MiuiSystemUI" || fail_check 10 "Protected core package missing: MiuiSystemUI"
find_any_pkg_dir "TeleService" "MtkTeleService" || fail_check 10 "Protected core package missing: TeleService/MtkTeleService"
find_any_pkg_dir "PrebuiltGmsCore" "GmsCore" "PrebuiltGmsCoreSc" || fail_check 10 "Protected GMS core missing"
find_any_pkg_dir "MiuiContacts" "Contacts" "MIUIContactsTGlobal" "ContactsHyperOS*" || fail_check 10 "Protected Xiaomi Contacts missing"
find_any_pkg_dir "InCallUI" "InCallUIPhoneGlobalHyperOS" "InCallUIHyperOS*" || fail_check 10 "Protected Xiaomi InCallUI missing"
find_any_pkg_dir "MiuiGallery" "MIUIGalleryGlobal" "GalleryHyperOS*" || fail_check 10 "Kept Group 4 app missing: Mi Gallery"
find_any_pkg_dir "DeskClock" "MIUIDeskClockGlobal" "DeskClockHyperOS*" || fail_check 10 "Kept Group 4 app missing: Clock"
find_any_pkg_dir "ThemeManager" "MIUIThemeManagerGlobal" "ThemeManagerHyperOS*" || fail_check 10 "Kept Group 4 app missing: Themes"
if [ "${REMOVE_SECURITY_CENTER}" != "true" ]; then
  find_any_pkg_dir "SecurityCenter" "MIUISecurityCenterGlobal" "SecurityCenterHyperOS*" || fail_check 10 "Protected SecurityCenter missing while remove_security_center=false"
fi
pass_check 10 "All protected core Google, Xiaomi Dialer, and HyperOS packages verified present"

# Check 11: VanadiumWebViewOverlay.apk, ViaBrowser.apk, Gboard.apk, and UI.zip audio integrity
if [ "${INSTALL_VANADIUM}" = "true" ]; then
  apksigner verify "${PRODUCT_MNT}/app/VanadiumWebView/VanadiumWebView.apk" >/dev/null \
    || fail_check 11 "VanadiumWebView.apk signature verification failed"
  apksigner verify "${PRODUCT_MNT}/overlay/VanadiumWebViewOverlay.apk" >/dev/null \
    || fail_check 11 "VanadiumWebViewOverlay.apk signature verification failed"
fi
if [ "${INSTALL_VIA_BROWSER}" = "true" ]; then
  apksigner verify "${PRODUCT_MNT}/app/ViaBrowser/ViaBrowser.apk" >/dev/null \
    || fail_check 11 "ViaBrowser.apk signature verification failed"
fi
if [ "${INSTALL_GBOARD_USER}" = "true" ]; then
  apksigner verify "${PRODUCT_MNT}/data-app/Gboard/Gboard.apk" >/dev/null \
    || fail_check 11 "Gboard.apk signature verification failed"
fi
if [ "${INSTALL_UI_SOUNDS}" = "true" ]; then
  ui_cnt="$(sudo find "${MI_EXT_MNT:-${PRODUCT_MNT}}" "${PRODUCT_MNT}" "${SYS_ROOT}" -path "*/media/audio/ui/*" -type f -size +0c 2>/dev/null | wc -l)"
  [ "${ui_cnt}" -gt 0 ] || fail_check 11 "No non-zero UI audio files found after UI.zip install"
fi
# Validate DEX headers in framework JARs (catches corrupt smali dex 041 headers that crash ART/zygote64)
for jar_chk in \
  "${SYS_ROOT}/framework/framework.jar" \
  "${SYS_ROOT}/framework/services.jar" \
  "${SYSTEM_EXT_MNT}/framework/miui-services.jar" \
  "${SYS_ROOT}/framework/miui-services.jar"; do
  [ -n "${jar_chk}" ] && [ -f "${jar_chk}" ] || continue
  sudo python3 - "${jar_chk}" <<'PYEOF' || fail_check 11 "Corrupt DEX header inside ${jar_chk}"
import struct, sys, zipfile
jp = sys.argv[1]
with zipfile.ZipFile(jp) as z:
    for n in sorted(z.namelist()):
        if not n.endswith(".dex"):
            continue
        b = z.read(n)
        magic = b[:8]
        if not magic.startswith(b"dex\n"):
            raise SystemExit(f"{jp}:{n}: invalid magic {magic!r}")
        file_sz = struct.unpack_from("<I", b, 32)[0]
        hdr_sz = struct.unpack_from("<I", b, 36)[0]
        if file_sz != len(b):
            raise SystemExit(f"{jp}:{n}: file_size {file_sz} != {len(b)}")
        if magic == b"dex\n041\x00":
            if hdr_sz != 120 or len(b) < 120:
                raise SystemExit(f"{jp}:{n}: corrupt dex 041 header_size={hdr_sz} (expected 120)")
            csz, hoff = struct.unpack_from("<II", b, 112)
            if csz != len(b) or hoff != 0:
                raise SystemExit(f"{jp}:{n}: corrupt dex 041 container_size={csz} hdr_off={hoff} (len={len(b)})")
        elif hdr_sz != 112:
            raise SystemExit(f"{jp}:{n}: unexpected header_size={hdr_sz} for {magic!r}")
PYEOF
done
pass_check 11 "Vanadium overlay, Via Browser, Gboard user app, UI audio, and framework DEX headers passed integrity checks"

umount_all_ext4

# Check 12: HyperOSLite-* flash script & staged image safety audit
FLASH_SH="${WORK_DIR}/flash_scripts/HyperOSLite-Flash.sh"
FLASH_BAT="${WORK_DIR}/flash_scripts/HyperOSLite-Flash.bat"
FLASH_WIPE_SH="${WORK_DIR}/flash_scripts/HyperOSLite-Flash-WipeData.sh"
FLASH_WIPE_BAT="${WORK_DIR}/flash_scripts/HyperOSLite-Flash-WipeData.bat"
[ -f "${FLASH_SH}" ] && [ -f "${FLASH_BAT}" ] && [ -f "${FLASH_WIPE_SH}" ] && [ -f "${FLASH_WIPE_BAT}" ] \
  || fail_check 12 "Generated HyperOSLite-* flash scripts missing"

for fscript in "${FLASH_SH}" "${FLASH_BAT}" "${FLASH_WIPE_SH}" "${FLASH_WIPE_BAT}"; do
  python3 - "${fscript}" <<'PYEOF' || fail_check 12 "Forbidden fastboot command or critical partition reference found in ${fscript}"
import re, sys

path = sys.argv[1]
ALLOWED_ERASE = {"userdata", "metadata", "misc"}
BAD_RE = re.compile(
    r"(oem\s+lock|flashing\s+lock|"
    r"\b(preloader[a-z0-9_]*|xbl[a-z0-9_]*|abl[a-z0-9_]*|nvram|nvdata|nvcfg|"
    r"persist|protect1|protect2|proinfo|seccfg|frp|otp|lk[0-9]*|tz|tee)\b)",
    re.I,
)
for lineno, raw in enumerate(open(path, "r", encoding="utf-8", errors="replace"), 1):
    s = raw.strip()
    if not s or s.startswith("#") or re.match(r"^(REM\b|::)", s, re.I):
        continue
    if BAD_RE.search(s):
        raise SystemExit(f"{path}:{lineno}: forbidden command/partition: {s}")
    m_erase = re.search(r"\bfastboot\s+erase\s+(\S+)", s, re.I)
    if m_erase and m_erase.group(1).lower() not in ALLOWED_ERASE:
        raise SystemExit(f"{path}:{lineno}: forbidden fastboot erase target '{m_erase.group(1)}'")
    if re.search(r"\bfastboot\s+-w\b", s, re.I):
        raise SystemExit(f"{path}:{lineno}: forbidden 'fastboot -w' (breaks Termux without make_f2fs)")
    if re.search(r"--disable-(?:verity|verification).*vbmeta", s, re.I):
        raise SystemExit(f"{path}:{lineno}: client-side AVB rewrite flags forbidden on vbmeta (pre-patched to Flags: 3)")
PYEOF
done

for crit in preloader* xbl* abl* nvram* nvdata* nvcfg* persist* protect* proinfo* seccfg* frp* otp* lk* tz* tee*; do
  if compgen -G "${IMAGES_DIR}/${crit}" >/dev/null 2>&1; then
    fail_check 12 "Critical/bootloader image ${crit} found in staged ${IMAGES_DIR}"
  fi
done
pass_check 12 "HyperOSLite-* installers & staged images verified (no lock, no preloader/bootloader, no nvram/persist/critical partitions)"

log_info "ALL 12 PRE-PACKAGE SAFETY AUDIT CHECKS PASSED."
