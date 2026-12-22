# HyperOS-MOD-BUILDER (`HyperOSLite`)

Automated, modular **Xiaomi HyperOS 2 / 3 / 4** (`Android 14–17`) **EXT4 Read-Write, Debloated & Kernel-Ready ROM Builder** targeting **Ubuntu 26.04** (both GitHub Actions `runs-on: ubuntu-26.04` and local Ubuntu 26.04) for **all Xiaomi, Redmi, and POCO devices** (both **MediaTek** and **Snapdragon** SoCs, Virtual A/B & A/B dynamic partitions).

Accepts **Xiaomi Fastboot `.tgz`** packages (`super.img`), **Recovery Full OTA `.zip`** packages (`payload.bin`), or **repack Fastboot `.zip`** packages (e.g. Greeshan `firmware-update/greeshan.img`) and produces a ready-to-flash Fastboot archive (`.zip` or `.tgz`) with brick-safe **`HyperOSLite-*.sh`** / **`HyperOSLite-*.bat`** installers and `SHA256SUMS.txt`.

---

## Supported Devices & HyperOS Matrix

- **All Xiaomi / Redmi / POCO devices** using dynamic partitions (`super.img` or OTA `payload.bin`) across **MediaTek** and **Qualcomm Snapdragon** platforms.
- **Custom Kernel Support:** Supply any device-specific AnyKernel3 zip via `kernel_zip_url` / `./prebuilts/`, use the bundled example (`AirStorm-Nethunter-OSS-*.zip` for `air`/`atmos`), or set `install_custom_kernel=false` to keep the ROM's stock kernel intact.

| HyperOS Version | Android Release | SDK | Auto-Detected Behavior |
| :--- | :--- | :--- | :--- |
| **HyperOS 2** | Android 14 / 15 | 34 / 35 | Matched Vanadium branch + `targetSdkVersion`, multi-version smali signatures |
| **HyperOS 3** | Android 15 / 16 | 35 / 36 | Matched Vanadium branch + `targetSdkVersion`, HyperOS 3 optional AI/telemetry debloat entries |
| **HyperOS 4** | Android 17 | 37 | Matched Vanadium branch + `targetSdkVersion`, graceful skip on changed smali method signatures |

---

## Key Capabilities

1. **Universal Kernel-Compatible EXT4 RW Conversion (`03_erofs_to_ext4_rw.sh` & `08_repack_ext4_super.sh`):**
   - Converts all EROFS dynamic partitions (`system`, `product`, `vendor`, `mi_ext`, `system_ext`, `odm`, `odm_dlkm`, `system_dlkm`, `vendor_dlkm`) to EXT4 RW formatted with `-O ^metadata_csum_seed,^orphan_file` (zero `shared_blocks`).
   - Preserves UID/GID, POSIX modes, symlinks, capabilities, and `security.selinux` xattrs via Python `os.setxattr` (no `chcon` on Ubuntu 26.04 AppArmor runners).
   - Compacts debloated EXT4 images cleanly (`-m 0`) within `lpdump` / `DeltaArchiveManifest` `GROUP_MAX_SIZE` (safely expanding/clamping a single active LP group up to `super_size - 16 MiB` for repacks that shrink group max size and for `lpmake` 1 MiB alignment), sets `dm-linear` attribute `none` for true RW mounting, and reserves **`+128 MB` writable headroom + `4096` extra inodes** on `vendor_dlkm` for **AnyKernel3** (`do.modules=1`, `do.systemless=0`).
2. **Debloat & Hardcoded Protection Guards (`04_debloat.sh` & `config/debloat_list.txt`):**
   - Strips Google bloatware (including `Gmail2`, `talkback`, `SwitchAccess`, `GoogleRestore`, `Gemini_arm64`, `AndroidSystemIntelligence`, `PrivateComputeServices`, `CrossDeviceServices`, `SearchSelector`, `HealthConnectStub`, `GoogleLocationHistory`, `FamilyLinkParentalControls`, `GooglePrintRecommendationService`), Xiaomi ad/telemetry daemons (`msa`, `analytics`, `daemon`, `SecurityCoreAdd`, `MIUICleanMasterGlobal-cleaner`), preinstalled 3rd-party apps, and cut borderline apps (`Notes`, `Weather`, `SoundRecorder`, `FileExplorer`, `Calculator`, `Joyose`).
   - **Strictly Protected:** Core Google (`Phonesky`, `GmsCore`/`PrebuiltGmsCore`, `GoogleServicesFramework`, `GooglePartnerSetup`, `ConfigUpdater`, GMS/Google XMLs), Xiaomi Dialer & Telephony (`TeleService`/`MtkTeleService`, `Telecom`/`MtkTelecom`, `Contacts`/`MIUIContactsTGlobal`, `InCallUI`/`InCallUIPhoneGlobalHyperOS`, `Mms`/`MiuiMmsGlobal`), HyperOS Core (`MiuiSystemUI`, `MiuiFramework`, `PowerKeeper`, `AuthManager`), and kept apps (`MiuiGallery`/`MIUIGalleryGlobal`, `DeskClock`/`MIUIDeskClockGlobal`, `ThemeManager`/`MIUIThemeManagerGlobal`).
   - `SecurityCenter` (`SecurityCenter`/`MIUISecurityCenterGlobal`) is protected by default (`remove_security_center=false`); opt-in `remove_security_center=true` removes it together with its `XiaomiAccount`/`CloudService`/`FindDevice` chain.
