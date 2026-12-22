#!/usr/bin/env bash
# Stage 06: Smart ODEX-preserving framework signature patch + safe MT6835 build.prop tweaks

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 06: Smart ODEX-Preserving Mods & Props Tweaks"

APPLY_MODS="${APPLY_MODS:-true}"
PROPS_FILE="${CONFIG_DIR}/props_tweaks.prop"
MODS_REPORT="${REPORT_DIR}/mods_report.txt"
: > "${MODS_REPORT}"

if [ "${APPLY_MODS}" != "true" ]; then
  log_info "APPLY_MODS=false; skipping mods and props tweaks."
  printf 'APPLY_MODS=false (skipped)\n' > "${MODS_REPORT}"
  exit 0
fi

SYS_MNT="$(mount_ext4_rw_dir system)"
SYS_ROOT="$(resolve_sys_root "${SYS_MNT}")"
PRODUCT_MNT="$(mount_ext4_rw_dir product)"
MI_EXT_MNT="$(mount_ext4_rw_dir mi_ext 2>/dev/null || true)"
SYSTEM_EXT_MNT="$(mount_ext4_rw_dir system_ext 2>/dev/null || true)"

detect_rom_versions "${SYS_ROOT}" "${PRODUCT_MNT}" "${MI_EXT_MNT}" "${SYSTEM_EXT_MNT}"
echo "ROM_VERSION HyperOS=${HYPEROS_MAJOR} (${HYPEROS_VERSION}) Android=${ANDROID_RELEASE} SDK=${ANDROID_SDK}" >> "${MODS_REPORT}"

