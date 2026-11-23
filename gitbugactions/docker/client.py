import logging
import re
import threading
from datetime import datetime, timezone
from typing import List, Set

import docker

PROTECTED_ACT_VOLUMES: Set[str] = {"act-toolcache"}


def _is_ephemeral_act_volume(name: str) -> bool:
    """Return True if *name* is an ephemeral per-job `act-*` volume."""
    return bool(name) and name.startswith("act-") and name not in PROTECTED_ACT_VOLUMES


def _parse_volume_age_seconds(created_at: str) -> float | None:
    """Parse an RFC3339/ISO8601 CreatedAt timestamp and return its age in seconds."""
    if not created_at or not isinstance(created_at, str):
        return None
    normalized = created_at.strip()
    if normalized.endswith("Z"):
        normalized = normalized[:-1] + "+00:00"
    normalized = re.sub(r"(\.\d{6})\d+", r"\1", normalized)
    try:
        dt = datetime.fromisoformat(normalized)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return (datetime.now(timezone.utc) - dt).total_seconds()


def remove_container_and_volumes(client, container) -> List[str]:
    """Stop and remove a container along with any mounted ephemeral `act-*` named volumes."""
    volume_names: List[str] = []
    seen: Set[str] = set()

    try:
        container.reload()
    except Exception:
        pass

    attrs = getattr(container, "attrs", None) or {}
    for mount in attrs.get("Mounts") or []:
        if mount.get("Type") == "volume":
            vol_name = mount.get("Name", "")
            if _is_ephemeral_act_volume(vol_name) and vol_name not in seen:
                volume_names.append(vol_name)
                seen.add(vol_name)

    c_name = getattr(container, "name", "") or ""
    if _is_ephemeral_act_volume(c_name):
        for candidate in (c_name, f"{c_name}-env"):
            if candidate not in seen:
                volume_names.append(candidate)
                seen.add(candidate)

    try:
        container.stop(timeout=1)
    except Exception:
        pass
    try:
        container.remove(v=True, force=True)
    except Exception:
        pass

    removed: List[str] = []
    for vol_name in volume_names:
        try:
            client.volumes.get(vol_name).remove(force=True)
            removed.append(vol_name)
        except Exception:
            pass
    return removed


def prune_unused_act_volumes(client=None, min_age_seconds: int = 300) -> int:
    """Remove unused ephemeral `act-*` volumes, skipping protected and in-use volumes."""
    client = client or DockerClient.getInstance()
    in_use: Set[str] = set()
    try:
        for container in client.containers.list(all=True):
            attrs = getattr(container, "attrs", None) or {}
            for mount in attrs.get("Mounts") or []:
                if mount.get("Type") == "volume" and mount.get("Name"):
                    in_use.add(mount["Name"])
    except Exception as e:
        logging.warning(f"Skipping volume prune because container listing failed: {e}")
        return 0

    removed = 0
    for volume in client.volumes.list():
        vol_name = getattr(volume, "name", "") or ""
        if not _is_ephemeral_act_volume(vol_name) or vol_name in in_use:
            continue
        if min_age_seconds > 0:
            created_at = (getattr(volume, "attrs", None) or {}).get("CreatedAt", "")
            age = _parse_volume_age_seconds(created_at)
            if age is None or age < min_age_seconds:
                continue
        try:
            volume.remove(force=True)
            removed += 1
        except Exception as e:
            logging.debug(f"Could not remove volume {vol_name}: {e}")
    return removed


class DockerClient:
    __instance: docker.DockerClient = None
    __get_instance_lock: threading.Lock = threading.Lock()

    @staticmethod
    def getInstance():
        with DockerClient.__get_instance_lock:
            if DockerClient.__instance == None:
                DockerClient()
            return DockerClient.__instance

    def __init__(self):
        if DockerClient.__instance != None:
            raise Exception("This class is a singleton!")
        else:
            DockerClient.__instance = docker.from_env(timeout=1200)
