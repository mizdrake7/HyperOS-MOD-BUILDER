#!/usr/bin/env bash
# Stage 04: Execute approved HyperOS debloat with Core Google, Xiaomi Dialer & SecurityCenter guards

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib_common.sh
source "${SCRIPT_DIR}/lib_common.sh"

ensure_work_dirs
register_cleanup_trap
log_stage "Stage 04: Debloat & Core Protection"

DEBLOAT_ENABLED="${DEBLOAT_ENABLED:-true}"
REMOVE_SECURITY_CENTER="${REMOVE_SECURITY_CENTER:-false}"
INSTALL_GBOARD_USER="${INSTALL_GBOARD_USER:-true}"
DEBLOAT_LIST="${CONFIG_DIR}/debloat_list.txt"
DEBLOAT_REPORT="${REPORT_DIR}/debloat_report.txt"
DEBLOAT_STATS="${WORK_DIR}/debloat_stats.env"

: > "${DEBLOAT_REPORT}"

if [ "${DEBLOAT_ENABLED}" != "true" ]; then
  log_info "DEBLOAT_ENABLED=false; skipping debloat."
  printf 'DEBLOAT_REMOVED_COUNT=0\nDEBLOAT_RECLAIMED_MB=0\n' > "${DEBLOAT_STATS}"
  exit 0
fi

[ -f "${DEBLOAT_LIST}" ] || die "Missing debloat list: ${DEBLOAT_LIST}"

# Mount all available dynamic partitions RW
SYS_MNT="$(mount_ext4_rw_dir system)"
SYS_ROOT="$(resolve_sys_root "${SYS_MNT}")"
PART_ROOTS=("${SYS_ROOT}")
for p in product system_ext vendor mi_ext odm cust; do
  if mnt="$(mount_ext4_rw_dir "${p}" 2>/dev/null)"; then
    PART_ROOTS+=("${mnt}")
  fi
done

# Protected packages & directory stems (NEVER removed regardless of config)
is_protected() {
  local token="$1"
  case "${token}" in
    # Core Google
    Phonesky|PrebuiltGmsCore|GmsCore|GoogleServicesFramework|GooglePartnerSetup|ConfigUpdater|\
    com.android.vending|com.google.android.gms|com.google.android.gsf|\
    com.google.android.partnersetup|com.google.android.configupdater)
      return 0 ;;
    # Xiaomi Dialer & Telephony (AOSP + MediaTek + HyperOS Global names)
    MiuiContacts|Contacts|MIUIContactsTGlobal|InCallUI|InCallUIPhoneGlobalHyperOS|\
    Mms|MiuiMmsGlobal|MtkMmsService|Telecom|MtkTelecom|TeleService|MtkTeleService|\
    MtkTelephonyProvider|MtkTelephonyAssist|HyperPhone|CallLogBackup|\
    com.android.contacts|com.android.incallui|com.android.mms|\
    com.android.server.telecom|com.android.phone|com.android.providers.blockednumber)
      return 0 ;;
    # Boot-Critical HyperOS Core & User-Kept Group 4
    MiuiSystemUI|MiuiFramework|Framework|framework-res|PowerKeeper|AuthManager|\
    MiuiGallery|MIUIGalleryGlobal|ExtraPhoto|ExtraPhotoGlobal|\
    DeskClock|MIUIDeskClockGlobal|ThemeManager|MIUIThemeManagerGlobal|\
    com.android.systemui|com.miui.powerkeeper|com.lbe.security.miui|\
    com.miui.gallery|com.android.deskclock|com.android.thememanager)
      return 0 ;;
    # SecurityCenter & Xiaomi Cloud dependency chain (protected unless opt-in)
    SecurityCenter|MIUISecurityCenterGlobal|com.miui.securitycenter|\
    XiaomiAccount|MIUIXiaomiAccountGlobal|CloudService|MIUICloudServiceGlobal|\
    CloudBackup|MIUICloudBackupGlobal|CloudSync|MiCloudSdk|XMSF|XMSFKeeper|\
    XiaomiServiceFrameworkGlobal|FindDevice|\
    com.xiaomi.account|com.miui.cloudservice|com.miui.cloudbackup|com.miui.micloudsync|\
    com.xiaomi.micloud.sdk|com.xiaomi.xmsf|com.xiaomi.finddevice)
      if [ "${REMOVE_SECURITY_CENTER}" != "true" ]; then
        return 0
      fi
      return 1 ;;
  esac
  return 1
}

