#!/usr/bin/env bash
# Stage 05b: Integrate custom kernel + dual-stage modules (vendor_boot ramdisk + vendor_dlkm)
# MUST run BEFORE 07_patch_fstab_vbmeta.sh

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 05b: Custom Kernel & Dual-Stage Module Integration"

INSTALL_CUSTOM_KERNEL="${INSTALL_CUSTOM_KERNEL:-true}"
KERNEL_ZIP_URL="${KERNEL_ZIP_URL:-}"
KERNEL_INFO_ENV="${WORK_DIR}/kernel_info.env"
KERNEL_REPORT="${REPORT_DIR}/kernel_report.txt"

if [ "${INSTALL_CUSTOM_KERNEL}" != "true" ]; then
  log_info "INSTALL_CUSTOM_KERNEL=false; skipping kernel integration."
  cat > "${KERNEL_INFO_ENV}" <<'EOF'
KERNEL_INTEGRATED=false
UTS_RELEASE=""
STAGE2_WARNINGS=0
EOF
  exit 0
fi

KERNEL_ZIP="${WORK_DIR}/custom_kernel.zip"
rm -f "${KERNEL_ZIP}"
resolve_asset "${KERNEL_ZIP_URL}" "AirStorm-Nethunter-OSS-20261209-1434-OC.zip" "${KERNEL_ZIP}" "*AirStorm*.zip" \
  || die "install_custom_kernel=true but no kernel archive found via kernel_zip_url, root, or ./prebuilts/"

KEXT="${WORK_DIR}/kernel_extract"
rm -rf "${KEXT}"
mkdir -p "${KEXT}"
unzip -q -o "${KERNEL_ZIP}" -d "${KEXT}"

# 1. Detect kernel image binary
KERNEL_IMG=""
for cand in Image.gz-dtb Image.lz4-dtb Image.gz Image.lz4 Image; do
  found="$(find "${KEXT}" -maxdepth 2 -type f -name "${cand}" | head -n1 || true)"
  if [ -n "${found}" ]; then
    KERNEL_IMG="${found}"
    break
  fi
done
[ -n "${KERNEL_IMG}" ] || die "No kernel binary (Image/Image.gz/Image.lz4/-dtb) found in kernel zip"
log_info "Found kernel image: $(basename "${KERNEL_IMG}")"

# Decompress kernel to read exact UTS_RELEASE
DECOMP_KERNEL="${WORK_DIR}/kernel_decompressed.bin"
rm -f "${DECOMP_KERNEL}"
case "$(basename "${KERNEL_IMG}")" in
  Image.gz*) gzip -dc "${KERNEL_IMG}" > "${DECOMP_KERNEL}" 2>/dev/null || cp -f "${KERNEL_IMG}" "${DECOMP_KERNEL}" ;;
  Image.lz4*) lz4 -dc "${KERNEL_IMG}" > "${DECOMP_KERNEL}" 2>/dev/null || cp -f "${KERNEL_IMG}" "${DECOMP_KERNEL}" ;;
  *) cp -f "${KERNEL_IMG}" "${DECOMP_KERNEL}" ;;
esac

UTS_RELEASE="$(python3 - "${DECOMP_KERNEL}" "${KEXT}" <<'PYEOF'
import os, re, sys
data = open(sys.argv[1], "rb").read()
m = re.search(rb"Linux version ([0-9]+\.[0-9]+\.[0-9]+[^\s\x00]*)", data)
if m:
    print(m.group(1).decode("ascii", errors="replace"))
    sys.exit(0)
krel = os.path.join(sys.argv[2], "nh_modules", "krel")
if os.path.isfile(krel):
    print(open(krel, "r", encoding="utf-8").read().strip())
    sys.exit(0)
sys.exit(1)
PYEOF
)" || die "Failed to extract UTS_RELEASE from kernel image"
log_info "Kernel UTS_RELEASE: ${UTS_RELEASE}"

