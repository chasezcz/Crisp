#!/usr/bin/env python3
"""One-time initializer for chasezcz's Crisp fork scenes and virtual display.

- 休闲: unchanged fields + physical rotation (T270LG 0°, Mi Monitor 90°).
- 认真: keep resolution/brightness/connectivity; add rotation; drop stale ghost UUID
  926E6D1C-... (no such display online); bind shortcut ⌃⌥⌘D (keyCode 2, carbon 0x1900).
- station 远程: left completely untouched.
- nexus 远程: rewritten as a true Laptop Mode (headlessOnly) preset targeting the saved
  Crisp virtual display config at logical 1920x1200 HiDPI @ 60 Hz at (0,0), bound to ⌃⌥⌘N.
"""
import json
import os
import plistlib
import shutil
import subprocess
import sys
import uuid

PRESETS_PATH = os.path.expanduser("~/Library/Application Support/Crisp/presets.json")
BACKUP_PATH = os.path.expanduser("~/Library/Application Support/Crisp/presets.backup.json")
VIRTUAL_CONFIG_KEY = "crisp.VirtualDisplayConfigs"
CARBON_CTRL_OPT_CMD = 0x0100 | 0x0800 | 0x1000  # 0x1900 == 6400


def crisp_identity_uuid(config_id_str: str) -> str:
    raw = config_id_str.replace("-", "").upper()
    product = raw[0:8]
    serial = raw[8:16]
    return f"0000EEEE-{product[0:4]}-{product[4:8]}-{serial[0:4]}-{serial[4:8]}00000000"


def load_virtual_configs() -> list[dict]:
    raw = subprocess.check_output(["defaults", "export", "com.crisp.app", "-"])
    plist = plistlib.loads(raw)
    data = plist.get(VIRTUAL_CONFIG_KEY)
    return json.loads(bytes(data)) if data else []


def save_virtual_configs(configs: list[dict]) -> None:
    encoded = json.dumps(configs, ensure_ascii=False).encode("utf-8")
    subprocess.run(
        ["defaults", "write", "com.crisp.app", VIRTUAL_CONFIG_KEY, "-data", encoded.hex()],
        check=True,
    )


def entry_id_for(preset: dict, seed: str) -> str:
    return str(uuid.uuid5(uuid.NAMESPACE_OID, f"{preset.get('id', seed)}:{seed}")).upper()


def main() -> None:
    dry_run = "--dry-run" in sys.argv
    pgreps = subprocess.run(["pgrep", "-x", "Crisp"], capture_output=True).returncode == 0
    if pgreps and not dry_run:
        print("Error: Crisp is running. Quit Crisp first.", file=sys.stderr)
        sys.exit(2)

    presets = json.load(open(PRESETS_PATH, encoding="utf-8")) if os.path.exists(PRESETS_PATH) else []

    virtual_configs = load_virtual_configs()
    target_config = next(
        (c for c in virtual_configs
         if c.get("name") == "nexus  screen" or c.get("id") == "FC2FD875-532F-473B-9567-266116C35CA8"),
        None,
    )
    if target_config is None:
        target_config = {
            "id": "FC2FD875-532F-473B-9567-266116C35CA8",
            "name": "nexus  screen",
            "autoCreate": False,
        }
        virtual_configs.append(target_config)
    target_config.update({
        "width": 1920,
        "height": 1200,
        "refreshRate": 60,
        "hiDPI": True,
        "startsHiDPI": True,
        "autoCreate": False,
    })
    v_uuid = crisp_identity_uuid(target_config["id"])

    t270_uuid = "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243"
    mi_uuid = "D77C3873-C88F-4431-BB87-F8223729DCFF"
    stale_uuid = "926E6D1C-60EF-4946-8D60-B9AAC3DD8959"
    phys_uuids = {t270_uuid, mi_uuid}

    for preset in presets:
        name = preset.get("name")
        if name == "休闲":
            for entry in preset.get("displays", []):
                du = entry.get("displayUUID", "")
                if du in phys_uuids:
                    entry["rotation"] = 90 if du == mi_uuid else 0
        elif name == "认真":
            preset["displays"] = [
                e for e in preset.get("displays", []) if e.get("displayUUID") != stale_uuid
            ]
            for entry in preset["displays"]:
                du = entry.get("displayUUID", "")
                if du in phys_uuids:
                    entry["rotation"] = 90 if du == mi_uuid else 0
            preset["shortcut"] = {
                "keyCode": 2,
                "carbonModifiers": CARBON_CTRL_OPT_CMD,
                "keyLabel": "D",
            }
        elif name == "station 远程":
            pass  # explicitly untouched
        elif name == "nexus 远程":
            preset.update({
                "headlessOnly": True,
                "icon": "laptopcomputer",
                "displays": [
                    {
                        "id": entry_id_for(preset, "nexus-vd"),
                        "displayUUID": v_uuid,
                        "width": 1920,
                        "height": 1200,
                        "isHiDPI": True,
                        "refreshRate": 60,
                        "arrangementX": 0,
                        "arrangementY": 0,
                        "connected": True,
                    },
                    {
                        "id": entry_id_for(preset, "nexus-t270"),
                        "displayUUID": t270_uuid,
                        "connected": False,
                    },
                    {
                        "id": entry_id_for(preset, "nexus-mi"),
                        "displayUUID": mi_uuid,
                        "connected": False,
                    },
                ],
                "shortcut": {
                    "keyCode": 45,
                    "carbonModifiers": CARBON_CTRL_OPT_CMD,
                    "keyLabel": "N",
                },
            })

    if dry_run:
        print(json.dumps({"virtualConfigs": virtual_configs, "presets": presets}, ensure_ascii=False, indent=2))
        return

    if os.path.exists(PRESETS_PATH):
        shutil.copy2(PRESETS_PATH, BACKUP_PATH)
    os.makedirs(os.path.dirname(PRESETS_PATH), exist_ok=True)
    with open(PRESETS_PATH, "w", encoding="utf-8") as f:
        json.dump(presets, f, ensure_ascii=False, indent=2)
    save_virtual_configs(virtual_configs)
    print("Initialized presets.json and VirtualDisplayConfigs. Backup at:", BACKUP_PATH)


if __name__ == "__main__":
    main()
