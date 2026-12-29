#!/usr/bin/env python3
"""Migrate chasezcz's Crisp fork scenes to plain remembered scenes.

- Presets use only Connection (`connected: true/false` per display), Resolution and
  Arrangement to remember each scene. There is no Laptop/headless-only flag and no
  preset keyboard shortcut; automation uses Shortcuts or crispctl when wanted.
- AirPlay (Screen Mirroring) entries are removed from presets: macOS owns AirPlay
  sessions and Crisp never changes them.
- Virtual display configs (`nexus  screen`, `station 4k`) are kept with their sizes.
"""
import argparse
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
KNOWN_AIRPLAY_KEY = "crisp.KnownAirPlayDisplayUUIDs"
DISCONNECTED_KEY = "crisp.PhysicalDisconnectedUUIDs"
VIRTUAL_ONLY_KEY = "crisp.VirtualOnlySessionUUIDs"

# AirPlay UUIDs already observed on this Mac (vendor 0x6161706c / model 0x61697270, e.g. "xiaomi-nexus"),
# used to scrub existing presets before Crisp's next launch (AirPlay may be offline then).
SEED_KNOWN_AIRPLAY_UUIDS = {
    "133DBF7C-C119-43A4-B6F0-3632F79E8D58",
}


def canonical_uuid(value: str) -> str:
    value = (value or "").strip().upper()
    if value.startswith("0000EEEE-"):
        return value[:28] + "00000000"
    return value


def defaults_export() -> dict:
    raw = subprocess.check_output(["defaults", "export", "com.crisp.app", "-"])
    return plistlib.loads(raw)


def defaults_write_data(key: str, obj) -> None:
    encoded = json.dumps(obj, ensure_ascii=False).encode("utf-8")
    subprocess.run(["defaults", "write", "com.crisp.app", key, "-data", encoded.hex()], check=True)


def defaults_write_string_array(key: str, values: list[str]) -> None:
    subprocess.run(["defaults", "write", "com.crisp.app", key, "-array"] + list(values), check=True)


def entry_id_for(preset: dict, seed: str) -> str:
    return str(uuid.uuid5(uuid.NAMESPACE_OID, f"{preset.get('id', seed)}:{seed}")).upper()


def make_virtual_entry(preset: dict, seed: str, v_uuid: str, w: int, h: int, rate: int) -> dict:
    return {
        "id": entry_id_for(preset, seed),
        "displayUUID": v_uuid,
        "width": w,
        "height": h,
        "isHiDPI": True,
        "refreshRate": rate,
        "arrangementX": 0,
        "arrangementY": 0,
        "connected": True,
    }


def make_off_entry(preset: dict, seed: str, uuid_str: str) -> dict:
    return {
        "id": entry_id_for(preset, seed),
        "displayUUID": uuid_str,
        "connected": False,
    }