# 2. Update boot.img with new kernel
BOOT_WORK="${WORK_DIR}/boot_work"
rm -rf "${BOOT_WORK}"
mkdir -p "${BOOT_WORK}"
cp -f "${IMAGES_DIR}/boot.img" "${BOOT_WORK}/boot.img"
(
  cd "${BOOT_WORK}"
  magiskboot unpack boot.img
  cp -f "${KERNEL_IMG}" kernel
  magiskboot repack boot.img boot_new.img
  # Verify repacked header
  mkdir -p verify
  cp -f boot_new.img verify/
  cd verify
  magiskboot unpack boot_new.img >/dev/null
)
mv -f "${BOOT_WORK}/boot_new.img" "${IMAGES_DIR}/boot.img"
rm -rf "${BOOT_WORK}"
log_info "Updated boot.img with custom kernel (${UTS_RELEASE})."

# 3. Handle optional dtbo.img & dtb
OPT_DTBO="$(find "${KEXT}" -maxdepth 2 -type f -name "dtbo.img" | head -n1 || true)"
if [ -n "${OPT_DTBO}" ]; then
  DTBO_MAGIC="$(od -An -tx1 -N4 "${OPT_DTBO}" | tr -d ' \n')"
  # DTBO header magic 0xd7b7ab1e (BE) or LE
  if [ "${DTBO_MAGIC}" = "d7b7ab1e" ] || [ "${DTBO_MAGIC}" = "1eabb7d7" ]; then
    cp -f "${OPT_DTBO}" "${IMAGES_DIR}/dtbo.img"
    log_info "Replaced dtbo.img from kernel zip (magic=${DTBO_MAGIC})."
  else
    die "Invalid dtbo.img magic (${DTBO_MAGIC}) in kernel zip"
  fi
fi
OPT_DTB="$(find "${KEXT}" -maxdepth 2 -type f -name "dtb" | head -n1 || true)"

# 4. Collect all .ko files from kernel zip, verify vermagic, and strip debug symbols if llvm-strip available
NEW_KO_DIR="${WORK_DIR}/new_ko_flat"
rm -rf "${NEW_KO_DIR}"
mkdir -p "${NEW_KO_DIR}"
STRIP_BIN="$(command -v llvm-strip || command -v aarch64-linux-gnu-strip || true)"
while IFS= read -r ko_path; do
  [ -n "${ko_path}" ] || continue
  dst_ko="${NEW_KO_DIR}/$(basename "${ko_path}")"
  if [ -n "${STRIP_BIN}" ]; then
    "${STRIP_BIN}" --strip-debug "${ko_path}" -o "${dst_ko}" 2>/dev/null || cp -f "${ko_path}" "${dst_ko}"
  else
    cp -f "${ko_path}" "${dst_ko}"
  fi
done < <(find "${KEXT}" -type f -name "*.ko" | sort)

NEW_KO_COUNT="$(find "${NEW_KO_DIR}" -maxdepth 1 -type f -name "*.ko" | wc -l)"
log_info "Collected ${NEW_KO_COUNT} .ko modules from kernel zip (strip=${STRIP_BIN:-none})."

# Helper to verify vermagic & extract __versions CRCs via python/modinfo
python3 - "${NEW_KO_DIR}" "${UTS_RELEASE}" <<'PYEOF'
import os, subprocess, sys
ko_dir, uts = sys.argv[1], sys.argv[2]
bad = []
for fn in sorted(os.listdir(ko_dir)):
    if not fn.endswith(".ko"):
        continue
    fp = os.path.join(ko_dir, fn)
    vm = subprocess.check_output(["modinfo", "-F", "vermagic", fp], text=True).strip()
    if not vm.startswith(uts + " ") and vm != uts:
        bad.append((fn, vm))
if bad:
    for fn, vm in bad[:10]:
        print(f"vermagic mismatch in {fn}: got '{vm}', expected '{uts}'", file=sys.stderr)
    raise SystemExit(1)
PYEOF
log_info "Verified vermagic=${UTS_RELEASE} on all ${NEW_KO_COUNT} kernel zip .ko modules."

# 5. Stage-1 sync: vendor_boot.img ramdisk/vendor_ramdisk .ko modules + optional dtb
VB_WORK="${WORK_DIR}/vendor_boot_kernel_work"
rm -rf "${VB_WORK}"
mkdir -p "${VB_WORK}"
cp -f "${IMAGES_DIR}/vendor_boot.img" "${VB_WORK}/vendor_boot.img"
(
  cd "${VB_WORK}"
  rc=0
  magiskboot unpack vendor_boot.img || rc=$?
  [ "${rc}" -eq 0 ] || [ "${rc}" -eq 3 ] || exit "${rc}"
)
if [ -n "${OPT_DTB}" ] && [ -f "${OPT_DTB}" ]; then
  cp -f "${OPT_DTB}" "${VB_WORK}/dtb"
  log_info "Replaced dtb inside vendor_boot.img."
