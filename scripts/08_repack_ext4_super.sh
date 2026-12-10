#!/usr/bin/env bash
# Stage 08: Clean unmount, e2fsck/resize2fs with prioritized vendor_dlkm RW headroom,
#           budget check <= GROUP_MAX_SIZE, Virtual A/B lpmake repack, and safe flash script generation

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 08: Resize EXT4 Partitions & Repack Virtual A/B super.img"

RW_MODE="${RW_MODE:-true}"
VENDOR_DLKM_EXTRA_MB="${VENDOR_DLKM_EXTRA_MB:-128}"
OTHER_PART_EXTRA_MB="${OTHER_PART_EXTRA_MB:-48}"
GEOM_JSON="${WORK_DIR}/super_geometry.json"
GEOM_ENV="${WORK_DIR}/super_geometry.env"
SIZE_REPORT="${REPORT_DIR}/partition_sizes.txt"
FLASH_STAGING_DIR="${WORK_DIR}/flash_scripts"

[ -f "${GEOM_JSON}" ] && [ -f "${GEOM_ENV}" ] || die "Missing super_geometry files from Stage 02"
# shellcheck source=/dev/null
source "${GEOM_ENV}"

log_info "Unmounting all EXT4 loop devices cleanly before e2fsck/resize..."
umount_all_ext4

if [ "${RW_MODE}" = "true" ]; then
  # Compact/rebuild each EXT4 image cleanly at its exact final target size so debloated
  # partitions do not retain sparse block-group/inode slack from initial Stage 03 sizing.
  python3 - "${EXT4_PARTS_DIR}" "${MNT_ROOT}" "${GEOM_JSON}" "${VENDOR_DLKM_EXTRA_MB}" "${OTHER_PART_EXTRA_MB}" "${SIZE_REPORT}" <<'PYEOF'
import json, math, os, shutil, subprocess, sys

parts_dir, mnt_root, geom_json_path, vdlkm_extra_mb, other_extra_mb, report_path = sys.argv[1:7]
vdlkm_extra_bytes = int(vdlkm_extra_mb) * 1024 * 1024
other_extra_bytes = int(other_extra_mb) * 1024 * 1024
geom = json.load(open(geom_json_path, "r", encoding="utf-8"))
group_max_size = geom["group_max_size"]

orig_sizes = {}
for p in geom.get("active_partitions", []):
    name = p["name"]
    if geom["active_suffix"] and name.endswith(geom["active_suffix"]):
        name = name[:-len(geom["active_suffix"])]
    orig_sizes[name] = p["size"]