def migrate_presets(presets: list[dict], known_airplay: set[str]) -> list[dict]:
    excluded = {canonical_uuid(u) for u in known_airplay}

    def clean(entries: list[dict]) -> list[dict]:
        out = []
        for e in entries:
            du = canonical_uuid(e.get("displayUUID", ""))
            if du in excluded:
                continue
            e = dict(e)
            src = e.get("mirrorSourceUUID")
            if src and canonical_uuid(src) in excluded:
                e["mirrorSourceUUID"] = None
            e.pop("shortcut", None)
            out.append(e)
        return out

    t270_uuid = "E9119D8A-D9CB-4B27-AD90-D84ACEEC5243"
    mi_uuid = "D77C3873-C88F-4431-BB87-F8223729DCFF"
    stale_uuids = {"926E6D1C-60EF-4946-8D60-B9AAC3DD8959"}

    # Crisp virtual identity UUIDs:
    # nexus  screen config FC2FD875-532F-473B-... -> 0000EEEE-FC2F-D875-532F-473B00000000
    # station 4k    config 4F5D1FC9-F211-4449-... -> 0000EEEE-4F5D-1FC9-F211-444900000000
    nexus_v_uuid = "0000EEEE-FC2F-D875-532F-473B00000000"
    station_v_uuid = "0000EEEE-4F5D-1FC9-F211-444900000000"

    result = []
    for preset in presets:
        p = dict(preset)
        p.pop("headlessOnly", None)
        p.pop("shortcut", None)
        name = p.get("name")
        entries = clean(p.get("displays", []))
        entries = [e for e in entries if e.get("displayUUID") not in stale_uuids]

        if name == "station 远程":
            entries = [
                make_virtual_entry(p, "station-vd", station_v_uuid, 2560, 1440, 144),
                make_off_entry(p, "station-nexus-vd", nexus_v_uuid),
                make_off_entry(p, "station-t270", t270_uuid),
                make_off_entry(p, "station-mi", mi_uuid),
            ]
            p["icon"] = "display"
        elif name == "nexus 远程":
            entries = [
                make_virtual_entry(p, "nexus-vd", nexus_v_uuid, 1920, 1200, 60),
                make_off_entry(p, "nexus-station-vd", station_v_uuid),
                make_off_entry(p, "nexus-t270", t270_uuid),
                make_off_entry(p, "nexus-mi", mi_uuid),
            ]
            p["icon"] = "display"
        else:
            entries = [
                e for e in entries
                if not (e.get("connected") is False and e.get("width") is None
                        and not e.get("displayUUID", "").startswith("0000EEEE-")
                        and e.get("displayUUID") not in (t270_uuid, mi_uuid))
            ]
        p["displays"] = entries
        result.append(p)
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    if not args.dry_run and subprocess.run(["pgrep", "-x", "Crisp"], capture_output=True).returncode == 0:
        print("Error: Crisp is running. Quit Crisp first.", file=sys.stderr)
        sys.exit(2)

    pl = defaults_export()
    raw_virtual = pl.get(VIRTUAL_CONFIG_KEY)
    virtual_configs = json.loads(bytes(raw_virtual)) if raw_virtual else []
    for config in virtual_configs:
        if config.get("id") == "FC2FD875-532F-473B-9567-266116C35CA8":
            config.update({"width": 1920, "height": 1200, "refreshRate": 60, "hiDPI": True,
                           "startsHiDPI": True, "autoCreate": False})
        elif config.get("id") == "4F5D1FC9-F211-4449-904C-B95823F63BA7":
            config.update({"width": 2560, "height": 1440, "refreshRate": 144, "hiDPI": True,
                           "startsHiDPI": True, "autoCreate": False})

    known_airplay = {str(x) for x in pl.get(KNOWN_AIRPLAY_KEY, [])} | SEED_KNOWN_AIRPLAY_UUIDS
    presets = json.load(open(PRESETS_PATH, encoding="utf-8")) if os.path.exists(PRESETS_PATH) else []
    migrated = migrate_presets(presets, known_airplay)

    raw_disc = pl.get(DISCONNECTED_KEY)
    disc = json.loads(bytes(raw_disc)) if isinstance(raw_disc, bytes) else (raw_disc if isinstance(raw_disc, list) else [])
    clean_disc = [
        d for d in disc
        if str(d.get("uuid", "")).upper() not in {u.upper() for u in known_airplay}
        and "隔空播放" not in d.get("name", "")
        and "(airplay)" not in d.get("name", "").lower()
        and d.get("isBuiltin") is not None
    ]
    if args.dry_run:
        print(json.dumps({"knownAirPlay": sorted(known_airplay), "presets": migrated, "disconnected": clean_disc},
                         ensure_ascii=False, indent=2))
        return

    if os.path.exists(PRESETS_PATH):
        shutil.copy2(PRESETS_PATH, BACKUP_PATH)
    os.makedirs(os.path.dirname(PRESETS_PATH), exist_ok=True)
    with open(PRESETS_PATH, "w", encoding="utf-8") as f:
        json.dump(migrated, f, ensure_ascii=False, indent=2)

    defaults_write_data(VIRTUAL_CONFIG_KEY, virtual_configs)
    defaults_write_data(DISCONNECTED_KEY, clean_disc)
    defaults_write_string_array(KNOWN_AIRPLAY_KEY, sorted(known_airplay))
    subprocess.run(["defaults", "delete", "com.crisp.app", VIRTUAL_ONLY_KEY], check=False)

    # Drop AirPlay UUIDs from DDC input-source records so stale entries never masquerade as monitors.
    for input_key in ("crisp.InputMacSource", "crisp.InputSourcesListed", "crisp.InputMarkedByUser"):
        val = pl.get(input_key)
        excluded_upper = {u.upper() for u in known_airplay}
        if isinstance(val, dict):
            cleaned = {k: v for k, v in val.items() if k.upper() not in excluded_upper}
            subprocess.run(["defaults", "delete", "com.crisp.app", input_key], check=False)
            if cleaned:
                if all(isinstance(v, int) for v in cleaned.values()):
                    args = ["defaults", "write", "com.crisp.app", input_key, "-dict"]
                    for k, v in cleaned.items():
                        args.extend([k, "-int", str(v)])
                    subprocess.run(args, check=False)
                else:
                    defaults_write_data(input_key, cleaned)
        elif isinstance(val, list):
            cleaned = [x for x in val if str(x).upper() not in excluded_upper]
            subprocess.run(["defaults", "delete", "com.crisp.app", input_key], check=False)
            if cleaned:
                defaults_write_string_array(input_key, cleaned)
    print("Migrated presets.json, removed AirPlay & legacy headless/shortcut fields, cleaned disconnect records.")


if __name__ == "__main__":
    main()