# Build target list from config/debloat_list.txt
TARGETS=()
while IFS= read -r raw_line || [ -n "${raw_line}" ]; do
  line="${raw_line%%#*}"
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [ -n "${line}" ] || continue
  if is_protected "${line}"; then
    log_warn "Skipping protected entry in debloat_list.txt: ${line}"
    continue
  fi
  TARGETS+=("${line}")
done < "${DEBLOAT_LIST}"

if [ "${REMOVE_SECURITY_CENTER}" = "true" ]; then
  log_warn "remove_security_center=true: removing SecurityCenter and Xiaomi Account/Cloud/FindDevice chain."
  TARGETS+=(
    SecurityCenter com.miui.securitycenter
    XiaomiAccount com.xiaomi.account
    CloudService com.miui.cloudservice
    CloudBackup com.miui.cloudbackup
    CloudSync com.miui.micloudsync
    MiCloudSdk com.xiaomi.micloud.sdk
    XMSF XMSFKeeper com.xiaomi.xmsf
    FindDevice com.xiaomi.finddevice
  )
fi

if [ "${INSTALL_GBOARD_USER}" = "true" ]; then
  log_info "INSTALL_GBOARD_USER=true: queuing stock system Gboard for replacement as user app (data-app)."
  TARGETS+=(LatinIMEGooglePrebuilt Gboard LatinIME com.google.android.inputmethod.latin)
fi

# Build fast lookup set and remove matching app directories safely via Python
REMOVED_SUMMARY="$(sudo python3 - "${DEBLOAT_REPORT}" "${REMOVE_SECURITY_CENTER}" "${TARGETS[@]}" -- "${PART_ROOTS[@]}" <<'PYEOF'
import os, shutil, subprocess, sys

report_path = sys.argv[1]
remove_sc = sys.argv[2] == "true"
args = sys.argv[3:]
sep = args.index("--")
targets = set(args[:sep])
roots = args[sep + 1:]

protected_names = {
    "Phonesky", "PrebuiltGmsCore", "GmsCore", "GoogleServicesFramework",
    "GooglePartnerSetup", "ConfigUpdater",
    "com.android.vending", "com.google.android.gms", "com.google.android.gsf",
    "com.google.android.partnersetup", "com.google.android.configupdater",
    "MiuiContacts", "Contacts", "InCallUI", "Mms", "Telecom", "TeleService", "CallLogBackup",
    "com.android.contacts", "com.android.incallui", "com.android.mms",
    "com.android.server.telecom", "com.android.phone",
    "MiuiSystemUI", "MiuiFramework", "PowerKeeper", "AuthManager",
    "MiuiGallery", "ExtraPhoto", "DeskClock", "ThemeManager",
    "com.android.systemui", "com.miui.powerkeeper", "com.lbe.security.miui",
    "com.miui.gallery", "com.android.deskclock", "com.android.thememanager",
}
if not remove_sc:
    protected_names.update({
        "SecurityCenter", "com.miui.securitycenter",
        "XiaomiAccount", "CloudService", "CloudBackup", "CloudSync",
        "MiCloudSdk", "XMSF", "XMSFKeeper", "FindDevice",
        "com.xiaomi.account", "com.miui.cloudservice", "com.miui.cloudbackup",
        "com.miui.micloudsync", "com.xiaomi.micloud.sdk", "com.xiaomi.xmsf",
        "com.xiaomi.finddevice",
    })

pkg_targets = {t for t in targets if "." in t}

def dir_size_bytes(path):
    total = 0
    if os.path.isfile(path):
        return os.path.getsize(path)
    for dp, _, fns in os.walk(path, followlinks=False):
        for fn in fns:
            fp = os.path.join(dp, fn)
            if not os.path.islink(fp):
                try:
                    total += os.path.getsize(fp)
                except OSError:
                    pass
    return total