def align_4k(val):
    return ((val + 4095) // 4096) * 4096

def is_ext4(img_path):
    with open(img_path, "rb") as f:
        f.seek(1080)
        return f.read(2) == b"\x53\xef"

part_info = {}
for fn in sorted(os.listdir(parts_dir)):
    if not fn.endswith(".img"):
        continue
    name = fn[:-4]
    fp = os.path.join(parts_dir, fn)
    if not is_ext4(fp):
        sz = align_4k(os.path.getsize(fp))
        part_info[name] = {"path": fp, "ext4": False, "min": sz, "target": sz, "inodes": 0}
        continue

    subprocess.check_call(["e2fsck", "-fy", fp], stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
    mnt = os.path.join(mnt_root, f"measure_{name}")
    os.makedirs(mnt, exist_ok=True)
    subprocess.check_call(["sudo", "mount", "-t", "ext4", "-o", "loop,ro", fp, mnt])
    try:
        du_kb = int(subprocess.check_output(["sudo", "du", "-sk", "--apparent-size", mnt], text=True).split()[0])
        inodes = int(subprocess.check_output(f"sudo find {mnt!r} | wc -l", shell=True, text=True).strip())
    finally:
        subprocess.check_call(["sudo", "umount", mnt])
        os.rmdir(mnt)

    # Actual payload + ~4% EXT4 metadata/journal overhead (min 5 MB for tiny partitions)
    overhead = max(5 * 1024 * 1024, int(du_kb * 1024 * 0.04))
    min_b = align_4k((du_kb * 1024) + overhead)
    if name == "vendor_dlkm":
        headroom = vdlkm_extra_bytes
        extra_inodes = 4096
    elif du_kb < 16384:
        # Tiny partitions (odm, odm_dlkm, system_dlkm) need modest RW headroom
        headroom = min(other_extra_bytes, 8 * 1024 * 1024)
        extra_inodes = 512
    else:
        headroom = other_extra_bytes
        extra_inodes = 1024

    part_info[name] = {
        "path": fp,
        "ext4": True,
        "min": min_b,
        "target": align_4k(min_b + headroom),
        "inodes": inodes + extra_inodes,
    }

total_target = sum(v["target"] for v in part_info.values())
if total_target > group_max_size:
    # Proportionally trim non-vendor_dlkm headroom while keeping vendor_dlkm's full requested headroom
    vdlkm_total = part_info["vendor_dlkm"]["target"] if "vendor_dlkm" in part_info else 0
    non_vdlkm_min = sum(v["min"] for k, v in part_info.items() if k != "vendor_dlkm")
    available_for_non_vdlkm_extra = group_max_size - vdlkm_total - non_vdlkm_min
    if available_for_non_vdlkm_extra < 0:
        print(f"ERROR: Total minimum size + vendor_dlkm headroom ({(vdlkm_total + non_vdlkm_min)/1048576:.2f} MB) exceeds GROUP_MAX_SIZE ({group_max_size/1048576:.2f} MB)!", file=sys.stderr)
        for k, v in sorted(part_info.items()):
            print(f"  {k}: orig={orig_sizes.get(k,0)/1048576:.2f} MB, min={v['min']/1048576:.2f} MB, target={v['target']/1048576:.2f} MB", file=sys.stderr)
        sys.exit(1)

    cur_non_vdlkm_extra = sum((v["target"] - v["min"]) for k, v in part_info.items() if k != "vendor_dlkm")
    ratio = available_for_non_vdlkm_extra / cur_non_vdlkm_extra if cur_non_vdlkm_extra > 0 else 0.0
    for k, v in part_info.items():
        if k == "vendor_dlkm" or not v["ext4"]:
            continue
        new_extra = int((v["target"] - v["min"]) * ratio)
        v["target"] = align_4k(v["min"] + max(0, new_extra))

    over = sum(v["target"] for v in part_info.values()) - group_max_size
    if over > 0:
        for k in sorted((k for k in part_info if k != "vendor_dlkm" and part_info[k]["ext4"]), key=lambda x: part_info[x]["target"], reverse=True):
            reducible = part_info[k]["target"] - part_info[k]["min"]
            if reducible >= over:
                part_info[k]["target"] -= align_4k(over)
                break

final_total = sum(v["target"] for v in part_info.values())
if final_total > group_max_size:
    raise SystemExit(f"FATAL: Final total {final_total} exceeds GROUP_MAX_SIZE {group_max_size}")

report_lines = [
    f"GROUP_MAX_SIZE: {group_max_size / 1048576:.2f} MB ({group_max_size} bytes)",
    f"FINAL_TOTAL:    {final_total / 1048576:.2f} MB ({final_total} bytes)",
    "",
    "Partition | Orig (MB) | Rebuilt EXT4 (MB) | Free Space (MB) | Free Inodes",
    "---|---|---|---|---",
]

for k, v in sorted(part_info.items()):
    fp = v["path"]
    if v["ext4"]:
        blocks = v["target"] // 4096
        new_fp = fp + ".compact"
        if os.path.exists(new_fp):
            os.remove(new_fp)
        with open(new_fp, "wb") as nf:
            nf.truncate(blocks * 4096)
        label = k[:16]
        # Clean MT6835-compatible EXT4 with -m 0 (no 5% root reserve waste) and zero sparse slack
        subprocess.check_call([
            "mke2fs", "-t", "ext4", "-b", "4096", "-m", "0",
            "-O", "^metadata_csum_seed,^orphan_file",
            "-L", label, "-N", str(v["inodes"]), "-F", new_fp
        ], stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
        subprocess.check_call(["tune2fs", "-c", "0", "-i", "0", new_fp], stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)

        src_mnt = os.path.join(mnt_root, f"repack_src_{k}")
        dst_mnt = os.path.join(mnt_root, f"repack_dst_{k}")
        os.makedirs(src_mnt, exist_ok=True)
        os.makedirs(dst_mnt, exist_ok=True)
        subprocess.check_call(["sudo", "mount", "-t", "ext4", "-o", "loop,ro", fp, src_mnt])
        subprocess.check_call(["sudo", "mount", "-t", "ext4", "-o", "loop,rw", new_fp, dst_mnt])
        try:
            subprocess.check_call(f"sudo cp -a --preserve=all {src_mnt}/. {dst_mnt}/", shell=True)
            subprocess.check_call(["sync"])
        finally:
            subprocess.call(["sudo", "umount", dst_mnt])
            subprocess.call(["sudo", "umount", src_mnt])
            os.rmdir(dst_mnt)
            os.rmdir(src_mnt)

        os.replace(new_fp, fp)
        subprocess.check_call(["e2fsck", "-fy", fp], stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
        t_out = subprocess.check_output(["tune2fs", "-l", fp], text=True)
        free_blocks = 0
        free_inodes = 0
        for line in t_out.splitlines():
            if line.startswith("Free blocks:"):
                free_blocks = int(line.split(":", 1)[1].strip())
            elif line.startswith("Free inodes:"):
                free_inodes = int(line.split(":", 1)[1].strip())
        free_mb = (free_blocks * 4096) / 1048576
    else:
        free_mb = 0.0
        free_inodes = 0
    orig_mb = orig_sizes.get(k, 0) / 1048576
    reb_mb = os.path.getsize(fp) / 1048576
    report_lines.append(f"`{k}` | {orig_mb:.2f} | {reb_mb:.2f} | {free_mb:.2f} | {free_inodes}")

open(report_path, "w", encoding="utf-8").write("\n".join(report_lines) + "\n")
print("\n".join(report_lines))
PYEOF
fi

# Build exact lpmake command from super_geometry.json
LPMAKE_CMD_FILE="${WORK_DIR}/run_lpmake.sh"
python3 - "${GEOM_JSON}" "${EXT4_PARTS_DIR}" "${IMAGES_DIR}/super.img" "${LPMAKE_CMD_FILE}" "${RW_MODE}" <<'PYEOF'
import json, os, shlex, sys

geom_path, parts_dir, out_super, cmd_out, rw_mode_str = sys.argv[1:6]
rw_mode = rw_mode_str == "true"
geom = json.load(open(geom_path, "r", encoding="utf-8"))

args = [
    "lpmake",
    f"--metadata-size={geom['metadata_size']}",
    f"--super-name=super",
    f"--metadata-slots={geom['metadata_slots']}",
    f"--device=super:{geom['super_size']}",
    "--sparse",
]
if geom.get("virtual_ab"):
    args.append("--virtual-ab")

# Groups
for gname, gdata in geom.get("groups", {}).items():
    if gname == "default":
        continue
    args.append(f"--group={gname}:{gdata['max_size']}")

active_suffix = geom.get("active_suffix", "")
# Emit active partitions + empty inactive slot placeholders
for p in geom.get("active_partitions", []):
    orig_name = p["name"]
    base_name = orig_name[:-len(active_suffix)] if (active_suffix and orig_name.endswith(active_suffix)) else orig_name
    img_path = os.path.join(parts_dir, f"{base_name}.img")
    if not os.path.isfile(img_path):
        raise SystemExit(f"Missing rebuilt image for active partition {orig_name}: {img_path}")
    sz = os.path.getsize(img_path)
    attrs = p.get("attributes") or "readonly"
    # When RW_MODE=true, dm-linear partitions MUST have attribute 'none' (not 'readonly')
    # so Android mounts /vendor_dlkm and system partitions writable at the block layer.
    lp_attr = "none" if rw_mode else ("none" if "none" in attrs else "readonly")
    args.append(f"--partition={orig_name}:{lp_attr}:{sz}:{p['group']}")
    args.append(f"--image={orig_name}={img_path}")

for p in geom.get("inactive_partitions", []):
    attrs = p.get("attributes") or "readonly"
    lp_attr = "none" if rw_mode else ("none" if "none" in attrs else "readonly")
    args.append(f"--partition={p['name']}:{lp_attr}:0:{p['group']}")

args.append(f"--output={out_super}")

with open(cmd_out, "w", encoding="utf-8") as f:
    f.write("#!/usr/bin/env bash\nset -euo pipefail\n")
    f.write(" ".join(shlex.quote(a) for a in args) + "\n")
os.chmod(cmd_out, 0o755)
PYEOF

log_info "Executing lpmake to build sparse super.img..."
bash "${LPMAKE_CMD_FILE}"
[ -s "${IMAGES_DIR}/super.img" ] || die "lpmake failed to produce ${IMAGES_DIR}/super.img"
ls -lh "${IMAGES_DIR}/super.img"

# Strip critical bootloader / calibration / NV images from staging IMAGES_DIR so they are NEVER shipped or flashed
for crit_glob in \
  preloader* xbl* abl* tz* hyp* devcfg* keymaster* rpm* aop* qupfw* uefisecapp* \
  lk* tee* gz* nvram* nvdata* nvcfg* persist* protect* proinfo* frp* seccfg* otp* \
  boot_para* expdb* para* misc* efuse* spunvm* userdata* metadata* cache* rescue*; do
  for f in "${IMAGES_DIR}"/${crit_glob}; do
    [ -e "${f}" ] || continue
    log_info "Removing critical/protected partition image from output staging: $(basename "${f}")"
    rm -f "${f}"
  done
done

# Generate safe HyperOSLite-* fastboot flash scripts (NEVER flash preloader or critical partitions)
mkdir -p "${FLASH_STAGING_DIR}"

HAS_INIT_BOOT=false
[ -f "${IMAGES_DIR}/init_boot.img" ] && HAS_INIT_BOOT=true
HAS_DTBO=false
[ -f "${IMAGES_DIR}/dtbo.img" ] && HAS_DTBO=true
HAS_VBMETA_SYS=false
[ -f "${IMAGES_DIR}/vbmeta_system.img" ] && HAS_VBMETA_SYS=true
HAS_VBMETA_VEN=false
[ -f "${IMAGES_DIR}/vbmeta_vendor.img" ] && HAS_VBMETA_VEN=true

cat > "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" <<'EOF'
#!/usr/bin/env bash
# HyperOSLite Safe Fastboot Flasher (All Xiaomi / Redmi / POCO HyperOS Devices)
# Safety guarantees:
#   - NEVER flashes preloader, xbl, abl, lk, tz, tee, or any bootloader image
#   - NEVER touches nvram, nvdata, nvcfg, persist, protect1/2, proinfo, frp, seccfg, otp
#   - NEVER locks the bootloader
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMG_DIR="${SCRIPT_DIR}/images"

echo "Detected fastboot device:"
fastboot getvar product 2>&1 || true
fastboot set_active a || true

fastboot --disable-verity --disable-verification flash vbmeta_a "${IMG_DIR}/vbmeta.img"
fastboot --disable-verity --disable-verification flash vbmeta_b "${IMG_DIR}/vbmeta.img"
EOF
if [ "${HAS_VBMETA_SYS}" = "true" ]; then
  cat >> "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" <<'EOF'
fastboot --disable-verity --disable-verification flash vbmeta_system_a "${IMG_DIR}/vbmeta_system.img"
fastboot --disable-verity --disable-verification flash vbmeta_system_b "${IMG_DIR}/vbmeta_system.img"
EOF
fi
if [ "${HAS_VBMETA_VEN}" = "true" ]; then
  cat >> "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" <<'EOF'
fastboot --disable-verity --disable-verification flash vbmeta_vendor_a "${IMG_DIR}/vbmeta_vendor.img"
fastboot --disable-verity --disable-verification flash vbmeta_vendor_b "${IMG_DIR}/vbmeta_vendor.img"
EOF
fi

cat >> "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" <<'EOF'
fastboot flash boot_a "${IMG_DIR}/boot.img"
fastboot flash boot_b "${IMG_DIR}/boot.img"
EOF
if [ "${HAS_INIT_BOOT}" = "true" ]; then
  cat >> "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" <<'EOF'
fastboot flash init_boot_a "${IMG_DIR}/init_boot.img"
fastboot flash init_boot_b "${IMG_DIR}/init_boot.img"
EOF
fi
cat >> "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" <<'EOF'
fastboot flash vendor_boot_a "${IMG_DIR}/vendor_boot.img"
fastboot flash vendor_boot_b "${IMG_DIR}/vendor_boot.img"
EOF
if [ "${HAS_DTBO}" = "true" ]; then
  cat >> "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" <<'EOF'
fastboot flash dtbo_a "${IMG_DIR}/dtbo.img"
fastboot flash dtbo_b "${IMG_DIR}/dtbo.img"
EOF
fi

cat >> "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" <<'EOF'
fastboot flash super "${IMG_DIR}/super.img"

# Flash safe non-critical modem/DSP/logo images if present (never bootloader/NV/critical)
for part in md1img modem dsp bluetooth btfm connsys_bt connsys_gnss connsys_wifi audio_dsp adsp cdsp scp sspm dpm mcupm spmfw pi_img ccu vcp mvpu_algo gpueb countrycode mcf_ota logo; do
  if [ -f "${IMG_DIR}/${part}.img" ]; then
    fastboot flash "${part}_a" "${IMG_DIR}/${part}.img" || true
    fastboot flash "${part}_b" "${IMG_DIR}/${part}.img" || true
  fi
done

echo "HyperOSLite flash complete! Bootloader remains unlocked. Rebooting..."
fastboot reboot
EOF
chmod +x "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh"

# Wipe-data variant (for first-time EROFS -> EXT4 RW switch, still never touches preloader/critical partitions)
sed 's|^fastboot reboot$|fastboot -w\nfastboot reboot|' "${FLASH_STAGING_DIR}/HyperOSLite-Flash.sh" \
  > "${FLASH_STAGING_DIR}/HyperOSLite-Flash-WipeData.sh"
chmod +x "${FLASH_STAGING_DIR}/HyperOSLite-Flash-WipeData.sh"

# Windows .bat versions
cat > "${FLASH_STAGING_DIR}/HyperOSLite-Flash.bat" <<'EOF'
@echo off
setlocal
set "IMG_DIR=%~dp0images"
fastboot getvar product
fastboot set_active a
fastboot --disable-verity --disable-verification flash vbmeta_a "%IMG_DIR%\vbmeta.img" || exit /b 1
fastboot --disable-verity --disable-verification flash vbmeta_b "%IMG_DIR%\vbmeta.img" || exit /b 1
if exist "%IMG_DIR%\vbmeta_system.img" (
  fastboot --disable-verity --disable-verification flash vbmeta_system_a "%IMG_DIR%\vbmeta_system.img" || exit /b 1
  fastboot --disable-verity --disable-verification flash vbmeta_system_b "%IMG_DIR%\vbmeta_system.img" || exit /b 1
)
if exist "%IMG_DIR%\vbmeta_vendor.img" (
  fastboot --disable-verity --disable-verification flash vbmeta_vendor_a "%IMG_DIR%\vbmeta_vendor.img" || exit /b 1
  fastboot --disable-verity --disable-verification flash vbmeta_vendor_b "%IMG_DIR%\vbmeta_vendor.img" || exit /b 1
)
fastboot flash boot_a "%IMG_DIR%\boot.img" || exit /b 1
fastboot flash boot_b "%IMG_DIR%\boot.img" || exit /b 1
if exist "%IMG_DIR%\init_boot.img" (
  fastboot flash init_boot_a "%IMG_DIR%\init_boot.img" || exit /b 1
  fastboot flash init_boot_b "%IMG_DIR%\init_boot.img" || exit /b 1
)
fastboot flash vendor_boot_a "%IMG_DIR%\vendor_boot.img" || exit /b 1
fastboot flash vendor_boot_b "%IMG_DIR%\vendor_boot.img" || exit /b 1
if exist "%IMG_DIR%\dtbo.img" (
  fastboot flash dtbo_a "%IMG_DIR%\dtbo.img" || exit /b 1
  fastboot flash dtbo_b "%IMG_DIR%\dtbo.img" || exit /b 1
)
fastboot flash super "%IMG_DIR%\super.img" || exit /b 1
for %%P in (md1img modem dsp bluetooth btfm connsys_bt connsys_gnss connsys_wifi audio_dsp adsp cdsp scp sspm dpm mcupm spmfw pi_img ccu vcp mvpu_algo gpueb countrycode mcf_ota logo) do (
  if exist "%IMG_DIR%\%%P.img" (
    fastboot flash %%P_a "%IMG_DIR%\%%P.img"
    fastboot flash %%P_b "%IMG_DIR%\%%P.img"
  )
)
echo HyperOSLite flash complete! Bootloader remains unlocked.
fastboot reboot
EOF

sed 's|^fastboot reboot$|fastboot -w \|\| exit /b 1\r\nfastboot reboot|' "${FLASH_STAGING_DIR}/HyperOSLite-Flash.bat" \
  > "${FLASH_STAGING_DIR}/HyperOSLite-Flash-WipeData.bat"

log_info "Stage 08 complete."
print_disk_space "After Stage 08"