3. **Vanadium WebView, Via Browser, Latest Gboard User App & Custom UI Sounds (`05_install_vanadium_via_ui.sh`):**
   - Installs GrapheneOS **Vanadium WebView** + SDK-matched `VanadiumWebViewOverlay.apk` (`apktool` 3.0.3, dynamically extracted signing cert, `com.google.android.webview` kept whitelisted as user-installable; skips duplicate `lib/` extraction when `extractNativeLibs=false`).
   - Replaces Chrome & Mi Browser with **Via Browser Global (`mark.via.gp`)** from `viayoo.com`.
   - Replaces stock system Gboard with the **latest Gboard (`com.google.android.inputmethod.latin`)** installed into `product/data-app/Gboard/` as a removable, Play-Store-updatable user app.
   - Replaces UI sounds from `UI.zip` across all active `media/audio/ui` partition directories without extension collisions.
4. **Custom Kernel & Dual-Stage Module Integration (`05b_integrate_kernel.sh`):**
   - Integrates any AnyKernel3 zip (`Image`/`Image.gz`/`Image.lz4`/`-dtb`, `UTS_RELEASE` verification, optional `dtb`/`dtbo.img`), syncs Stage-1 `.ko` modules into `vendor_boot.img` ramdisks (respecting `xiaomi_hold.list` with strict GKI KMI `module_layout` + `__versions` CRC verification), and syncs Stage-2 `.ko` modules (debug-stripped with `llvm-strip --strip-debug`) into `vendor_dlkm/lib/modules/` with regenerated `depmod` & `modules.load`.
   - Runs **before** `07_patch_fstab_vbmeta.sh`.
5. **ODEX-Preserving Mods & Dual-Location `fstab` + `vbmeta` (`06` & `07`):**
   - Applies single-patcher `Apk-Signature-Verification-Patch` smali patches on embedded DEXs (API-capped for valid DEX headers & `baksmali` roundtrip, avoiding `dex 041` corruption) without touching untouched `.odex`/`.vdex`/`.art`, plus deduplicated `config/props_tweaks.prop`.
   - Patches `fstab.*` in both `vendor/etc/` and `vendor_boot.img` ramdisks (`erofs` -> `ext4`, `avb=` stripped, bind-mount safe) with re-extraction persistence verification, and sets `Flags: 3` on `vbmeta*.img` (flashed plain without `--disable-verity`/`--disable-verification` flags).
6. **12-Point Automated Pre-Package Safety Audit (`08b_audit_rom.sh`):**
   - Aborts build before packaging/upload if any check fails (`e2fsck -fn`, `tune2fs -l` feature check, `vendor_dlkm` free MB/inodes, `lpdump` layout & budget, `avbtool` `Flags: 3`, dual-location `fstab.*`, kernel `UTS_RELEASE` & Stage-1 `.ko` ABI compatibility, `modules.dep`/`modules.load` integrity, `security.selinux` xattrs including `init_exec`, core packages including `*HyperOS*` repack names, APK/audio/DEX header verification, and `HyperOSLite-*` flash-script/image safety audit).

---

## Hard Safety Guarantees (Never Bricks Bootloader or NV)

Whether you start from a Fastboot `.tgz` or an OTA `.zip`:
- **Never ships or flashes bootloader/critical images:** `preloader*`, `xbl*`, `abl*`, `lk*`, `tee*`, `gz*`, `tz*`, `hyp*`, `devcfg*`, `keymaster*`, `nvram*`, `nvdata*`, `nvcfg*`, `persist*`, `protect*`, `proinfo*`, `frp*`, `seccfg*`, and `otp*` are **stripped from staging and forbidden from all installer scripts**.
- **Never locks the bootloader:** No `fastboot oem lock` or `fastboot flashing lock` commands are ever emitted.
- **Enforced by Stage 08b Check 12:** The build aborts automatically if any `HyperOSLite-*.sh`/`.bat` or staged `images/` contains any forbidden command or critical image.

---

## Repository Structure