fi

# Collect all cpio fragments (vendor_boot v4 supports vendor_ramdisk/*.cpio or ramdisk.cpio)
CPIO_FILES=()
while IFS= read -r cpio_f; do
  [ -n "${cpio_f}" ] && CPIO_FILES+=("${cpio_f}")
done < <(find "${VB_WORK}" -maxdepth 2 -type f -name "*.cpio" | sort)

STAGE1_REPLACED=0
STAGE1_HELD=0
STAGE1_KOS_FILE="${WORK_DIR}/stage1_kos.list"
: > "${STAGE1_KOS_FILE}"
XIAOMI_HOLD_FILE="${KEXT}/nh_modules/xiaomi_hold.list"

for cpio_f in "${CPIO_FILES[@]}"; do
  cpio_list="$(cpio -t --quiet < "${cpio_f}" 2>/dev/null || true)"
  ko_entries="$(printf '%s\n' "${cpio_list}" | grep -E '\.ko$' || true)"
  [ -n "${ko_entries}" ] || continue

  cpio_ext="${WORK_DIR}/cpio_inspect_$(basename "${cpio_f}")"
  rm -rf "${cpio_ext}"
  mkdir -p "${cpio_ext}"
  (
    cd "${cpio_ext}"
    cpio -idmu --quiet < "${cpio_f}" 2>/dev/null || true
  )

  # Detect stock Xiaomi vendor_boot proprietary ABI modules (mirroring AirStorm anykernel.sh)
  is_xiaomi_stock=0
  if [ -f "${cpio_ext}/lib/modules/mi-memory.ko" ] \
     || [ -f "${cpio_ext}/lib/modules/xm_smart_chg.ko" ] \
     || [ -f "${cpio_ext}/lib/modules/miev.ko" ]; then
    is_xiaomi_stock=1
  fi

  while IFS= read -r rel_ko; do
    [ -n "${rel_ko}" ] || continue
    rel_ko="${rel_ko#/}"
    bn="$(basename "${rel_ko}")"
    printf '%s\n' "${bn}" >> "${STAGE1_KOS_FILE}"

    hold_this=0
    if [ "${is_xiaomi_stock}" -eq 1 ] && [ -f "${XIAOMI_HOLD_FILE}" ] && grep -qxF "${bn}" "${XIAOMI_HOLD_FILE}"; then
      hold_this=1
    fi

    if [ "${hold_this}" -eq 0 ] && [ -f "${NEW_KO_DIR}/${bn}" ]; then
      magiskboot cpio "${cpio_f}" "add 0644 ${rel_ko} ${NEW_KO_DIR}/${bn}" >/dev/null 2>&1 \
        || magiskboot cpio "${cpio_f}" "add 0644 ${rel_ko} ${NEW_KO_DIR}/${bn}"
      STAGE1_REPLACED=$((STAGE1_REPLACED + 1))
    else
      # Unreplaced or held Stage-1 stock .ko -> MUST pass vermagic OR strict GKI KMI CRC gate
      stock_ko="${cpio_ext}/${rel_ko}"
      if [ -f "${stock_ko}" ]; then
        python3 - "${stock_ko}" "${UTS_RELEASE}" "${NEW_KO_DIR}" "${bn}" "${cpio_f}" <<'PYEOF'
import os, re, subprocess, sys
stock_ko, uts, new_ko_dir, bn, cpio_f = sys.argv[1:6]
vm = subprocess.check_output(["modinfo", "-F", "vermagic", stock_ko], text=True).strip()
if vm == uts or vm.startswith(uts + " "):
    sys.exit(0)

def read_modversions(ko_path):
    try:
        out = subprocess.check_output(["modprobe", "--dump-modversions", ko_path], text=True, stderr=subprocess.DEVNULL)
        crcs = {}
        for line in out.splitlines():
            parts = line.strip().split()
            if len(parts) >= 2:
                crcs[parts[1]] = parts[0].lower()
        return crcs
    except Exception:
        return {}

