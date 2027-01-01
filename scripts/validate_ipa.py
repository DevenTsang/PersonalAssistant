#!/usr/bin/env python3
"""Validate an unsigned iOS IPA before installing / uploading.

Checks that catch the real failures we hit:
  - corrupt zip
  - missing or unreadable Info.plist / CFBundleIdentifier / CFBundleExecutable
  - root-level reserved folders inside the .app (e.g. Resources/) -> iOS installer
    reports IXErrorDomain code 13 "Missing bundle ID"
  - executable missing or not arm64 Mach-O
  - expected on-device model files missing
"""
import argparse
import json
import plistlib
import struct
import sys
import zipfile

KWS_FILES = [
    "encoder.int8.onnx",
    "decoder.onnx",
    "joiner.int8.onnx",
    "tokens.txt",
    "keywords.txt",
]
CAMPP_FILES = ["campplus_zh_en_advanced.onnx"]
VAD_FILES = ["silero_vad.onnx"]
PRONUNCIATION_FILES = [
    "Pronunciation/polyphone.tsv",
    "Pronunciation/homophones.tsv",
    "Pronunciation/chars.tsv",
    "Pronunciation/surnames.tsv",
    "Pronunciation/g2p_meta.json",
    "Pronunciation/lexicon.bin.b64",
    "Pronunciation/g2p.onnx.b64",
]
RESERVED_ROOT_DIRS = {"Resources", "__MACOSX"}
INTENT_ACTIONS = ("StartVoiceAssistantIntent", "StartVoiceWakeIntent", "StartVoiceMayMayIntent")
QUICK_ACTION_ENROLL = "com.deven.personalassistant.enrollVoiceprint"
ARM64_CPU_TYPE = 0x0100000C
FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
FAT_MAGIC_64 = 0xCAFEBABF
THIN_MACHO_MAGICS = {
    b"\xcf\xfa\xed\xfe": "<I",  # MH_MAGIC_64 little endian
    b"\xfe\xed\xfa\xcf": ">I",
    b"\xce\xfa\xed\xfe": "<I",  # MH_MAGIC 32 little endian
    b"\xfe\xed\xfa\xce": ">I",
}


def macho_has_arm64(data: bytes) -> bool:
    if len(data) < 8:
        return False
    magic_be = struct.unpack(">I", data[:4])[0]
    if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
        n = struct.unpack(">I", data[4:8])[0]
        entry_size = 32 if magic_be == FAT_MAGIC_64 else 20
        for i in range(n):
            off = 8 + i * entry_size
            if off + 8 > len(data):
                return False
            cputype = struct.unpack(">I", data[off : off + 4])[0]
            if cputype == ARM64_CPU_TYPE:
                return True
        return False
    if magic_be == FAT_CIGAM:  # little-endian fat header is invalid in practice; reject
        return False
    if data[:4] in THIN_MACHO_MAGICS:
        fmt = THIN_MACHO_MAGICS[data[:4]]
        cputype = struct.unpack(fmt, data[4:8])[0]
        return cputype == ARM64_CPU_TYPE
    return False