def get_apk_package(apk_path):
    try:
        out = subprocess.check_output(
            ["aapt", "dump", "badging", apk_path],
            stderr=subprocess.DEVNULL, text=True, timeout=15
        )
        for line in out.splitlines():
            if line.startswith("package: name='"):
                return line.split("name='", 1)[1].split("'", 1)[0]
    except Exception:
        pass
    return ""

app_subdirs = [
    "app", "priv-app", "data-app", "third-app", "overlay",
    "product/app", "product/priv-app", "product/data-app", "product/overlay",
    "system_ext/app", "system_ext/priv-app",
    "vendor/app", "vendor/priv-app", "vendor/overlay",
]

removed = []
total_bytes = 0

for root in roots:
    for sub in app_subdirs:
        base = os.path.join(root, sub)
        if not os.path.isdir(base):
            continue
        for entry in sorted(os.listdir(base)):
            full = os.path.join(base, entry)
            if entry in protected_names:
                continue
            should_remove = False
            matched_reason = ""
            if entry in targets:
                should_remove = True
                matched_reason = f"name:{entry}"
            elif entry.endswith(".apk") and entry[:-4] in targets:
                should_remove = True
                matched_reason = f"apk:{entry}"
            elif os.path.isdir(full) and pkg_targets:
                apks = [os.path.join(full, f) for f in os.listdir(full) if f.endswith(".apk")]
                for apk in apks:
                    pkg = get_apk_package(apk)
                    if pkg in protected_names:
                        should_remove = False
                        break
                    if pkg in pkg_targets:
                        should_remove = True
                        matched_reason = f"pkg:{pkg}"
                        break
            elif os.path.isfile(full) and full.endswith(".apk") and pkg_targets:
                pkg = get_apk_package(full)
                if pkg not in protected_names and pkg in pkg_targets:
                    should_remove = True
                    matched_reason = f"pkg:{pkg}"

            if should_remove:
                sz = dir_size_bytes(full)
                if os.path.isdir(full):
                    shutil.rmtree(full)
                else:
                    os.remove(full)
                total_bytes += sz
                removed.append((full, sz, matched_reason))

# Remove orphaned oat/ dirs in app/priv-app if no APK exists in parent
for root in roots:
    for sub in ("app", "priv-app", "product/app", "product/priv-app", "system_ext/app", "system_ext/priv-app"):
        base = os.path.join(root, sub)
        if not os.path.isdir(base):
            continue
        for entry in os.listdir(base):
            full = os.path.join(base, entry)
            if os.path.isdir(full):
                entries = os.listdir(full)
                if entries == ["oat"]:
                    sz = dir_size_bytes(full)
                    shutil.rmtree(full)
                    total_bytes += sz
                    removed.append((full, sz, "orphan_oat"))

mb = total_bytes / (1024 * 1024)
with open(report_path, "w", encoding="utf-8") as rf:
    rf.write(f"Debloat removed items: {len(removed)}\n")
    rf.write(f"Total reclaimed: {mb:.2f} MB ({total_bytes} bytes)\n\n")
    for path, sz, reason in removed:
        rf.write(f"[{reason}] ({sz/1048576:.2f} MB) {path}\n")

print(f"{len(removed)} {mb:.2f}")
PYEOF
)"

REMOVED_COUNT="${REMOVED_SUMMARY%% *}"
RECLAIMED_MB="${REMOVED_SUMMARY##* }"

cat > "${DEBLOAT_STATS}" <<EOF
DEBLOAT_REMOVED_COUNT=${REMOVED_COUNT}
DEBLOAT_RECLAIMED_MB=${RECLAIMED_MB}
EOF

log_info "Debloat complete: removed ${REMOVED_COUNT} entries, reclaimed ${RECLAIMED_MB} MB."
if [ "${REMOVE_SECURITY_CENTER}" = "true" ]; then
  append_summary "> **Notice:** \`remove_security_center=true\` was enabled — \`SecurityCenter\` and its Xiaomi Account/Cloud/FindDevice dependency chain were removed."
fi
