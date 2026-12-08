# One-shot import of a stopped host collector's stores into Mission Control's state
# volume (kubernetes/services/ai/mission-control.nix, settings.collector.stateImport).
#
# Waits for the operator's `kubectl cp` into STAGING, ending with an empty READY file;
# checks each store against SHA256SUMS and with PRAGMA integrity_check; copies it into
# STATE byte for byte; checks the copy the same way; logs one JSON line per store. Any
# store already in STATE is moved aside under PREVIOUS first, never deleted.
import hashlib
import json
import os
import shutil
import sqlite3
import sys
import time

STAGING = "/staging"
STATE = "/var/lib/xmsg/collector"
PREVIOUS = "/var/lib/xmsg/pre-import-%d" % int(time.time())
STORES = ("authority.sqlite", "collector.sqlite")
WAIT_SECS = int(os.environ.get("WAIT_SECS", "3600"))


def log(**fields):
    print(json.dumps(fields, sort_keys=True), flush=True)


def fail(reason, **fields):
    log(result="refused", reason=reason, **fields)
    sys.exit(1)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def integrity(path):
    # Read-only and immutable: the check never writes a journal next to the file.
    db = sqlite3.connect("file:%s?mode=ro&immutable=1" % path, uri=True)
    try:
        return [row[0] for row in db.execute("PRAGMA integrity_check")]
    finally:
        db.close()


def main():
    os.umask(0o077)
    deadline = time.monotonic() + WAIT_SECS
    log(result="waiting", staging=STAGING, wait_secs=WAIT_SECS)
    while not os.path.exists(os.path.join(STAGING, "READY")):
        if time.monotonic() > deadline:
            fail("no READY in staging before the deadline")
        time.sleep(5)

    sums = {}
    with open(os.path.join(STAGING, "SHA256SUMS")) as f:
        for line in f:
            if line.strip():
                digest, name = line.split()
                sums[name.lstrip("*")] = digest
    for store in STORES:
        source = os.path.join(STAGING, store)
        if store not in sums or not os.path.isfile(source):
            fail("store missing from staging or SHA256SUMS", store=store)
        if os.path.exists(source + "-journal") or os.path.exists(source + "-wal"):
            fail("hot journal beside the export: stop the collector and export again", store=store)
        got = sha256(source)
        if got != sums[store]:
            fail("transfer checksum mismatch", store=store, expected=sums[store], got=got)
        check = integrity(source)
        if check != ["ok"]:
            fail("source integrity_check failed", store=store, integrity_check=check[:20])
        log(result="source ok", store=store, sha256=got, bytes=os.path.getsize(source), integrity_check="ok")

    os.makedirs(STATE, exist_ok=True)
    os.chmod(STATE, 0o700)
    for entry in sorted(os.listdir(STATE)):
        if entry.split("-")[0] in STORES or entry in ("authority.lock", "admin.sock"):
            os.makedirs(PREVIOUS, mode=0o700, exist_ok=True)
            shutil.move(os.path.join(STATE, entry), os.path.join(PREVIOUS, entry))
            log(result="moved aside", entry=entry, to=PREVIOUS)

    for store in STORES:
        source = os.path.join(STAGING, store)
        target = os.path.join(STATE, store)
        partial = target + ".import"
        shutil.copyfile(source, partial)
        os.chmod(partial, 0o600)
        with open(partial, "rb") as f:
            os.fsync(f.fileno())
        os.rename(partial, target)
        source_sha, copy_sha = sha256(source), sha256(target)
        check = integrity(target)
        if copy_sha != source_sha or check != ["ok"]:
            fail("copy check failed", store=store, source_sha256=source_sha, copy_sha256=copy_sha, integrity_check=check[:20])
        log(result="copied", store=store, source_sha256=source_sha, copy_sha256=copy_sha, integrity_check="ok")

    log(result="done", state=STATE)


if __name__ == "__main__":
    main()