stock_crcs = read_modversions(stock_ko)
if not stock_crcs:
    print(f"STAGE-1 ABORT: Unreplaced module '{bn}' in {os.path.basename(cpio_f)} has vermagic '{vm}' != '{uts}' and no CONFIG_MODVERSIONS CRCs", file=sys.stderr)
    sys.exit(1)

ref_crcs = {}
for fn in sorted(os.listdir(new_ko_dir))[:30]:
    if fn.endswith(".ko"):
        ref_crcs.update(read_modversions(os.path.join(new_ko_dir, fn)))

# Verify same GKI major.minor + androidXX branch AND identical module_layout + symbol CRCs
m_stock = re.match(r"^(\d+\.\d+)\.\d+-(?:.*?-)?(android\d+)", vm)
m_uts = re.match(r"^(\d+\.\d+)\.\d+-(?:.*?-)?(android\d+)", uts)
if not (m_stock and m_uts and m_stock.groups() == m_uts.groups()):
    print(f"STAGE-1 ABORT: GKI ABI branch mismatch for '{bn}': '{vm}' vs '{uts}'", file=sys.stderr)
    sys.exit(1)

if "module_layout" in stock_crcs and "module_layout" in ref_crcs and stock_crcs["module_layout"] != ref_crcs["module_layout"]:
    print(f"STAGE-1 ABORT: module_layout CRC mismatch in '{bn}': {stock_crcs['module_layout']} != {ref_crcs['module_layout']}", file=sys.stderr)
    sys.exit(1)

mismatches = [sym for sym, crc in stock_crcs.items() if sym in ref_crcs and ref_crcs[sym] != crc]
if mismatches:
    print(f"STAGE-1 ABORT: Symbol CRC mismatch in '{bn}': {mismatches[:5]}", file=sys.stderr)
    sys.exit(1)
PYEOF
        STAGE1_HELD=$((STAGE1_HELD + 1))
      fi
    fi
  done <<< "${ko_entries}"
  rm -rf "${cpio_ext}"
done

(
  cd "${VB_WORK}"
  magiskboot repack vendor_boot.img vendor_boot_new.img
)
mv -f "${VB_WORK}/vendor_boot_new.img" "${IMAGES_DIR}/vendor_boot.img"
rm -rf "${VB_WORK}"
log_info "Stage-1 vendor_boot sync complete (replaced ${STAGE1_REPLACED} ramdisk .ko modules, held ${STAGE1_HELD} GKI-KMI-compatible stock modules; 0 incompatible Stage-1 modules)."

# 6. Stage-2 sync: vendor_dlkm/lib/modules/
VDLKM_MNT="$(mount_ext4_rw_dir vendor_dlkm 2>/dev/null || true)"
STAGE2_WARNINGS=0
STAGE2_WARN_FILE="${REPORT_DIR}/stage2_module_warnings.txt"
: > "${STAGE2_WARN_FILE}"