# ------------------------------------------------------------------------------
# Rule 1-4: ODEX-Preserving Single-Patcher Smali Modifications
# - Keep untouched ODEX/VDEX/ART intact across all untouched system apps
# - Apply ONLY Apk-Signature-Verification-Patch logic (NEVER combine with Apk-Protection-Patch)
# - Update ONLY modified classes*.dex inside original JAR + zipalign -p 4 (preserve res/ & META-INF)
# - Skip version-locked prebuilt APKs and Magisk runtime scripts
# ------------------------------------------------------------------------------
patch_framework_jar_odex_safe() {
  local jar_path="$1"
  local jar_name
  jar_name="$(basename "${jar_path}")"
  [ -f "${jar_path}" ] || {
    echo "SKIP ${jar_name}: not found" >> "${MODS_REPORT}"
    return 0
  }

  local jar_ctx
  jar_ctx="$(get_selinux_ctx "${jar_path}" 2>/dev/null || echo "u:object_r:system_file:s0")"
  local work="${WORK_DIR}/jar_patch_${jar_name%.jar}"
  rm -rf "${work}"
  mkdir -p "${work}/orig" "${work}/smali"

  sudo cp -f "${jar_path}" "${work}/orig.jar"
  sudo chown "$(id -u):$(id -g)" "${work}/orig.jar"
  chmod 0644 "${work}/orig.jar"
  (
    cd "${work}/orig"
    unzip -q -o ../orig.jar "classes*.dex" 2>/dev/null || true
  )

  local dex_files=()
  while IFS= read -r df; do
    [ -n "${df}" ] && dex_files+=("${df}")
  done < <(find "${work}/orig" -maxdepth 1 -type f -name "classes*.dex" | sort)

  if [ "${#dex_files[@]}" -eq 0 ]; then
    log_warn "${jar_name} contains no classes*.dex (fully ODEXed without embedded dex); skipping safely."
    echo "SKIP ${jar_name}: no embedded classes*.dex (untouched)" >> "${MODS_REPORT}"
    rm -rf "${work}"
    return 0
  fi

  local modified_dexes=()
  local dex
  for dex in "${dex_files[@]}"; do
    local dex_base
    dex_base="$(basename "${dex}")"
    local dex_smali="${work}/smali/${dex_base%.dex}"
    rm -rf "${dex_smali}"

    # Decompile with detected ANDROID_SDK so hidden-API & newer dex opcodes parse cleanly
    baksmali d -a "${ANDROID_SDK}" "${dex}" -o "${dex_smali}" >/dev/null 2>&1 || {
      log_warn "baksmali failed on ${jar_name}:${dex_base}; skipping dex cleanly."
      continue
    }

    local patched_in_dex
    patched_in_dex="$(python3 - "${dex_smali}" "${jar_name}" "${ANDROID_SDK}" <<'PYEOF'
import os, re, sys

smali_root, jar_name, android_sdk = sys.argv[1], sys.argv[2], sys.argv[3]
patched = []
unmatched = []

def patch_method_return_const(file_path, method_sig_regex, ret_val):
    if not os.path.isfile(file_path):
        return "missing_file"
    text = open(file_path, "r", encoding="utf-8").read()
    pattern = re.compile(
        r"(\.method[^\n]*" + method_sig_regex + r"\n)(.*?)(\n\.end method)",
        re.S
    )
    m = pattern.search(text)
    if not m:
        return "missing_method"
    body = f"    .locals 1\n    const/4 v0, {hex(ret_val)}\n    return v0"
    new_text = text[:m.start()] + m.group(1) + body + m.group(3) + text[m.end():]
    open(file_path, "w", encoding="utf-8").write(new_text)
    return "patched"

# Multi-version Apk-Signature-Verification-Patch signatures across Android 14-17 (HyperOS 2/3/4).
# Each entry is (label, [(rel_smali_path, method_regex, return_int), ...]) where the first
# matching signature in that dex is patched; unrecognized signatures warn & skip cleanly.
patch_groups = []
if jar_name == "framework.jar":
    patch_groups = [
        ("SigningDetails.checkCapability", [
            ("android/content/pm/SigningDetails.smali", r"checkCapability\(Landroid/content/pm/SigningDetails;I\)Z", 1),
            ("android/content/pm/PackageParser$SigningDetails.smali", r"checkCapability\(Landroid/content/pm/PackageParser\$SigningDetails;I\)Z", 1),
        ]),
        ("SigningDetails.checkCapabilityRecover", [
            ("android/content/pm/SigningDetails.smali", r"checkCapabilityRecover\(Landroid/content/pm/SigningDetails;I\)Z", 1),
            ("android/content/pm/PackageParser$SigningDetails.smali", r"checkCapabilityRecover\(Landroid/content/pm/PackageParser\$SigningDetails;I\)Z", 1),
        ]),
        ("SigningDetails.hasAncestorOrSelf", [
            ("android/content/pm/SigningDetails.smali", r"hasAncestorOrSelf\(Landroid/content/pm/SigningDetails;\)Z", 1),
        ]),
        ("ApkSignatureVerifier.minSchemeVersion", [
            ("android/util/apk/ApkSignatureVerifier.smali", r"getMinimumSignatureSchemeVersionForTargetSdk\(I\)I", 0),
        ]),
    ]
elif jar_name == "services.jar":
    patch_groups = [
        ("PMSUtils.compareSignatures", [
            ("com/android/server/pm/PackageManagerServiceUtils.smali", r"compareSignatures\(\[Landroid/content/pm/Signature;\[Landroid/content/pm/Signature;\)I", 0),
            ("com/android/server/pm/PackageManagerServiceUtils.smali", r"compareSignatures\(Landroid/content/pm/SigningDetails;Landroid/content/pm/SigningDetails;\)I", 0),
        ]),
        ("PMSUtils.matchSignaturesCompat", [
            ("com/android/server/pm/PackageManagerServiceUtils.smali", r"matchSignaturesCompat\([^\n]*\)Z", 1),
        ]),
        ("PMSUtils.matchSignaturesRecover", [
            ("com/android/server/pm/PackageManagerServiceUtils.smali", r"matchSignaturesRecover\([^\n]*\)Z", 1),
        ]),
        ("PMSUtils.verifySignatures", [
            ("com/android/server/pm/PackageManagerServiceUtils.smali", r"verifySignatures\([^\n]*\)Z", 0),
        ]),
    ]
elif jar_name == "miui-services.jar":
    patch_groups = [
        ("MiuiPMS.verifySignature", [
            ("com/android/server/pm/MiuiPackageManagerService.smali", r"verifySignature\([^\n]*\)Z", 1),
            ("com/android/server/pm/PackageManagerServiceImpl.smali", r"verifySignature\([^\n]*\)Z", 1),
        ]),
        ("MiuiPMS.checkSystemAppSignature", [
            ("com/android/server/pm/MiuiPackageManagerService.smali", r"checkSystemAppSignature\([^\n]*\)Z", 1),
            ("com/android/server/pm/PackageManagerServiceImpl.smali", r"checkSystemAppSignature\([^\n]*\)Z", 1),
        ]),
    ]

for label, variants in patch_groups:
    class_present = any(os.path.isfile(os.path.join(smali_root, rel)) for rel, _, _ in variants)
    if not class_present:
        continue
    did_patch = False
    for rel, sig_rx, val in variants:
        res = patch_method_return_const(os.path.join(smali_root, rel), sig_rx, val)
        if res == "patched":
            patched.append(f"{label}({rel})")
            did_patch = True
            break
    if not did_patch:
        unmatched.append(label)

if unmatched:
    print(f"WARN_UNMATCHED({jar_name},sdk={android_sdk}): {','.join(unmatched)}", file=sys.stderr)
print(";".join(patched))
PYEOF
)"

    if [ -n "${patched_in_dex}" ]; then
      log_info "Patched ${jar_name} (${dex_base}): ${patched_in_dex}"
      # Match the original DEX format and cap at API 34 because smali 3.0.10 writes
      # broken dex 041 headers (header_size=112 + garbage container_size) at -a >= 35,
      # which causes ART/zygote64 to abort on boot.
      local smali_api
      smali_api="$(python3 - "${dex}" "${ANDROID_SDK}" <<'PYEOF'