```text
.
├── .github/workflows/
│   └── build-hyperos-rw.yml          # GitHub Actions CI workflow (ubuntu-26.04)
├── config/
│   ├── debloat_list.txt              # Editable HyperOS 2/3/4 debloat list
│   └── props_tweaks.prop             # Safe universal build.prop tweaks
├── prebuilts/                        # Optional drop-in APKs/zips for offline builds
├── scripts/
│   ├── lib_common.sh                 # Logging, EXIT mount trap, stderr-safe mount helpers, SAR resolver, os.setxattr, version detect
│   ├── 00_setup_env.sh               # Ubuntu 26.04 apt toolchain + lptools/magiskboot/avbtool/apktool/smali
│   ├── 01_download_extract.sh        # Fastboot .tgz, OTA .zip, or repack .zip (e.g. greeshan.img) download & extraction
│   ├── 02_unpack_super.sh            # Sparse/lpdump/lpunpack or OTA payload.bin manifest extraction
│   ├── 03_erofs_to_ext4_rw.sh        # EROFS -> EXT4 RW conversion
│   ├── 04_debloat.sh                 # Debloat with Core Google, Dialer, HyperOS & SecurityCenter guards
│   ├── 05_install_vanadium_via_ui.sh # Vanadium WebView, Via Browser, Gboard user app, UI.zip sounds
│   ├── 05b_integrate_kernel.sh       # Custom kernel & dual-stage module sync (runs before Stage 07)
│   ├── 06_apply_mods.sh              # ODEX-preserving signature patch + props_tweaks.prop
│   ├── 07_patch_fstab_vbmeta.sh      # Dual-location fstab.* + vbmeta Flags: 3
│   ├── 08_repack_ext4_super.sh       # EXT4 compaction, budget guard, Virtual A/B lpmake, HyperOSLite-* scripts
│   ├── 08b_audit_rom.sh              # Mandatory 12-point pre-package safety audit gate
│   └── 09_package_upload.sh          # Archive packaging, SHA256SUMS.txt, sendit.sh upload & summary
├── build_local.sh                    # Local Ubuntu 26.04 build runner (online or OFFLINE_MODE=true)
├── LICENSE                           # MIT License
└── README.md
```

---

## GitHub Actions Usage (`ubuntu-26.04`)

1. Open **Actions -> Build HyperOSLite EXT4-RW ROM (All Xiaomi Devices / HyperOS 2-4) -> Run workflow**.
2. Paste a direct URL or path for `rom_url` (Fastboot `.tgz`, Full OTA `.zip`, or repack Fastboot `.zip` such as Greeshan).
3. Configure optional toggles (`rw_mode`, `vendor_dlkm_extra_mb`, `debloat_enabled`, `remove_security_center`, `install_vanadium`, `install_via_browser`, `install_gboard_user`, `install_ui_sounds`, `install_custom_kernel`, `apply_mods`, `output_format`: `tgz` or `zip`).
4. When finished, open the workflow **Summary** for the `sendit.sh` download link(s), `SHA-256`, partition size table, reports, and 12-point audit status.

---

## Local Ubuntu 26.04 Usage (Online & Offline)

```bash
git clone https://github.com/mizdrake7/HyperOS-MOD-BUILDER.git
cd HyperOS-MOD-BUILDER

# Online build from remote URL or local archive:
ROM_URL="https://.../device_images_OS2.0.xxx.tgz" ./build_local.sh
# Or build .zip and upload to sendit.sh:
OUTPUT_FORMAT=zip UPLOAD_ENABLED=true ./build_local.sh /path/to/rom.zip

# 100% Offline build (place VanadiumWebView.apk, VanadiumConfig.apk, Via.apk, Gboard.apk, UI.zip in ./prebuilts/):
OFFLINE_MODE=true OUTPUT_FORMAT=zip ./build_local.sh /path/to/rom.zip
```

---

## Safe Fastboot Flashing Guide (`HyperOSLite-*`)

> **Prerequisites:** Bootloader must be **unlocked**. On first flash switching from stock EROFS to EXT4 RW, use `HyperOSLite-Flash-WipeData` (or wipe data in recovery).

1. Extract the generated `.zip` (or `.tgz`) archive and verify checksum:
   ```bash
   sha256sum -c SHA256SUMS.txt
   ```
2. Reboot into **Fastboot mode** (`Vol Down + Power`).
3. Run the safe flasher (never flashes `preloader` or critical NV/bootloader partitions, never locks bootloader):
   - **Keep Data (dirty update on existing HyperOSLite EXT4-RW):**
     - Linux/macOS: `chmod +x HyperOSLite-Flash.sh && ./HyperOSLite-Flash.sh`
     - Windows: `HyperOSLite-Flash.bat`
   - **Clean Flash (explicit `erase userdata/metadata/misc`, Termux-safe — recommended on first EROFS -> EXT4 RW install):**
     - Linux/macOS: `chmod +x HyperOSLite-Flash-WipeData.sh && ./HyperOSLite-Flash-WipeData.sh`
     - Windows: `HyperOSLite-Flash-WipeData.bat`

---

## AnyKernel3 `vendor_dlkm` Flashing Notes

`vendor_dlkm` is built as uncompressed EXT4 RW (`^metadata_csum_seed`, `^orphan_file`, `^shared_blocks`, `lp_attr=none`) with **`+114–128 MB` free writable space** and **`4000+` free inodes**. AnyKernel3 kernel packages configured with `do.modules=1` and `do.systemless=0` can mount `/vendor_dlkm` RW directly, push updated `.ko` modules, and regenerate `modules.dep`/`modules.load`/`modules.alias` without `ENOSPC` or read-only errors.