def validate(ipa_path: str, skip_models: bool, require_kws: bool) -> list[str]:
    errors: list[str] = []
    try:
        z = zipfile.ZipFile(ipa_path)
    except (zipfile.BadZipFile, OSError) as e:
        return [f"cannot open ipa: {e}"]

    with z:
        bad = z.testzip()
        if bad is not None:
            return [f"corrupt zip entry: {bad}"]
        names = z.namelist()
        if any(n.startswith("__MACOSX/") for n in names):
            errors.append("ipa contains __MACOSX metadata")

        apps = sorted({n.split("/")[1] for n in names if n.startswith("Payload/") and len(n.split("/")) > 1 and n.split("/")[1].endswith(".app")})
        if len(apps) != 1:
            return errors + [f"expected exactly one Payload/*.app, found {apps or 'none'}"]
        app = apps[0]
        prefix = f"Payload/{app}/"
        app_files = [n for n in names if n.startswith(prefix)]
        if not app_files:
            return errors + [f"app bundle {app} has no files"]

        # 1. root-level reserved directories
        root_dirs = set()
        for n in app_files:
            rel = n[len(prefix):]
            if "/" in rel:
                root_dirs.add(rel.split("/", 1)[0])
        for d in sorted(root_dirs & RESERVED_ROOT_DIRS):
            errors.append(
                f"app bundle root contains reserved directory '{d}/' "
                f"(iOS installer rejects it with Missing bundle ID; rename it, e.g. Models/)"
            )

        # 2. Info.plist
        plist_name = prefix + "Info.plist"
        if plist_name not in names:
            errors.append("Info.plist missing at app root")
            info = {}
        else:
            raw = z.read(plist_name)
            if not raw:
                errors.append("Info.plist is empty")
                info = {}
            else:
                try:
                    info = plistlib.loads(raw)
                except Exception as e:  # noqa: BLE001
                    errors.append(f"Info.plist unreadable: {e}")
                    info = {}
        bundle_id = str(info.get("CFBundleIdentifier", "")).strip()
        if not bundle_id or bundle_id.startswith("$("):
            errors.append(f"invalid CFBundleIdentifier: {bundle_id!r}")
        exe = str(info.get("CFBundleExecutable", "")).strip()
        if not exe or exe.startswith("$("):
            errors.append(f"invalid CFBundleExecutable: {exe!r}")
        elif prefix + exe not in names:
            errors.append(f"executable '{exe}' not found in app bundle")
        else:
            if not macho_has_arm64(z.read(prefix + exe)):
                errors.append(f"executable '{exe}' is not arm64 Mach-O")
        if not info.get("MinimumOSVersion"):
            errors.append("Info.plist missing MinimumOSVersion")
        for key in ("CFBundleShortVersionString", "CFBundleVersion"):
            if not info.get(key):
                errors.append(f"Info.plist missing {key}")
        if not info.get("NSMicrophoneUsageDescription"):
            errors.append("Info.plist missing NSMicrophoneUsageDescription")
        if not info.get("UIFileSharingEnabled"):
            errors.append("Info.plist missing UIFileSharingEnabled (needed for log file access)")
        if str(info.get("CFBundleDisplayName", "")).strip() != "Mate":
            errors.append(f"CFBundleDisplayName should be Mate, got {info.get('CFBundleDisplayName')!r}")
        if str(info.get("CFBundleIconName", "")).strip() != "AppIcon":
            errors.append(f"CFBundleIconName should be AppIcon, got {info.get('CFBundleIconName')!r}")
        if prefix + "Assets.car" not in names:
            errors.append("Assets.car missing in app bundle (AppIcon.icon was not compiled)")
        shortcut_items = info.get("UIApplicationShortcutItems") or []
        shortcut_types = [
            str(i.get("UIApplicationShortcutItemType", "")) for i in shortcut_items if isinstance(i, dict)
        ]
        if QUICK_ACTION_ENROLL not in shortcut_types:
            errors.append(f"Info.plist UIApplicationShortcutItems missing {QUICK_ACTION_ENROLL}")

        # 3. models
        if not skip_models:
            models_prefix = prefix + "Models/"
            if models_prefix not in names and not any(n.startswith(models_prefix) for n in names):
                errors.append("Models/ directory missing in app bundle")
            else:
                if require_kws:
                    for f in KWS_FILES:
                        if models_prefix + "kws/" + f not in names:
                            errors.append(f"missing Models/kws/{f}")
                for f in CAMPP_FILES:
                    if models_prefix + "campplus/" + f not in names:
                        errors.append(f"missing Models/campplus/{f}")
                for f in VAD_FILES:
                    if models_prefix + "vad/" + f not in names:
                        errors.append(f"missing Models/vad/{f}")

        # 3b. TTS pronunciation lexicon
        for f in PRONUNCIATION_FILES:
            if prefix + f not in names:
                errors.append(f"missing {f}")

        # 4. Settings.bundle (system Settings app page)
        sb_prefix = prefix + "Settings.bundle/"
        root_plist = sb_prefix + "Root.plist"
        if root_plist not in names:
            errors.append("Settings.bundle/Root.plist missing in app bundle")
        else:
            try:
                sb = plistlib.loads(z.read(root_plist))
                spec = sb.get("PreferenceSpecifiers")
                if not isinstance(spec, list) or not spec:
                    errors.append("Settings.bundle/Root.plist has no PreferenceSpecifiers")
                else:
                    for item in spec:
                        if not isinstance(item, dict):
                            continue
                        t = item.get("Type")
                        # PSMultiValueSpecifier / PSRadioGroupSpecifier broke Settings.bundle on iOS 18+.
                        if t in ("PSMultiValueSpecifier", "PSRadioGroupSpecifier"):
                            errors.append(f"Settings.bundle/Root.plist uses unstable specifier {t}")
                        if t == "PSChildPaneSpecifier":
                            child = item.get("File")
                            if child and sb_prefix + child + ".plist" not in names:
                                errors.append(f"Settings.bundle child page missing: {child}.plist")
            except Exception as e:  # noqa: BLE001
                errors.append(f"Settings.bundle/Root.plist unreadable: {e}")

        # 5. App Intents metadata + zh-Hans localization (Vocal Shortcuts visibility)
        localizations = info.get("CFBundleLocalizations") or []
        if "zh-Hans" not in localizations:
            errors.append(f"Info.plist CFBundleLocalizations should contain zh-Hans, got {localizations!r}")
        if prefix + "zh-Hans.lproj/AppShortcuts.strings" not in names:
            errors.append("zh-Hans.lproj/AppShortcuts.strings missing in app bundle")
        meta_prefix = prefix + "Metadata.appintents/"
        actions_name = meta_prefix + "extract.actionsdata"
        if actions_name not in names:
            errors.append("Metadata.appintents/extract.actionsdata missing (App Intents not indexed)")
        else:
            try:
                data = json.loads(z.read(actions_name))
                actions = data.get("actions", {})
                for act in INTENT_ACTIONS:
                    item = actions.get(act)
                    if not item:
                        errors.append(f"App Intent action missing: {act}")
                    elif not item.get("isDiscoverable", False):
                        errors.append(f"App Intent action not discoverable: {act}")
                if len(data.get("autoShortcuts", [])) < 3:
                    errors.append("Metadata.appintents has fewer than 3 autoShortcuts")
            except Exception as e:  # noqa: BLE001
                errors.append(f"extract.actionsdata unreadable: {e}")
        ssu_name = meta_prefix + "root.ssu.yaml"
        if ssu_name not in names:
            errors.append("Metadata.appintents/root.ssu.yaml missing")
        elif "locale: zh-Hans" not in z.read(ssu_name).decode("utf-8", "replace"):
            errors.append("root.ssu.yaml has no zh-Hans locale corpus")

        if not errors:
            print(f"OK {ipa_path}")
            print(f"  app: {app}")
            print(f"  bundle_id: {bundle_id}")
            print(f"  executable: {exe} (arm64)")
            print(f"  version: {info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')}), minOS {info.get('MinimumOSVersion')}")
            print(f"  entries: {len(names)}, size: {sum(i.file_size for i in z.infolist())} bytes uncompressed")
    return errors


def main() -> int:
    ap = argparse.ArgumentParser(description="Validate unsigned iOS IPA layout and metadata")
    ap.add_argument("ipa")
    ap.add_argument("--skip-models", action="store_true", help="do not require Models/kws and Models/campplus")
    ap.add_argument("--no-kws", action="store_true", help="do not require Models/kws files")
    args = ap.parse_args()
    errors = validate(args.ipa, args.skip_models, not args.no_kws)
    if errors:
        print(f"FAIL {args.ipa}", file=sys.stderr)
        for e in errors:
            print(f"  - {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