import sys
b = open(sys.argv[1], "rb").read(8)
sdk = int(sys.argv[2]) if sys.argv[2].isdigit() else 34
if b == b"dex\n039\x00":
    print(29)
elif b == b"dex\n038\x00":
    print(27)
elif b == b"dex\n037\x00":
    print(25)
elif b == b"dex\n035\x00":
    print(23)
else:
    print(min(sdk, 34))
PYEOF
)"
      local compile_ok=false
      for try_api in "${smali_api}" 34; do
        if smali a -a "${try_api}" "${dex_smali}" -o "${work}/new_${dex_base}" >/dev/null 2>&1 \
           && [ -s "${work}/new_${dex_base}" ]; then
          if python3 - "${work}/new_${dex_base}" <<'PYEOF'
import struct, sys
b = open(sys.argv[1], "rb").read()
magic = b[:8]
if not magic.startswith(b"dex\n"):
    raise SystemExit(f"bad dex magic: {magic!r}")
file_sz = struct.unpack_from("<I", b, 32)[0]
hdr_sz = struct.unpack_from("<I", b, 36)[0]
if file_sz != len(b):
    raise SystemExit(f"file_size {file_sz} != len {len(b)}")
if magic == b"dex\n041\x00":
    if hdr_sz != 120 or len(b) < 120:
        raise SystemExit(f"corrupt dex 041 header_size={hdr_sz} (expected 120)")
    container_sz, hdr_off = struct.unpack_from("<II", b, 112)
    if container_sz != len(b) or hdr_off != 0:
        raise SystemExit(f"corrupt dex 041 container_size={container_sz} hdr_off={hdr_off} (len={len(b)})")
elif hdr_sz != 112:
    raise SystemExit(f"unexpected dex header_size={hdr_sz} for {magic!r}")
PYEOF
          then
            if baksmali d -a "${try_api}" "${work}/new_${dex_base}" -o "${work}/verify_${dex_base%.dex}" >/dev/null 2>&1; then
              rm -rf "${work}/verify_${dex_base%.dex}"
              compile_ok=true
              log_info "Verified recompiled ${jar_name}/${dex_base} (smali -a ${try_api}, valid header & baksmali roundtrip)."
              break
            fi
            rm -rf "${work}/verify_${dex_base%.dex}"
          fi
        fi
        rm -f "${work}/new_${dex_base}"
        [ "${try_api}" = "34" ] && break
      done
      if [ "${compile_ok}" = "true" ]; then
        mv -f "${work}/new_${dex_base}" "${work}/orig/${dex_base}"
        modified_dexes+=("${dex_base}")
        echo "APPLIED ${jar_name}/${dex_base}: ${patched_in_dex}" >> "${MODS_REPORT}"
      else
        rm -f "${work}/new_${dex_base}"
        log_warn "smali recompile/verify failed for ${jar_name}/${dex_base}; reverting dex cleanly."
        echo "SKIP_RECOMPILE_ERR ${jar_name}/${dex_base}" >> "${MODS_REPORT}"
      fi
    fi
    rm -rf "${dex_smali}"
  done

  if [ "${#modified_dexes[@]}" -gt 0 ]; then
    # Inject ONLY updated classes*.dex back into original JAR (preserve META-INF/res/mime.types)
    (
      cd "${work}/orig"
      zip -q ../orig.jar "${modified_dexes[@]}"
    )
    zipalign -p -f 4 "${work}/orig.jar" "${work}/aligned.jar"
    sudo cp -f "${work}/aligned.jar" "${jar_path}"
    sudo chown 0:0 "${jar_path}"
    sudo chmod 0644 "${jar_path}"
    set_selinux_ctx "${jar_path}" "${jar_ctx}"

    # Remove stale oat/ and fs-verity metadata ONLY for the modified JAR
    local jar_dir
    jar_dir="$(dirname "${jar_path}")"
    local stem="${jar_name%.jar}"
    for arch in arm64 arm; do
      sudo rm -f "${jar_dir}/oat/${arch}/${stem}."{art,odex,vdex,art.fsv_meta,odex.fsv_meta,vdex.fsv_meta} \
                 "${jar_dir}/${arch}/${stem}."{art,odex,vdex,art.fsv_meta,odex.fsv_meta,vdex.fsv_meta} 2>/dev/null || true
    done
    log_info "Updated ${jar_name} (resources preserved, stale oat cleared for ${stem} only)."
  else
    log_info "No exact signature matches found in ${jar_name}; left completely untouched."
    echo "SKIP_NO_MATCH ${jar_name}: untouched" >> "${MODS_REPORT}"
  fi

  rm -rf "${work}"
}

