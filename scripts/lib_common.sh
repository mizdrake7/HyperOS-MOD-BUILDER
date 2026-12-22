#!/usr/bin/env bash
# Shared helpers for EXT4-RW-MOD-DEBLOAT-ROM-BUILDER (Ubuntu 26.04)

set -euo pipefail

# Core directories (can be overridden by environment)
REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
WORK_DIR="${WORK_DIR:-${REPO_ROOT}/work}"
TOOLS_DIR="${TOOLS_DIR:-${REPO_ROOT}/tools}"
PREBUILTS_DIR="${PREBUILTS_DIR:-${REPO_ROOT}/prebuilts}"
CONFIG_DIR="${CONFIG_DIR:-${REPO_ROOT}/config}"
IMAGES_DIR="${IMAGES_DIR:-${WORK_DIR}/images}"
RAW_PARTS_DIR="${RAW_PARTS_DIR:-${WORK_DIR}/partitions_raw}"
EXT4_PARTS_DIR="${EXT4_PARTS_DIR:-${WORK_DIR}/partitions_ext4}"
MNT_ROOT="${MNT_ROOT:-${WORK_DIR}/mnt}"
REPORT_DIR="${REPORT_DIR:-${WORK_DIR}/reports}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/out}"
MOUNT_TRACK_FILE="${MOUNT_TRACK_FILE:-${WORK_DIR}/.mounted_paths}"

export REPO_ROOT WORK_DIR TOOLS_DIR PREBUILTS_DIR CONFIG_DIR
export IMAGES_DIR RAW_PARTS_DIR EXT4_PARTS_DIR MNT_ROOT REPORT_DIR OUT_DIR MOUNT_TRACK_FILE

if [ -d "${TOOLS_DIR}/bin" ]; then
  case ":${PATH}:" in
    *":${TOOLS_DIR}/bin:"*) ;;
    *) export PATH="${TOOLS_DIR}/bin:${PATH}" ;;
  esac
fi

ensure_work_dirs() {
  mkdir -p "${WORK_DIR}" "${TOOLS_DIR}/bin" "${IMAGES_DIR}" "${RAW_PARTS_DIR}" \
           "${EXT4_PARTS_DIR}" "${MNT_ROOT}" "${REPORT_DIR}" "${OUT_DIR}"
}

log_info() {
  printf '[INFO] [%s] %s\n' "$(date -u +'%H:%M:%S')" "$*"
}

log_warn() {
  printf '[WARN] [%s] %s\n' "$(date -u +'%H:%M:%S')" "$*" >&2
}

log_error() {
  printf '[ERROR] [%s] %s\n' "$(date -u +'%H:%M:%S')" "$*" >&2
}

die() {
  log_error "$*"
  exit 1
}

log_stage() {
  printf '\n========================================================================\n'
  printf '[STAGE] %s\n' "$*"
  printf '========================================================================\n'
}

print_disk_space() {
  local label="${1:-Disk status}"
  log_info "${label}:"
  df -h "${REPO_ROOT}" || df -h .
}

append_summary() {
  local line="${1:-}"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "${line}" >> "${GITHUB_STEP_SUMMARY}"
  fi
}

track_mount() {
  local mnt="$1"
  mkdir -p "$(dirname "${MOUNT_TRACK_FILE}")"
  touch "${MOUNT_TRACK_FILE}"
  if ! grep -qxF "${mnt}" "${MOUNT_TRACK_FILE}" 2>/dev/null; then
    printf '%s\n' "${mnt}" >> "${MOUNT_TRACK_FILE}"
  fi
}

untrack_mount() {
  local mnt="$1"
  if [ -f "${MOUNT_TRACK_FILE}" ]; then
    local tmp
    tmp="$(mktemp)"
    grep -vxF "${mnt}" "${MOUNT_TRACK_FILE}" > "${tmp}" || true
    mv -f "${tmp}" "${MOUNT_TRACK_FILE}"
  fi
}

