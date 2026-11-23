from datetime import datetime, timedelta, timezone

from gitbugactions.docker.client import (
    prune_unused_act_volumes,
    remove_container_and_volumes,
)


class _FakeVolume:
    def __init__(self, name: str, created_at: str = ""):
        self.name = name
        self.attrs = {"CreatedAt": created_at}
        self.removed = False

    def remove(self, force: bool = True):
        self.removed = True


class _FakeVolumes:
    def __init__(self, volumes):
        self._vols = {v.name: v for v in volumes}

    def list(self):
        return list(self._vols.values())

    def get(self, name: str):
        return self._vols[name]


class _FakeContainer:
    def __init__(self, name: str, mounts=None):
        self.name = name
        self.attrs = {"Mounts": mounts or []}
        self.stopped = False
        self.removed = False

    def reload(self):
        pass

    def stop(self, timeout: int = 1):
        self.stopped = True

    def remove(self, v: bool = True, force: bool = True):
        self.removed = True


class _FakeContainers:
    def __init__(self, containers):
        self._containers = list(containers)

    def list(self, all: bool = True, filters=None):
        return list(self._containers)


class _FakeClient:
    def __init__(self, containers, volumes):
        self.containers = _FakeContainers(containers)
        self.volumes = _FakeVolumes(volumes)


def test_remove_container_and_volumes_preserves_protected():
    c_name = "act-abc-test-123"
    vol_mounted = _FakeVolume("act-custom-mounted-env")
    vol_fallback = _FakeVolume(f"{c_name}-env")
    vol_toolcache = _FakeVolume("act-toolcache")
    vol_postgres = _FakeVolume("study-web-backend_postgres_data")

    container = _FakeContainer(
        name=c_name,
        mounts=[
            {"Type": "volume", "Name": "act-toolcache"},
            {"Type": "volume", "Name": "act-custom-mounted-env"},
            {"Type": "volume", "Name": "study-web-backend_postgres_data"},
            {"Type": "bind", "Name": "/var/tmp/repo"},
        ],
    )
    client = _FakeClient([container], [vol_mounted, vol_fallback, vol_toolcache, vol_postgres])

    removed = remove_container_and_volumes(client, container)

    assert container.stopped is True
    assert container.removed is True
    assert set(removed) == {"act-custom-mounted-env", f"{c_name}-env"}
    assert vol_mounted.removed is True
    assert vol_fallback.removed is True
    assert vol_toolcache.removed is False
    assert vol_postgres.removed is False


def test_prune_unused_act_volumes_age_in_use_and_protected():
    now = datetime.now(timezone.utc)
    old_ts = (now - timedelta(seconds=600)).isoformat().replace("+00:00", "Z")
    new_ts = (now - timedelta(seconds=30)).isoformat()

    in_use_vol = _FakeVolume("act-active-env", old_ts)
    stale_vol = _FakeVolume("act-stale-123-env", old_ts)
    fresh_vol = _FakeVolume("act-fresh-456-env", new_ts)
    toolcache_vol = _FakeVolume("act-toolcache", old_ts)
    postgres_vol = _FakeVolume("nhom-01_postgres_agentic_data", old_ts)

    active_container = _FakeContainer(
        name="act-active",
        mounts=[{"Type": "volume", "Name": "act-active-env"}],
    )
    client = _FakeClient(
        [active_container],
        [in_use_vol, stale_vol, fresh_vol, toolcache_vol, postgres_vol],
    )

    pruned = prune_unused_act_volumes(client, min_age_seconds=300)

    assert pruned == 1
    assert stale_vol.removed is True
    assert in_use_vol.removed is False
    assert fresh_vol.removed is False
    assert toolcache_vol.removed is False
    assert postgres_vol.removed is False