# Verify Kashi's Mods-Center Apk-Signature-Verification-Patch upstream reachability (informational)
if [ "${OFFLINE_MODE:-false}" != "true" ]; then
  if curl -fsSL --max-time 8 "https://gitlab.com/api/v4/projects/mods-center%2FApk-Signature-Verification-Patch/repository/files/update.json/raw?ref=main" > "${WORK_DIR}/mods_center_sig.json" 2>/dev/null; then
    mc_ver="$(jq -r '.version // "unknown"' "${WORK_DIR}/mods_center_sig.json")"
    log_info "Mods-Center Apk-Signature-Verification-Patch upstream reference: ${mc_ver}"
    echo "UPSTREAM_REF Apk-Signature-Verification-Patch=${mc_ver}" >> "${MODS_REPORT}"
    rm -f "${WORK_DIR}/mods_center_sig.json"
  fi
fi

# Patch framework JARs safely (single signature patcher logic only)
for jar_rel in \
  "${SYS_ROOT}/framework/framework.jar" \
  "${SYS_ROOT}/framework/services.jar" \
  "${SYSTEM_EXT_MNT}/framework/miui-services.jar" \
  "${SYS_ROOT}/framework/miui-services.jar"; do
  [ -n "${jar_rel}" ] && [ -f "${jar_rel}" ] && patch_framework_jar_odex_safe "${jar_rel}"
done

# ------------------------------------------------------------------------------
# Apply curated config/props_tweaks.prop (deduplicated)
# ------------------------------------------------------------------------------
if [ -f "${PROPS_FILE}" ]; then
  TARGET_PROP="${PRODUCT_MNT}/etc/build.prop"
  [ -f "${TARGET_PROP}" ] || TARGET_PROP="${SYS_ROOT}/build.prop"
  if [ -f "${TARGET_PROP}" ]; then
    prop_ctx="$(get_selinux_ctx "${TARGET_PROP}" 2>/dev/null || echo "u:object_r:system_file:s0")"
    sudo python3 - "${TARGET_PROP}" "${PROPS_FILE}" "${MODS_REPORT}" <<'PYEOF'
import sys
target_path, tweaks_path, report_path = sys.argv[1:4]

tweaks = {}
order = []
with open(tweaks_path, "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k, v = k.strip(), v.strip()
        if k not in tweaks:
            order.append(k)
        tweaks[k] = v

lines = open(target_path, "r", encoding="utf-8", errors="replace").read().splitlines()
out_lines = []
seen = set()
for line in lines:
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        k = stripped.split("=", 1)[0].strip()
        if k in tweaks:
            if k not in seen:
                out_lines.append(f"{k}={tweaks[k]}")
                seen.add(k)
            continue
    out_lines.append(line)

missing = [k for k in order if k not in seen]
if missing:
    out_lines.append("")
    out_lines.append("# EXT4-RW-MOD-DEBLOAT-ROM-BUILDER Tweaks")
    for k in missing:
        out_lines.append(f"{k}={tweaks[k]}")

open(target_path, "w", encoding="utf-8").write("\n".join(out_lines) + "\n")
with open(report_path, "a", encoding="utf-8") as rf:
    rf.write(f"PROPS_APPLIED {target_path}: {len(order)} keys deduplicated\n")
PYEOF
    sudo chown 0:0 "${TARGET_PROP}"
    sudo chmod 0644 "${TARGET_PROP}"
    set_selinux_ctx "${TARGET_PROP}" "${prop_ctx}"
    log_info "Applied deduplicated props_tweaks.prop to ${TARGET_PROP}."
  fi
fi

log_info "Stage 06 complete."