umount_tracked() {
  local mnt="$1"
  local loop_dev=""
  if mountpoint -q "${mnt}" 2>/dev/null; then
    loop_dev="$(findmnt -n -o SOURCE --target "${mnt}" 2>/dev/null || true)"
    sync
    if ! sudo umount "${mnt}" 2>/dev/null; then
      log_warn "Normal umount busy for ${mnt}, retrying after sync..."
      sleep 1
      sudo umount "${mnt}" 2>/dev/null || sudo umount -l "${mnt}" 2>/dev/null || true
    fi
  fi
  if [ -n "${loop_dev}" ] && [[ "${loop_dev}" == /dev/loop* ]]; then
    sudo losetup -d "${loop_dev}" 2>/dev/null || true
  fi
  untrack_mount "${mnt}"
}

cleanup_mounts() {
  if [ -f "${MOUNT_TRACK_FILE}" ]; then
    local mnts=()
    while IFS= read -r line; do
      [ -n "${line}" ] && mnts+=("${line}")
    done < "${MOUNT_TRACK_FILE}"
    local i
    for (( i=${#mnts[@]}-1; i>=0; i-- )); do
      umount_tracked "${mnts[$i]}"
    done
  fi
}

register_cleanup_trap() {
  trap cleanup_mounts EXIT INT TERM
}

mount_ro() {
  local img="$1"
  local mnt="$2"
  local fstype="${3:-}"
  sudo mkdir -p "${mnt}"
  if mountpoint -q "${mnt}" 2>/dev/null; then
    umount_tracked "${mnt}"
  fi
  track_mount "${mnt}"
  if [ -n "${fstype}" ]; then
    sudo mount -t "${fstype}" -o loop,ro "${img}" "${mnt}" >&2
  else
    sudo mount -o loop,ro "${img}" "${mnt}" >&2
  fi
}

mount_rw() {
  local img="$1"
  local mnt="$2"
  sudo mkdir -p "${mnt}"
  if mountpoint -q "${mnt}" 2>/dev/null; then
    umount_tracked "${mnt}"
  fi
  track_mount "${mnt}"
  sudo mount -t ext4 -o loop,rw "${img}" "${mnt}" >&2
}

mount_ext4_rw_dir() {
  local part_name="$1"
  local img="${EXT4_PARTS_DIR}/${part_name}.img"
  local mnt="${MNT_ROOT}/${part_name}"
  if [ ! -f "${img}" ]; then
    return 1
  fi
  if ! mountpoint -q "${mnt}" 2>/dev/null; then
    mount_rw "${img}" "${mnt}" >&2
  fi
  printf '%s\n' "${mnt}"
}

umount_all_ext4() {
  cleanup_mounts
}

# System-As-Root (SAR) path resolver: returns <mnt>/system or <mnt>
resolve_sys_root() {
  local sys_mnt="$1"
  if [ -d "${sys_mnt}/system/priv-app" ]; then
    printf '%s/system\n' "${sys_mnt}"
  else
    printf '%s\n' "${sys_mnt}"
  fi
}

# SELinux xattr helpers using Python os.setxattr/os.getxattr (no chcon on Ubuntu 26.04)
set_selinux_ctx() {
  local target_path="$1"
  local ctx="$2"
  sudo python3 - "$target_path" "$ctx" <<'PYEOF'
import os, sys
path, ctx = sys.argv[1], sys.argv[2]
val = (ctx.rstrip("\x00") + "\x00").encode("ascii")
os.setxattr(path, "security.selinux", val, follow_symlinks=False)
PYEOF
}

get_selinux_ctx() {
  local target_path="$1"
  sudo python3 - "$target_path" <<'PYEOF'
import os, sys
path = sys.argv[1]
try:
    val = os.getxattr(path, "security.selinux", follow_symlinks=False)
    print(val.rstrip(b"\x00").decode("ascii", errors="replace"))
except OSError:
    sys.exit(1)
PYEOF
}

copy_selinux_ctx() {
  local ref_file="$1"
  local target_file="$2"
  local fallback_ctx="${3:-u:object_r:system_file:s0}"
  sudo python3 - "$ref_file" "$target_file" "$fallback_ctx" <<'PYEOF'
import os, sys
ref_path, dst_path, fallback = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    val = os.getxattr(ref_path, "security.selinux", follow_symlinks=False)
    if not val or b"unlabeled" in val:
        raise ValueError("invalid reference context")
except Exception:
    val = (fallback.rstrip("\x00") + "\x00").encode("ascii")
os.setxattr(dst_path, "security.selinux", val, follow_symlinks=False)
PYEOF
}

verify_selinux_ctx() {
  local target_path="$1"
  sudo python3 - "$target_path" <<'PYEOF'
import os, sys
path = sys.argv[1]
try:
    val = os.getxattr(path, "security.selinux", follow_symlinks=False).rstrip(b"\x00").decode("ascii")
except OSError as exc:
    print(f"Missing security.selinux on {path}: {exc}", file=sys.stderr)
    sys.exit(1)
if not val or "unlabeled" in val:
    print(f"Invalid security.selinux '{val}' on {path}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

# Download helper using curl (reliable for APKs/small files) or aria2c (fast multi-conn for ROMs)
download_file() {
  local url="$1"
  local dest="$2"
  local mode="${3:-auto}"
  local dir name
  dir="$(dirname "${dest}")"
  name="$(basename "${dest}")"
  mkdir -p "${dir}"
  if [[ "${url}" == file://* ]]; then
    cp -f "${url#file://}" "${dest}"
    return 0
  fi
  if [ -f "${url}" ]; then
    cp -f "${url}" "${dest}"
    return 0
  fi
  if [ "${mode}" != "curl" ] && [[ "${url}" != *.apk* ]] && command -v aria2c >/dev/null 2>&1; then
    if aria2c -x16 -s16 -k1M --file-allocation=none --connect-timeout=15 --timeout=30 \
      --max-tries=3 --retry-wait=3 -d "${dir}" -o "${name}" "${url}"; then
      return 0
    fi
    rm -f "${dest}" "${dest}.aria2"
    log_warn "aria2c failed/stalled for ${url}; falling back to curl..."
  fi
  if curl -fsSL --connect-timeout 15 --max-time 600 --retry 3 --retry-delay 3 \
    -A "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" \
    -o "${dest}" "${url}"; then
    return 0
  fi
  rm -f "${dest}"
  python3 - "${url}" "${dest}" <<'PYEOF'
import shutil, sys, urllib.request
url, dst = sys.argv[1], sys.argv[2]
req = urllib.request.Request(
    url,
    headers={"User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"}
)
with urllib.request.urlopen(req, timeout=120) as resp, open(dst, "wb") as out:
    shutil.copyfileobj(resp, out, length=1024 * 1024)
PYEOF
}

# Detect HyperOS major version & Android release/SDK across mounted ROM partitions
detect_rom_versions() {
  local sys_root="${1:-}"
  local product_mnt="${2:-}"
  local mi_ext_mnt="${3:-}"
  local system_ext_mnt="${4:-}"
  local env_out="${WORK_DIR}/rom_versions.env"

  local parsed
  parsed="$(sudo python3 - "${sys_root}" "${product_mnt}" "${mi_ext_mnt}" "${system_ext_mnt}" <<'PYEOF'
import os, re, sys

roots = [r for r in sys.argv[1:] if r and os.path.isdir(r)]
prop_paths = []
for r in roots:
    for rel in ("build.prop", "etc/build.prop", "product/etc/build.prop", "system/build.prop"):
        p = os.path.join(r, rel)
        if os.path.isfile(p) and p not in prop_paths:
            prop_paths.append(p)

props = {}
keys = (
    "ro.mi.os.version.name",
    "ro.mi.os.version.incremental",
    "ro.build.version.incremental",
    "ro.product.build.version.incremental",
    "ro.system.build.version.incremental",
    "ro.build.version.release",
    "ro.product.build.version.release",
    "ro.system.build.version.release",
    "ro.build.version.sdk",
    "ro.product.build.version.sdk",
    "ro.system.build.version.sdk",
)
for p in prop_paths:
    try:
        for line in open(p, "r", encoding="utf-8", errors="replace"):
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            if k in keys and k not in props and v.strip():
                props[k] = v.strip()
    except OSError:
        pass

mi_os = (
    props.get("ro.mi.os.version.name")
    or props.get("ro.mi.os.version.incremental")
    or props.get("ro.build.version.incremental")
    or props.get("ro.product.build.version.incremental")
    or props.get("ro.system.build.version.incremental")
    or "unknown"
)
inc = (
    props.get("ro.build.version.incremental")
    or props.get("ro.product.build.version.incremental")
    or props.get("ro.system.build.version.incremental")
    or mi_os
)

hyperos_major = "unknown"
for src in (mi_os, inc):
    m = re.search(r"(?:OS)?(\d+)\.", src)
    if m:
        hyperos_major = m.group(1)
        break

android_rel = (
    props.get("ro.build.version.release")
    or props.get("ro.product.build.version.release")
    or props.get("ro.system.build.version.release")
    or "15"
)
# Normalize e.g. "15" or "16" or "17"
m_rel = re.match(r"(\d+)", android_rel)
android_rel_num = m_rel.group(1) if m_rel else "15"

android_sdk = (
    props.get("ro.build.version.sdk")
    or props.get("ro.product.build.version.sdk")
    or props.get("ro.system.build.version.sdk")
    or ""
)
if not android_sdk.isdigit():
    sdk_map = {"14": "34", "15": "35", "16": "36", "17": "37"}
    android_sdk = sdk_map.get(android_rel_num, "35")

print(f'HYPEROS_MAJOR="{hyperos_major}"')
print(f'HYPEROS_VERSION="{mi_os}"')
print(f'HYPEROS_INCREMENTAL="{inc}"')
print(f'ANDROID_RELEASE="{android_rel_num}"')
print(f'ANDROID_SDK="{android_sdk}"')
PYEOF
)"
  printf '%s\n' "${parsed}" > "${env_out}"
  # shellcheck source=/dev/null
  source "${env_out}"
  export HYPEROS_MAJOR HYPEROS_VERSION HYPEROS_INCREMENTAL ANDROID_RELEASE ANDROID_SDK
  log_info "Detected ROM version: HyperOS ${HYPEROS_MAJOR} (${HYPEROS_VERSION}), Android ${ANDROID_RELEASE} (SDK ${ANDROID_SDK})"
}

# Resolve asset from URL -> ./<name> -> ./prebuilts/<name> -> glob in prebuilts
resolve_asset() {
  local url="$1"
  local filename="$2"
  local dest="$3"
  local prebuilt_glob="${4:-}"

  if [ -n "${url}" ]; then
    log_info "Downloading ${filename} from provided URL..."
    download_file "${url}" "${dest}"
    return 0
  fi
  if [ -f "${REPO_ROOT}/${filename}" ]; then
    log_info "Using workspace asset: ${REPO_ROOT}/${filename}"
    cp -f "${REPO_ROOT}/${filename}" "${dest}"
    return 0
  fi
  if [ -f "${PREBUILTS_DIR}/${filename}" ]; then
    log_info "Using prebuilts asset: ${PREBUILTS_DIR}/${filename}"
    cp -f "${PREBUILTS_DIR}/${filename}" "${dest}"
    return 0
  fi
  if [ -n "${prebuilt_glob}" ]; then
    local newest=""
    newest="$(find "${PREBUILTS_DIR}" -maxdepth 1 -type f -name "${prebuilt_glob}" -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n1 | cut -d' ' -f2- || true)"
    if [ -n "${newest}" ] && [ -f "${newest}" ]; then
      log_info "Using matched prebuilt asset: ${newest}"
      cp -f "${newest}" "${dest}"
      return 0
    fi
  fi
  return 1
}

# Detect list of unpacked EXT4 partition names
list_ext4_partitions() {
  local f
  for f in "${EXT4_PARTS_DIR}"/*.img; do
    [ -e "$f" ] || continue
    basename "$f" .img
  done
}
