# servarr

The chart behind Sonarr, Radarr, Lidarr and Prowlarr — one implementation of the
shape all four had a copy of.

## Why

After normalising the app name, port, uid and image tag, sonarr's and lidarr's
`values.yaml` were **identical bar one NetworkPolicy**: ~150 lines of probe
tuning, NFS mount options, ingress wiring and auth policy, four times over. A fix
had to be made four times, and a fix made three times is indistinguishable from
one made four — the probe change that took two rounds to land on lidarr is
exactly that failure.

## Using it

An app chart is a dependency and an identity:

```yaml
# apps/sonarr/Chart.yaml
dependencies:
  - name: servarr
    version: 0.1.0
    repository: "https://Marck.github.io/helm-library"
```

```yaml
# apps/sonarr/values.yaml
servarr:
  app:
    name: sonarr      # names every resource, the NFS directory and the hostname
    uid: 24           # unique per app (NFS squash isolation)
    port: 8989
  image:
    repository: ghcr.io/linuxserver/sonarr
    tag: "4.0.19"
```

Everything else is derived: `sonarr-config-pv(c)`, `<nas.root>/container_configs/sonarr`,
`sonarr.<domain>`, `PUID`/`PGID`, the probe ports, the gatus
endpoint, and the `set-external-auth` init container. Anything derived can be
overridden — the app's own values are merged last and win, which is how Radarr
keeps its node-local `/config` and Prowlarr keeps its legacy volume names.

## Site facts: `global.cluster`

The chart holds no domain, NFS server, NAS path or timezone of its own. It reads
them from `global.cluster`, which the consuming repo sets once for every app (a
subchart sees only its own block plus `global`, so the parent's `.Values.cluster`
is out of reach):

```yaml
# the consuming repo's cluster values, merged into every app
global:
  cluster:
    domain: example.com     # hostname <app.name>.<domain>
    timezone: Etc/UTC       # TZ; Etc/UTC when unset
    nas:
      server: 192.0.2.20    # NFS server behind every volume
      root: /export         # app.configPath/mediaPath/downloadsPath hang off it
```

A render without `domain` or `nas.server` fails with a message naming the key,
rather than mounting a guessed server. `app.domain` and `app.nfsServer` still
override one app, and an absolute `app.*Path` is used as is.

`networkPolicies` and `podSecurity` stay at the TOP level of the app's
`values.yaml`: they are read by the namespace-security chart, which reads that
file directly and knows nothing about this one.

## What it renders

PV + PVC (config; the media tree unless `media.enabled: false`; the
completed-downloads tree when `downloads.enabled: true`), the Deployment, its
Service, the forward-auth'd Ingress, and a `helm test` pod.

## `downloads`

An app that IMPORTS needs a mount for the download client's completed tree, and
`downloads.enabled: true` gives it one. Off by default: Prowlarr has no library,
and Bazarr subtitles files that are already in the media tree.

```yaml
downloads:
  enabled: true      # sonarr, radarr, lidarr
  root: /downloads   # export root inside the container
  tree: automated    # shared tree; each app gets <tree>/<app.name>
```

The mount is scoped with `subPath: <tree>/<app.name>`, so sonarr renders

```yaml
- name: downloads
  mountPath: /downloads/automated/sonarr
  subPath: automated/sonarr
```

That path is not cosmetic. Each app's download client is configured with an
explicit Directory of `/downloads/automated/<app>`, the client reports **that
absolute path** back over its API, and the app resolves the string it is handed
rather than translating it. With no mount, Sonarr logged for every grab:

```
Remote download client Transmission places downloads in
/downloads/automated/sonarr but this directory does not appear to exist.
```

A Remote Path Mapping inside the app is not a substitute; it can only redirect
one path to another the app can already reach.

`subPath` rather than the whole export so a pod cannot see the other apps'
downloads, and so hand-added torrents in `<nas.root>/downloads/manual` stay outside
every app's mount. Read-write, because the import moves the file out.

This is a separate NFS export from the media tree, which has two consequences.
Imports copy rather than hardlink, and the mount carries the shared NAS group
(`supplementalGroups`) because the files were written by the download client's
uid, not the importer's.

The failure this prevents is quiet. The apps stay Available, the download client
stays healthy and the torrents complete, while the items sit at
completed / importPending and nothing reaches the library.

## `externalAuth`

The `set-external-auth` init container lives in THIS chart, not in `common`:
`common` holds shapes any chart can use — a Deployment, a CronJob, a chown — and
one application family's authentication policy is not one of them.

It seeds `config.xml` on first boot, rewrites or inserts `AuthenticationMethod`
on later ones, then **verifies** and exits non-zero if the file does not say
`External`. That last step is the point: an unverified pass starts the app with
no authentication behind a public Ingress. It refuses to run without a uid —
these charts carry theirs in `PUID`/`PGID`, which nothing here can read, and a
root-owned `config.xml` is one the app cannot rewrite.

It is appended **last**, after the app's own init containers, so a restore step
cannot put the old authentication mode back.

## Container capabilities

The linuxserver images start as root to apply `PUID`/`PGID`, so the app container
drops `ALL` and adds back only what that root phase uses. The app itself runs with
none. Every row is what broke, on all four apps, when that one was removed
(sonarr 4.0.20, radarr 7.1.2, lidarr 3.1.6, prowlarr 3.2.1):

| Added | Without it |
|---|---|
| `CHOWN` | cannot take over a `/config` owned by another uid; the app never answers |
| `SETUID`, `SETGID` | cannot switch to `PUID`/`PGID`; the app never starts |
| `KILL` | SIGTERM never reaches the app; every stop waits 30s and ends in SIGKILL |

A new image release can change the answer, and no render shows it: run the image.
The method is in helm-charts, `apps/README.md`, "Images that start as root". An app
that needs another list sets `servarr.securityContext.capabilities.add` in its own
values; that replaces the list, so name all of them.

## The decisions it carries

| | |
|---|---|
| Probe `/`, never `/ping` | `/ping` queries SQLite; on NFS that blocks past the probe timeout while `/` is served from memory. Measured: `ping=FAIL 10002ms` beside `root=ok 3ms`, 4444 failed readiness events on sonarr in 5.5 days vs zero on the apps probing `/` |
| Liveness is slack (10 min) | Restarting a pod stuck in NFS I/O makes it worse — the SIGTERM is never handled and s6 starts a second copy that fights the first for the same DB |
| `nolock` on the config mount | Keeps SQLite locking in the client kernel instead of over NLM. Safe only because the volume is RWO + Recreate — never copy it to the RWM media volume |
| `Recreate` | One writer at a time on the config volume |
| External auth | The UI is behind authentik's forward-auth at the edge; the app trusts the proxy. The `/api` routes are unaffected — they authenticate on `X-Api-Key`, which is what the integrations use |

