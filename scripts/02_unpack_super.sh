#!/usr/bin/env bash
# Stage 02: Convert sparse super.img -> raw, capture lpdump geometry, unpack dynamic partitions

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
log_stage "Stage 02: Inspect & Unpack super.img"

SUPER_SPARSE="${IMAGES_DIR}/super.img"
SUPER_RAW="${WORK_DIR}/super.raw"
PAYLOAD_BIN="${WORK_DIR}/payload.bin"
LPDUMP_LOG="${REPORT_DIR}/lpdump_orig.txt"
GEOM_JSON="${WORK_DIR}/super_geometry.json"
GEOM_ENV="${WORK_DIR}/super_geometry.env"

if [ ! -f "${SUPER_SPARSE}" ] && [ -f "${PAYLOAD_BIN}" ]; then
  log_info "Unpacking OTA payload.bin via payload-dumper-go..."
  OTA_DUMP="${WORK_DIR}/ota_dump"
  rm -rf "${OTA_DUMP}" "${RAW_PARTS_DIR}"
  mkdir -p "${OTA_DUMP}" "${RAW_PARTS_DIR}"

  payload-dumper-go -c "$(nproc)" -o "${OTA_DUMP}" "${PAYLOAD_BIN}"

  # Decode dynamic_partition_metadata directly from payload.bin protobuf manifest
  python3 - "${PAYLOAD_BIN}" "${OTA_DUMP}" "${RAW_PARTS_DIR}" "${IMAGES_DIR}" "${GEOM_JSON}" "${GEOM_ENV}" "${LPDUMP_LOG}" <<'PYEOF'
import json, os, shutil, struct, sys

payload_path, ota_dump, raw_parts_dir, images_dir, geom_json_path, geom_env_path, lpdump_log = sys.argv[1:8]

with open(payload_path, "rb") as pf:
    hdr = pf.read(24)
    magic, ver, manifest_size, _ = struct.unpack(">4sQQI", hdr)
    assert magic == b"CrAU", f"Invalid payload.bin magic {magic}"
    manifest = pf.read(manifest_size)

def read_varint(buf, pos):
    val, shift = 0, 0
    while True:
        b = buf[pos]; pos += 1
        val |= (b & 0x7f) << shift
        if not (b & 0x80):
            return val, pos
        shift += 7

def parse_msg(buf):
    fields = {}
    pos = 0
    while pos < len(buf):
        tag, pos = read_varint(buf, pos)
        fn, wt = tag >> 3, tag & 7
        if wt == 0:
            v, pos = read_varint(buf, pos)
        elif wt == 1:
            v = struct.unpack_from("<Q", buf, pos)[0]; pos += 8
        elif wt == 2:
            ln, pos = read_varint(buf, pos)
            v = buf[pos:pos+ln]; pos += ln
        elif wt == 5:
            v = struct.unpack_from("<I", buf, pos)[0]; pos += 4
        else:
            raise ValueError(f"Unsupported protobuf wire type {wt}")
        fields.setdefault(fn, []).append(v)
    return fields

mf = parse_msg(manifest)
block_size = mf.get(3, [4096])[0]

dynamic_names = set()
groups = {}
virtual_ab = False

for dpm_buf in mf.get(15, []):
    dpm = parse_msg(dpm_buf)
    virtual_ab = bool(dpm.get(2, [0])[0])
    for gbuf in dpm.get(1, []):
        gf = parse_msg(gbuf)
        gname = gf[1][0].decode()
        gmax = gf.get(2, [0])[0]
        gparts = [x.decode() for x in gf.get(3, [])]
        # On A/B devices, group name in super metadata is typically <name>_a and <name>_b
        groups[f"{gname}_a"] = {"name": f"{gname}_a", "max_size": gmax, "parts": gparts}
        groups[f"{gname}_b"] = {"name": f"{gname}_b", "max_size": gmax, "parts": []}
        dynamic_names.update(gparts)

# Separate dynamic partitions -> RAW_PARTS_DIR, firmware/boot -> IMAGES_DIR
active_parts = []
inactive_parts = []
all_parts = []