if [ -n "${VDLKM_MNT}" ]; then
  MOD_DIR="${VDLKM_MNT}/lib/modules"
  [ -d "${MOD_DIR}" ] || {
    sudo mkdir -p "${MOD_DIR}"
    sudo chmod 0755 "${MOD_DIR}"
    sudo chown 0:0 "${MOD_DIR}"
    set_selinux_ctx "${MOD_DIR}" "u:object_r:vendor_file:s0"
  }

  # Capture existing stock module order & modules.dep path prefix before overwriting
  STOCK_ORDER_FILE="${WORK_DIR}/stock_modules_load.txt"
  if [ -f "${MOD_DIR}/modules.load" ]; then
    sudo cp -f "${MOD_DIR}/modules.load" "${STOCK_ORDER_FILE}"
  else
    : > "${STOCK_ORDER_FILE}"
  fi
  DEP_PREFIX=""
  if [ -f "${MOD_DIR}/modules.dep" ]; then
    first_dep="$(grep -m1 '\.ko:' "${MOD_DIR}/modules.dep" 2>/dev/null | cut -d: -f1 || true)"
    case "${first_dep}" in
      */*) DEP_PREFIX="${first_dep%/*}/" ;;
      *) DEP_PREFIX="" ;;
    esac
  fi
  [ -n "${DEP_PREFIX}" ] || DEP_PREFIX="/vendor/lib/modules/"

  # Select only the Stage-2 modules that belong in vendor_dlkm (mirroring anykernel.sh rules):
  #   1. Replacements for .ko files already in vendor_dlkm/lib/modules/ (respecting xiaomi_hold.list)
  #   2. Modules in nh_modules/modules.load that are NOT held and NOT already provided by Stage-1 vendor_boot
  #   3. Transitive dependencies of (1)/(2) from nh_modules/modules.dep (not held, not in Stage-1 vendor_boot)
  # Never dump all ~700 kernel zip .ko files (which pollutes modules.alias with wrong panel/SoC/held drivers).
  STAGE2_COPY_LIST="${WORK_DIR}/stage2_copy.list"
  NH_LOAD="${KEXT}/nh_modules/modules.load"
  NH_DEP="${KEXT}/nh_modules/modules.dep"
  sudo python3 - "${MOD_DIR}" "${NEW_KO_DIR}" "${STAGE1_KOS_FILE}" "${XIAOMI_HOLD_FILE}" "${NH_LOAD}" "${NH_DEP}" "${STAGE2_COPY_LIST}" <<'PYEOF'
import os, sys

mod_dir, new_ko_dir, s1_file, hold_file, nh_load_f, nh_dep_f, out_list = sys.argv[1:8]

new_kos = {f for f in os.listdir(new_ko_dir) if f.endswith(".ko")}
stock_dlkm = {f for f in os.listdir(mod_dir) if f.endswith(".ko")}
stage1 = {l.strip() for l in open(s1_file, "r", encoding="utf-8") if l.strip()} if os.path.isfile(s1_file) else set()
hold = {l.strip() for l in open(hold_file, "r", encoding="utf-8") if l.strip()} if os.path.isfile(hold_file) else set()

selected = set()
# 1) Replace existing stock vendor_dlkm modules (unless explicitly held)
for fn in sorted(stock_dlkm & new_kos):
    if fn not in hold:
        selected.add(fn)

# 2) Add requested auto-load modules not already in Stage-1 vendor_boot
if os.path.isfile(nh_load_f):
    for line in open(nh_load_f, "r", encoding="utf-8"):
        bn = os.path.basename(line.strip())
        if bn and bn in new_kos and bn not in hold and bn not in stage1:
            selected.add(bn)

# 3) Pull transitive dependencies from nh_modules/modules.dep
deps_map = {}
if os.path.isfile(nh_dep_f):
    for line in open(nh_dep_f, "r", encoding="utf-8"):
        line = line.strip()
        if not line or ":" not in line:
            continue
        t, ds = line.split(":", 1)
        t_bn = os.path.basename(t.replace("@PREFIX@", "").strip())
        deps_map[t_bn] = [os.path.basename(d.replace("@PREFIX@", "").strip()) for d in ds.split() if d.strip()]

queue = list(selected)
while queue:
    cur = queue.pop()
    for dep in deps_map.get(cur, []):
        if dep in new_kos and dep not in hold and dep not in stage1 and dep not in selected:
            selected.add(dep)
            queue.append(dep)

with open(out_list, "w", encoding="utf-8") as out:
    for fn in sorted(selected):
        out.write(fn + "\n")
print(f"Selected {len(selected)} Stage-2 .ko modules for vendor_dlkm (skipped {len(new_kos - selected)} held/Stage-1/unrelated)")
PYEOF

  STAGE2_COPIED=0
  while IFS= read -r bn; do
    [ -n "${bn}" ] || continue
    ko="${NEW_KO_DIR}/${bn}"
    [ -f "${ko}" ] || continue
    sudo cp -f "${ko}" "${MOD_DIR}/${bn}"
    sudo chown 0:0 "${MOD_DIR}/${bn}"
    sudo chmod 0644 "${MOD_DIR}/${bn}"
    set_selinux_ctx "${MOD_DIR}/${bn}" "u:object_r:vendor_file:s0"
    STAGE2_COPIED=$((STAGE2_COPIED + 1))
  done < "${STAGE2_COPY_LIST}"
  log_info "Synced ${STAGE2_COPIED} scoped .ko modules into vendor_dlkm/lib/modules/."

  # Inspect all remaining unreplaced stock .ko files in vendor_dlkm/lib/modules/
  STAGE2_WARNINGS="$(sudo python3 - "${MOD_DIR}" "${NEW_KO_DIR}" "${UTS_RELEASE}" "${STAGE2_WARN_FILE}" <<'PYEOF'
import os, subprocess, sys
mod_dir, new_ko_dir, uts, warn_path = sys.argv[1:5]
new_names = set(os.listdir(new_ko_dir))

def read_modversions(ko_path):
    try:
        out = subprocess.check_output(["modprobe", "--dump-modversions", ko_path], text=True, stderr=subprocess.DEVNULL)
        crcs = {}
        for line in out.splitlines():
            parts = line.strip().split()
            if len(parts) >= 2:
                crcs[parts[1]] = parts[0].lower()
        return crcs
    except Exception:
        return {}

ref_crcs = {}
for fn in sorted(new_names)[:15]:
    if fn.endswith(".ko"):
        ref_crcs.update(read_modversions(os.path.join(new_ko_dir, fn)))

warnings = []
for fn in sorted(os.listdir(mod_dir)):
    if not fn.endswith(".ko") or fn in new_names:
        continue
    fp = os.path.join(mod_dir, fn)
    vm = subprocess.check_output(["modinfo", "-F", "vermagic", fp], text=True).strip()
    reason = []
    if not (vm == uts or vm.startswith(uts + " ")):
        reason.append(f"vermagic={vm}")
    crcs = read_modversions(fp)
    mism = [s for s, c in crcs.items() if s in ref_crcs and ref_crcs[s] != c]
    if mism:
        reason.append(f"crc_mismatch({','.join(mism[:3])})")
    if reason:
        warnings.append((fn, "; ".join(reason)))

with open(warn_path, "w", encoding="utf-8") as wf:
    if warnings:
        wf.write("Module | Mismatch Reason\n---|---\n")
        for fn, r in warnings:
            wf.write(f"`{fn}` | {r}\n")
    else:
        wf.write("None\n")

print(len(warnings))
PYEOF
)"

  if [ "${STAGE2_WARNINGS}" -gt 0 ]; then
    log_warn "Stage-2 vendor_dlkm has ${STAGE2_WARNINGS} unreplaced stock module(s) with vermagic/CRC differences (see ${STAGE2_WARN_FILE})."
  fi

  # Regenerate modules.dep, modules.alias, modules.softdep using depmod -b
  DEPMOD_STAGE="${WORK_DIR}/depmod_stage"
  rm -rf "${DEPMOD_STAGE}"
  mkdir -p "${DEPMOD_STAGE}/lib/modules/${UTS_RELEASE}"
  sudo cp -f "${MOD_DIR}"/*.ko "${DEPMOD_STAGE}/lib/modules/${UTS_RELEASE}/"
  depmod -b "${DEPMOD_STAGE}" "${UTS_RELEASE}"

  # Normalize modules.dep prefix to match stock modules.dep
  DEPMOD_OUT="${DEPMOD_STAGE}/lib/modules/${UTS_RELEASE}"
  NORM_DEP_TMP="${WORK_DIR}/norm_modules.dep"
  UPDATED_LOAD_TMP="${WORK_DIR}/updated_modules.load"
  python3 - "${DEPMOD_OUT}/modules.dep" "${NORM_DEP_TMP}" "${DEP_PREFIX}" <<'PYEOF'
import os, sys
src, dst, prefix = sys.argv[1], sys.argv[2], sys.argv[3]
def norm(tok):
    bn = os.path.basename(tok)
    return f"{prefix}{bn}" if prefix else bn
lines = []
with open(src, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line or ":" not in line:
            continue
        target, deps = line.split(":", 1)
        t_norm = norm(target.strip())
        d_norms = [norm(d) for d in deps.split() if d.strip()]
        lines.append(f"{t_norm}: {' '.join(d_norms)}".rstrip())
with open(dst, "w", encoding="utf-8") as out:
    out.write("\n".join(lines) + "\n")
PYEOF
  sudo cp -f "${NORM_DEP_TMP}" "${MOD_DIR}/modules.dep"
  sudo cp -f "${DEPMOD_OUT}/modules.alias" "${MOD_DIR}/modules.alias"
  sudo cp -f "${DEPMOD_OUT}/modules.softdep" "${MOD_DIR}/modules.softdep"
  # Remove stale binary depmod caches so Android modprobe reads the regenerated text tables
  sudo rm -f "${MOD_DIR}"/modules.*.bin

  # Update modules.load (and modules.load.recovery if present):
  # preserve stock order + append new NetHunter modules from nh_modules/modules.load
  python3 - "${STOCK_ORDER_FILE}" "${NH_LOAD}" "${MOD_DIR}" "${UPDATED_LOAD_TMP}" <<'PYEOF'
import os, sys
stock_load_f, nh_load_f, mod_dir, out_load_f = sys.argv[1:5]
existing_kos = {f for f in os.listdir(mod_dir) if f.endswith(".ko")}

seen = set()
ordered = []
load_prefix = ""

if os.path.isfile(stock_load_f):
    for line in open(stock_load_f, "r", encoding="utf-8"):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if "/" in line and not load_prefix:
            load_prefix = line.rsplit("/", 1)[0] + "/"
        bn = os.path.basename(line)
        if bn in existing_kos and bn not in seen:
            seen.add(bn)
            ordered.append(f"{load_prefix}{bn}")

if os.path.isfile(nh_load_f):
    for line in open(nh_load_f, "r", encoding="utf-8"):
        bn = os.path.basename(line.strip())
        if bn and bn in existing_kos and bn not in seen:
            seen.add(bn)
            ordered.append(f"{load_prefix}{bn}")

with open(out_load_f, "w", encoding="utf-8") as out:
    out.write("\n".join(ordered) + "\n")
PYEOF
  sudo cp -f "${UPDATED_LOAD_TMP}" "${MOD_DIR}/modules.load"
  if [ -f "${MOD_DIR}/modules.load.recovery" ]; then
    sudo cp -f "${UPDATED_LOAD_TMP}" "${MOD_DIR}/modules.load.recovery"
  fi
  rm -f "${NORM_DEP_TMP}" "${UPDATED_LOAD_TMP}" "${STAGE2_COPY_LIST}"
  rm -rf "${DEPMOD_STAGE}"

  # Stamp 0:0, 0644, and security.selinux=u:object_r:vendor_file:s0 on every .ko and modules.*
  sudo python3 - "${MOD_DIR}" <<'PYEOF'
import os, sys
mod_dir = sys.argv[1]
ctx = b"u:object_r:vendor_file:s0\x00"
for fn in os.listdir(mod_dir):
    fp = os.path.join(mod_dir, fn)
    if os.path.isfile(fp) and (fn.endswith(".ko") or fn.startswith("modules.")):
        os.chown(fp, 0, 0)
        os.chmod(fp, 0o644)
        os.setxattr(fp, "security.selinux", ctx)
PYEOF
  log_info "Regenerated depmod metadata & modules.load in vendor_dlkm/lib/modules/."
else
  log_warn "vendor_dlkm partition not found; skipped Stage-2 vendor_dlkm module sync."
fi

cat > "${KERNEL_INFO_ENV}" <<EOF
KERNEL_INTEGRATED=true
UTS_RELEASE="${UTS_RELEASE}"
NEW_KO_COUNT=${NEW_KO_COUNT}
STAGE1_REPLACED=${STAGE1_REPLACED}
STAGE2_WARNINGS=${STAGE2_WARNINGS}
EOF

{
  echo "Kernel Integrated: true"
  echo "UTS_RELEASE: ${UTS_RELEASE}"
  echo "Bundled .ko count: ${NEW_KO_COUNT}"
  echo "Stage-1 (vendor_boot ramdisk) replaced: ${STAGE1_REPLACED}"
  echo "Stage-2 (vendor_dlkm) unreplaced mismatch warnings: ${STAGE2_WARNINGS}"
} > "${KERNEL_REPORT}"

rm -rf "${KEXT}" "${NEW_KO_DIR}" "${DECOMP_KERNEL}" "${KERNEL_ZIP}"
log_info "Stage 05b complete."
