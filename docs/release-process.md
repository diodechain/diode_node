# Release & Rolling Deployment Process

This document covers tagging, building, publishing, and rolling out a `diode_node` release across Snapcraft, the Docker release tarball, and the 6 prenet seed relays.

---

## 1. Prerequisites

Verify local tooling and auth before starting:

```bash
git status -sb          # Ensure main is up to date with origin/main
snapcraft whoami        # Must be logged in with push access to diode-node
docker info >/dev/null  # Docker daemon running
(cd deployment && fab --list)
```

Confirm passwordless SSH access to all 6 seed hosts:
- `eu1.prenet.diode.io` (serves `prenet.diode.io` — restart **last**)
- `eu2.prenet.diode.io`
- `us1.prenet.diode.io`
- `us2.prenet.diode.io`
- `as1.prenet.diode.io`
- `as2.prenet.diode.io`

---

## 2. Version Derivation & Git Tagging

`diode_node` derives its version strictly from Git tags — no hardcoded version string exists in `mix.exs` or `snap/snapcraft.yaml`:

- `mix.exs` runs `git describe --tags` (falling back to `DIODE_VERSION_DESCRIPTION` when `.git` is unavailable inside Docker/worktrees).
- `snap/snapcraft.yaml` runs `git describe --tags --always` and calls `craftctl set version="$ver"`.
- `scripts/docker_build.sh` resolves `git describe --tags` on the host and passes `--build-arg DIODE_VERSION_DESCRIPTION=...` into `scripts/Dockerfile`.

Tag and push on `main` (replace `vX.Y.Z` with the release version, e.g. `v2.4.20`):

```bash
git checkout main
git pull --ff-only origin main
git tag vX.Y.Z
git push origin vX.Y.Z
git describe --tags   # Must print vX.Y.Z exactly
```

---

## 3. Build & Upload Snapcraft Snap

> **Important:** Run the Snapcraft build and `scripts/docker_build.sh` **sequentially**, never in parallel, to avoid interfering with shared build workspace state.

```bash
snapcraft clean diode-node
snapcraft pack
ls -lh diode-node_vX.Y.Z_amd64.snap
```

### Upload only (unreleased amd64 revision)

```bash
snapcraft upload diode-node_vX.Y.Z_amd64.snap
snapcraft revisions diode-node | head -n 6
```

### Promoting to a channel

Local `snapcraft pack` builds `amd64` only. When releasing to `latest/edge`, `latest/beta`, `latest/candidate`, or `latest/stable`, either:
- pass `--release=<channel>` to `snapcraft upload` (for `amd64` only), or
- trigger/wait for multi-arch Snap Store builds (`amd64`, `arm64`, `ppc64el`, `s390x`, `riscv64`) and release revisions across architectures via `snapcraft release diode-node <rev> <channel>` / the Snapcraft dashboard.

Check live channel state anytime with:

```bash
snapcraft status diode-node
```

---

## 4. Build Docker Release Tarball

`scripts/docker_build.sh` builds `diode_node` inside Ubuntu 18.04 (for glibc compatibility across seed hosts) and extracts `_build/prod/diode_node.tar.gz`:

```bash
./scripts/docker_build.sh
ls -lh _build/prod/diode_node.tar.gz
sha1sum _build/prod/diode_node.tar.gz
tar tzf _build/prod/diode_node.tar.gz | grep -m1 'releases/X.Y.Z/'
```

---

## 5. Seed Install & Rolling Release

Install the tarball on all 6 seeds using Fabric (`deployment/fabfile.py`):

```bash
cd deployment
fab install
```

`fab install` compares `sha1sum` before uploading, extracts to `/opt/diode_node`, and passes `--exclude=releases/COOKIE` so the live node's Erlang distribution cookie is preserved.

> **Note:** `deployment/update_all.sh` currently omits `eu2` from its loop (`eu1 us1 us2 as1 as2`). Run rolling restarts explicitly across all 6 seeds so `eu2` is never skipped.

Restart **one seed at a time**, keeping `eu1` last (since `prenet.diode.io` points to `eu1`):

1. `eu2`
2. `us2`
3. `as2`
4. `us1`
5. `as1`
6. `eu1`

For each `<seed>`:

```bash
cd deployment
fab stop --host=root@<seed>.prenet.diode.io
```

The supervisor automatically restarts `/opt/diode_node/bin/diode_node` within a few seconds. **Wait for `<seed>` to pass all verification checks below before stopping the next seed.**

---

## 6. Post-Release Verification Checklist

For each restarted seed (`<seed>`):

```bash
# 1. Confirm live BEAM version & uptime
fab version --host=root@<seed>.prenet.diode.io

# 2. Confirm JSON-RPC web3_clientVersion
curl -sS -X POST "https://<seed>.prenet.diode.io:8443/" \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"web3_clientVersion","params":[]}'

# 3. Confirm Base (8453) traffic RPC returns HTTP 200
curl -sS -o /dev/null -w "HTTP %{http_code}\n" \
  -X POST "https://<seed>.prenet.diode.io:8443/" \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"dio_traffic","params":[8453]}'

# 4. Confirm dio_network returns live peers
curl -sS -X POST "https://<seed>.prenet.diode.io:8443/" \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"dio_network","params":[]}' \
  | python3 -c 'import sys,json; r=json.load(sys.stdin)["result"]; print("nodes:", len(r), "connected:", sum(1 for x in r if x.get("connected")))'
```

Also verify after the rollout:
- `snapcraft revisions diode-node | head -n 6` shows the uploaded `vX.Y.Z` revision.
- `https://prenet.diode.io:8443/` reports `"Diode Relay Node vX.Y.Z"`.
- After the 1-minute startup `Cron` `"Ticket GC"` run, `dio_network` contains no stale disconnected `Server` objects (signed `time` older than 2 days).