for fn in sorted(os.listdir(ota_dump)):
    if not fn.endswith(".img"):
        continue
    base = fn[:-4]
    src = os.path.join(ota_dump, fn)
    if base in dynamic_names:
        dst = os.path.join(raw_parts_dir, fn)
        shutil.move(src, dst)
        sz = os.path.getsize(dst)
        grp_a = next((g for g, gd in groups.items() if g.endswith("_a") and base in gd["parts"]), "main_a")
        grp_b = grp_a[:-2] + "_b"
        p_a = {"name": f"{base}_a", "group": grp_a, "attributes": "readonly", "size": sz}
        p_b = {"name": f"{base}_b", "group": grp_b, "attributes": "readonly", "size": 0}
        active_parts.append(p_a)
        inactive_parts.append(p_b)
        all_parts.extend([p_a, p_b])
    else:
        shutil.move(src, os.path.join(images_dir, fn))

group_max_size = sum(gd["max_size"] for gn, gd in groups.items() if gn.endswith("_a"))
# Round up super_size to next 4 MiB boundary with >= 8 MiB headroom for LP metadata
min_super = group_max_size + 8 * 1024 * 1024
align_4m = 4 * 1024 * 1024
super_size = ((min_super + align_4m - 1) // align_4m) * align_4m

geom_groups = {gn: {"name": gn, "max_size": gd["max_size"]} for gn, gd in groups.items()}
primary_group = next((gn for gn in geom_groups if gn.endswith("_a")), "main_a")

geom = {
    "super_size": super_size,
    "metadata_size": 65536,
    "metadata_slots": 3,
    "block_size": block_size,
    "virtual_ab": virtual_ab,
    "header_flags": "virtual_ab_device" if virtual_ab else "",
    "active_suffix": "_a",
    "inactive_suffix": "_b",
    "active_slot_idx": 0,
    "group_max_size": group_max_size,
    "groups": geom_groups,
    "partitions": all_parts,
    "active_partitions": active_parts,
    "inactive_partitions": inactive_parts,
}
with open(geom_json_path, "w", encoding="utf-8") as f:
    json.dump(geom, f, indent=2)

with open(geom_env_path, "w", encoding="utf-8") as f:
    f.write(f"SUPER_SIZE={super_size}\n")
    f.write("METADATA_SIZE=65536\n")
    f.write("METADATA_SLOTS=3\n")
    f.write(f"BLOCK_SIZE={block_size}\n")
    f.write(f"VIRTUAL_AB={'true' if virtual_ab else 'false'}\n")
    f.write('ACTIVE_SUFFIX="_a"\n')
    f.write('INACTIVE_SUFFIX="_b"\n')
    f.write("ACTIVE_SLOT_IDX=0\n")
    f.write(f"GROUP_MAX_SIZE={group_max_size}\n")
    f.write(f"PRIMARY_GROUP={primary_group}\n")

with open(lpdump_log, "w", encoding="utf-8") as f:
    f.write("Generated from OTA payload.bin DeltaArchiveManifest:\n")
    f.write(f"super_size={super_size}\n")
    f.write(f"group_max_size={group_max_size}\n")
    f.write(f"virtual_ab={virtual_ab}\n")
    for p in active_parts:
        f.write(f"  {p['name']}: {p['size']} bytes ({p['group']})\n")
PYEOF

  rm -rf "${OTA_DUMP}" "${PAYLOAD_BIN}"
  # shellcheck source=/dev/null
  source "${GEOM_ENV}"
  log_info "Parsed OTA geometry: SUPER_SIZE=${SUPER_SIZE}, GROUP_MAX_SIZE=${GROUP_MAX_SIZE}, VIRTUAL_AB=${VIRTUAL_AB}"
  log_info "Unpacked active logical partitions:"
  ls -lh "${RAW_PARTS_DIR}"
  print_disk_space "After Stage 02 (OTA payload)"
  exit 0
fi

[ -f "${SUPER_SPARSE}" ] || die "Missing ${SUPER_SPARSE}"

# Detect Android sparse magic 0xed26ff3a (little-endian bytes: 3a ff 26 ed)
MAGIC_HEX="$(od -An -tx1 -N4 "${SUPER_SPARSE}" | tr -d ' \n')"
if [ "${MAGIC_HEX}" = "3aff26ed" ]; then
  log_info "Detected Android sparse super.img (magic 0xed26ff3a); running simg2img..."
  simg2img "${SUPER_SPARSE}" "${SUPER_RAW}"
  rm -f "${SUPER_SPARSE}"
else
  log_info "super.img is raw (magic=${MAGIC_HEX}); moving to ${SUPER_RAW}..."
  mv -f "${SUPER_SPARSE}" "${SUPER_RAW}"
fi

log_info "Capturing full lpdump geometry -> ${LPDUMP_LOG}"
lpdump "${SUPER_RAW}" > "${LPDUMP_LOG}"
cat "${LPDUMP_LOG}"

# Parse lpdump into structured JSON + shell env
python3 - "${LPDUMP_LOG}" "${SUPER_RAW}" "${GEOM_JSON}" "${GEOM_ENV}" <<'PYEOF'
import json, os, re, sys

lpdump_path, super_raw_path, geom_json_path, geom_env_path = sys.argv[1:5]
text = open(lpdump_path, "r", encoding="utf-8", errors="replace").read()
actual_size = os.path.getsize(super_raw_path)

def search_int(pattern, default=None):
    m = re.search(pattern, text)
    return int(m.group(1)) if m else default

metadata_size = search_int(r"Metadata max size:\s*(\d+)\s*bytes", 65536)
metadata_slots = search_int(r"Metadata slot count:\s*(\d+)", 2)
block_size = search_int(r"Logical block size:\s*(\d+)\s*bytes", 4096)

super_size = actual_size
m_dev = re.search(r"Block device table:.*?Size:\s*(\d+)\s*bytes", text, re.S)
if m_dev:
    super_size = int(m_dev.group(1))

flags_m = re.search(r"Header flags:\s*(.*)", text)
header_flags = flags_m.group(1).strip() if flags_m else ""
virtual_ab = "virtual_ab_device" in header_flags

# Parse Group table (may appear before or after Block device table)
groups = {}
grp_section = re.search(r"Group table:\n(.*?)(?:\nBlock device table:|\nPartition table:|\nSuper partition layout|\Z)", text, re.S)
if grp_section:
    cur_grp = None
    for line in grp_section.group(1).splitlines():
        m_name = re.match(r"^\s*Name:\s*(\S+)", line)
        if m_name:
            cur_grp = m_name.group(1)
            groups[cur_grp] = {"name": cur_grp, "max_size": 0}
        elif cur_grp:
            m_max = re.match(r"^\s*Maximum size:\s*(\d+)\s*bytes", line)
            if m_max:
                groups[cur_grp]["max_size"] = int(m_max.group(1))

# Parse Partition table (supports both AOSP 'Size: N bytes' and LonelyFool 'Extents: S .. E linear super ...')
partitions = []
part_section = re.search(r"Partition table:\n(.*?)(?:\nSuper partition layout|\nBlock device table:|\nGroup table:|\Z)", text, re.S)
if part_section:
    cur = None
    for line in part_section.group(1).splitlines():
        m_name = re.match(r"^\s*Name:\s*(\S+)", line)
        if m_name:
            if cur:
                partitions.append(cur)
            cur = {"name": m_name.group(1), "group": "", "attributes": "", "size": 0}
        elif cur:
            m_grp = re.match(r"^\s*Group:\s*(\S+)", line)
            m_attr = re.match(r"^\s*Attributes:\s*(.*)", line)
            m_size = re.match(r"^\s*Size:\s*(\d+)\s*bytes", line)
            m_ext = re.match(r"^\s*(\d+)\s*\.\.\s*(\d+)\s+linear\s+", line)
            if m_grp:
                cur["group"] = m_grp.group(1)
            elif m_attr:
                cur["attributes"] = m_attr.group(1).strip()
            elif m_size:
                cur["size"] = int(m_size.group(1))
            elif m_ext:
                start_sec, end_sec = int(m_ext.group(1)), int(m_ext.group(2))
                if end_sec >= start_sec:
                    cur["size"] += (end_sec - start_sec + 1) * 512
    if cur:
        partitions.append(cur)

# Determine active vs inactive slot partitions
a_parts = [p for p in partitions if p["name"].endswith("_a") and p["size"] > 0]
b_parts = [p for p in partitions if p["name"].endswith("_b") and p["size"] > 0]
if a_parts:
    active_suffix = "_a"
    inactive_suffix = "_b"
    active_slot_idx = 0
elif b_parts:
    active_suffix = "_b"
    inactive_suffix = "_a"
    active_slot_idx = 1
else:
    active_suffix = ""
    inactive_suffix = ""
    active_slot_idx = 0

active_parts = [p for p in partitions if (not active_suffix or p["name"].endswith(active_suffix)) and p["size"] > 0]
inactive_parts = [p for p in partitions if inactive_suffix and p["name"].endswith(inactive_suffix)]

# Determine active group max size
active_groups = sorted({p["group"] for p in active_parts if p["group"] and p["group"] != "default"})
if active_groups:
    group_max_size = sum(groups.get(g, {}).get("max_size", 0) for g in active_groups)
else:
    non_def = [g["max_size"] for k, g in groups.items() if k != "default" and g["max_size"] > 0]
    group_max_size = max(non_def) if non_def else (super_size - 4 * 1024 * 1024)

geom = {
    "super_size": super_size,
    "metadata_size": metadata_size,
    "metadata_slots": metadata_slots,
    "block_size": block_size,
    "virtual_ab": virtual_ab,
    "header_flags": header_flags,
    "active_suffix": active_suffix,
    "inactive_suffix": inactive_suffix,
    "active_slot_idx": active_slot_idx,
    "group_max_size": group_max_size,
    "groups": groups,
    "partitions": partitions,
    "active_partitions": active_parts,
    "inactive_partitions": inactive_parts,
}

with open(geom_json_path, "w", encoding="utf-8") as f:
    json.dump(geom, f, indent=2)

with open(geom_env_path, "w", encoding="utf-8") as f:
    f.write(f"SUPER_SIZE={super_size}\n")
    f.write(f"METADATA_SIZE={metadata_size}\n")
    f.write(f"METADATA_SLOTS={metadata_slots}\n")
    f.write(f"BLOCK_SIZE={block_size}\n")
    f.write(f"VIRTUAL_AB={'true' if virtual_ab else 'false'}\n")
    f.write(f"ACTIVE_SUFFIX={active_suffix!r}\n".replace("'", '"'))
    f.write(f"INACTIVE_SUFFIX={inactive_suffix!r}\n".replace("'", '"'))
    f.write(f"ACTIVE_SLOT_IDX={active_slot_idx}\n")
    f.write(f"GROUP_MAX_SIZE={group_max_size}\n")
    f.write(f"PRIMARY_GROUP={active_groups[0] if active_groups else 'default'}\n")
PYEOF

# shellcheck source=/dev/null
source "${GEOM_ENV}"
log_info "Parsed geometry: SUPER_SIZE=${SUPER_SIZE}, METADATA_SIZE=${METADATA_SIZE}, METADATA_SLOTS=${METADATA_SLOTS}, VIRTUAL_AB=${VIRTUAL_AB}, GROUP_MAX_SIZE=${GROUP_MAX_SIZE}, ACTIVE_SUFFIX=${ACTIVE_SUFFIX}"

rm -rf "${RAW_PARTS_DIR}"
mkdir -p "${RAW_PARTS_DIR}"

log_info "Unpacking dynamic partitions from super.raw (slot=${ACTIVE_SLOT_IDX})..."
lpunpack --slot="${ACTIVE_SLOT_IDX}" "${SUPER_RAW}" "${RAW_PARTS_DIR}"

# Normalize filenames: strip active suffix (_a/_b) if present and remove 0-byte placeholders
for img in "${RAW_PARTS_DIR}"/*.img; do
  [ -e "${img}" ] || continue
  base="$(basename "${img}" .img)"
  size_bytes="$(stat -c%s "${img}")"
  if [ "${size_bytes}" -eq 0 ]; then
    rm -f "${img}"
    continue
  fi
  if [ -n "${ACTIVE_SUFFIX}" ] && [[ "${base}" == *"${ACTIVE_SUFFIX}" ]]; then
    clean_name="${base%"${ACTIVE_SUFFIX}"}"
    mv -f "${img}" "${RAW_PARTS_DIR}/${clean_name}.img"
  elif [ ! -f "${RAW_PARTS_DIR}/system.img" ] && [[ "${base}" == *_a ]]; then
    mv -f "${img}" "${RAW_PARTS_DIR}/${base%_a}.img"
  elif [ ! -f "${RAW_PARTS_DIR}/system.img" ] && [[ "${base}" == *_b ]]; then
    mv -f "${img}" "${RAW_PARTS_DIR}/${base%_b}.img"
  fi
done

log_info "Deleting super.raw immediately to reclaim disk space..."
rm -f "${SUPER_RAW}"

log_info "Unpacked active logical partitions:"
ls -lh "${RAW_PARTS_DIR}"
print_disk_space "After Stage 02"
