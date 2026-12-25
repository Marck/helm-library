#!/bin/sh
# The servarr chart's own tests. The properties that matter are the ones a
# passing `helm template` cannot show:
#
#   * the External-auth edit must VERIFY what it wrote — an unverified pass
#     starts a Servarr app with NO authentication behind a public Ingress;
#   * it must run LAST, after a restore/seed step, or a restored config.xml puts
#     the old authentication mode back;
#   * it must refuse rather than write a root-owned config.xml the app cannot
#     rewrite (these charts carry their uid in PUID/PGID, which nothing can read);
#   * one `app:` block must be enough — the whole point of the chart is that a
#     Servarr app is a name, a uid and a port;
#   * an app that imports must MOUNT what it imports from, at EXACTLY the path
#     its download client is configured with, and it must carry the shared NAS
#     group so it can read files it did not write. Sonarr, Radarr and Lidarr had
#     neither: every grab completed and then stopped at importPending with
#     "Remote download client Transmission places downloads in
#     /downloads/automated/sonarr but this directory does not appear to exist",
#     while all three apps reported Available;
#   * the mount must be subPath-scoped to the app's own directory, so one app
#     cannot see another's downloads or the hand-added /manual tree.
#   * the app container must keep exactly the capabilities a run proved it needs.
#     Too many is silent; too few renders fine and then never starts, or (KILL)
#     only shows as a 30s stop that ends in SIGKILL.
set -eu

DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
CHART="$DIR/../charts/servarr"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

helm dependency update "$CHART" >/dev/null 2>&1
helm template sonarr "$CHART" -f "$CHART/ci/example-values.yaml" > "$WORK/render.yaml"
helm template sonarr "$CHART" -f "$CHART/ci/example-values.yaml" \
  --set downloads.enabled=true > "$WORK/render-downloads.yaml"

fails=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

if out="$(helm template x "$CHART" --set app.name=x --set app.port=1 2>&1)"; then
  bad "an app with no uid is refused (render succeeded)"
elif echo "$out" | grep -q "app.uid is required"; then
  ok "an app with no uid is refused"
else
  bad "an app with no uid is refused (wrong message)"
fi

if out="$(helm template x "$CHART" -f "$CHART/ci/example-values.yaml" \
            --set externalAuth.uid=null --set podSecurityContext=null 2>&1)"; then
  echo "$out" | grep -q "set-external-auth" \
    && bad "auth with no uid anywhere is refused (rendered anyway)" \
    || ok "auth with no uid anywhere is refused"
else
  echo "$out" | grep -q "no uid" && ok "auth with no uid anywhere is refused" \
    || bad "auth with no uid anywhere is refused (wrong message)"
fi

if out="$(helm template x "$CHART" -f "$CHART/ci/example-values.yaml" \
            --set downloads.enabled=true --set app.downloadsPath=null 2>&1)"; then
  bad "downloads with no path is refused (render succeeded)"
elif echo "$out" | grep -q "downloadsPath is required"; then
  ok "downloads with no path is refused"
else
  bad "downloads with no path is refused (wrong message)"
fi

# Site facts have no default in this chart: a render that is missing one must
# fail naming the key, never fall back to some baked-in server or domain.
for key in domain nas.server; do
  if out="$(helm template x "$CHART" -f "$CHART/ci/example-values.yaml" \
              --set "global.cluster.$key=null" 2>&1)"; then
    bad "a render without global.cluster.$key is refused (render succeeded)"
  elif echo "$out" | grep -q "global.cluster.$key is required"; then
    ok "a render without global.cluster.$key is refused"
  else
    bad "a render without global.cluster.$key is refused (wrong message)"
  fi
done

if out="$(helm template x "$CHART" -f "$CHART/ci/example-values.yaml" \
            --set global.cluster.nas.root=null 2>&1)"; then
  bad "a relative NAS path without global.cluster.nas.root is refused (render succeeded)"
elif echo "$out" | grep -q "global.cluster.nas.root is required"; then
  ok "a relative NAS path without global.cluster.nas.root is refused"
else
  bad "a relative NAS path without global.cluster.nas.root is refused (wrong message)"
fi

# Per-app overrides still win over the site facts, and an absolute path is used
# as is (no nas.root needed for it).
helm template sonarr "$CHART" -f "$CHART/ci/example-values.yaml" \
  --set app.domain=override.test --set app.nfsServer=198.51.100.7 \
  --set app.configPath=/abs/cfg --set env.TZ=Europe/Paris \
  --set 'securityContext.capabilities.add={CHOWN}' > "$WORK/render-override.yaml"

uv run --quiet --with pyyaml python3 - "$WORK/render.yaml" "$WORK/render-downloads.yaml" "$CHART/values.yaml" "$CHART/ci/example-values.yaml" "$WORK/render-override.yaml" <<'PY'
import sys, yaml

docs = {(d["kind"], d["metadata"]["name"]): d
        for d in yaml.safe_load_all(open(sys.argv[1])) if d}
fails = []
# The site facts the render was given, so the assertions below are relationships
# to the input rather than constants copied into the test.
site = yaml.safe_load(open(sys.argv[4]))["global"]["cluster"]
domain, nas_server, nas_root = site["domain"], site["nas"]["server"], site["nas"]["root"]

def check(cond, msg):
    print(("ok   " if cond else "FAIL ") + msg)
    if not cond:
        fails.append(msg)

pod = docs[("Deployment", "sonarr-app")]["spec"]["template"]["spec"]
auth = [c for c in pod["initContainers"] if c["name"] == "set-external-auth"][0]
script = auth["command"][-1]

check(pod["initContainers"][-1]["name"] == "set-external-auth",
      "the auth edit runs LAST, so a restore step cannot undo it")
check("AuthenticationMethod>External" in script, "it sets AuthenticationMethod=External")
check("""grep -q '<AuthenticationMethod>External</AuthenticationMethod>' "$CFG\"""" in script,
      "it VERIFIES the result, so a failed edit cannot start an unauthenticated app")
check(script.splitlines()[0].strip() == "set -eu",
      "it runs under set -eu, so the verify aborts the container")
check(auth["securityContext"]["runAsUser"] == 24
      and auth["securityContext"]["runAsNonRoot"] is True,
      "it writes config.xml as the app's own uid, not root")
check(auth["securityContext"]["readOnlyRootFilesystem"] is True,
      "read-only root filesystem")
check([m["mountPath"] for m in auth["volumeMounts"]] == ["/config"],
      "it mounts the config volume it edits")

# ── Capabilities: the root phase keeps what it uses, nothing else has any ───
caps = pod["containers"][0]["securityContext"]["capabilities"]
check(caps["drop"] == ["ALL"], "the app container drops every capability")
check(sorted(caps["add"]) == ["CHOWN", "KILL", "SETGID", "SETUID"],
      "it adds back only the four its root phase was proven to need")
check(pod["containers"][0]["securityContext"]["allowPrivilegeEscalation"] is False,
      "allowPrivilegeEscalation stays false next to the capabilities")
check(auth["securityContext"]["capabilities"] == {"drop": ["ALL"]},
      "the auth init container inherits none of them")

# One `app:` block is enough: everything else is derived.
names = {k[1] for k in docs}
for want in ("sonarr-config-pv", "sonarr-config-pvc", "sonarr-media-pv",
             "sonarr-app", "sonarr-ingress", "sonarr-test-connection"):
    check(want in names, f"derived resource {want}")
ing = docs[("Ingress", "sonarr-ingress")]
check(ing["spec"]["rules"][0]["host"] == f"sonarr.{domain}", "the hostname is <app.name>.<global.cluster.domain>")
# No per-app TLS Secret is derived any more. The cluster serves one wildcard
# certificate through Traefik's default TLSStore, so "<name>-tls" named a Secret
# nobody creates and Traefik logged an ERROR for every Servarr ingress on each
# config reload. The tls block must still exist WITH its hosts, or the router
# loses TLS altogether, which is the part worth asserting.
check("secretName" not in ing["spec"]["tls"][0], "no phantom TLS secret is derived")
check(bool(ing["spec"]["tls"][0].get("hosts")), "the tls block keeps its hosts")
check("forward-auth" in ing["metadata"]["annotations"]["traefik.ingress.kubernetes.io/router.middlewares"],
      "the UI is behind forward-auth by default")
pv = docs[("PersistentVolume", "sonarr-config-pv")]
check(pv["spec"]["nfs"]["path"] == f"{nas_root}/container_configs/sonarr", "the NFS path hangs off global.cluster.nas.root")
check(pv["spec"]["nfs"]["server"] == nas_server, "the NFS server is global.cluster.nas.server")
check(pv["spec"]["mountOptions"] == ["nolock"], "the config mount keeps nolock")
env = {e["name"]: e["value"] for e in docs[("Deployment", "sonarr-app")]["spec"]["template"]["spec"]["containers"][0]["env"]}
check(env["PUID"] == "24" and env["PGID"] == "100", "PUID/PGID are derived from app.uid")
check(env.get("TZ") == site["timezone"], "TZ is global.cluster.timezone")
probe = docs[("Deployment", "sonarr-app")]["spec"]["template"]["spec"]["containers"][0]["livenessProbe"]
check(probe["httpGet"]["path"] == "/", "probes hit /, never /ping (it queries SQLite)")

# ── The downloads mount, the part that was missing ──────────────────────────
# Default OFF, so nothing an existing app chart renders changes until it opts in.
check(("PersistentVolume", "sonarr-downloads-pv") not in docs,
      "downloads is off by default, so an app that does not import is unchanged")
check(not [m for m in
      docs[("Deployment", "sonarr-app")]["spec"]["template"]["spec"]["containers"][0]["volumeMounts"]
      if m["mountPath"].startswith("/downloads")],
      "no downloads mount unless asked for")

dl = {(d["kind"], d["metadata"]["name"]): d
      for d in yaml.safe_load_all(open(sys.argv[2])) if d}
dlpod = dl[("Deployment", "sonarr-app")]["spec"]["template"]["spec"]
dlmounts = [m for m in dlpod["containers"][0]["volumeMounts"] if m["name"] == "downloads"]
check(len(dlmounts) == 1, "downloads.enabled adds exactly one downloads mount")
m = dlmounts[0] if dlmounts else {}

# The path is the whole point: the app resolves the absolute path its download
# client reports, so a mountPath that is not the configured Directory silently
# leaves every grab at importPending. Asserted as a relationship against the
# chart's own values, not against a constant copied into the test.
vals = yaml.safe_load(open(sys.argv[3]))
root, tree = vals["downloads"]["root"], vals["downloads"]["tree"]
check(m.get("subPath") == f"{tree}/sonarr",
      "the mount is subPath-scoped to the app's own directory, so it sees no other app's downloads")
check(m.get("mountPath") == f"{root}/{m.get('subPath')}",
      "mountPath is root + subPath, so it equals the Directory configured in the download client")
check(not m.get("subPath", "/").startswith("/"),
      "the subPath is relative, which is the only form the kubelet accepts")
check(m.get("readOnly") is not True,
      "the downloads mount is read-write: the import moves the file out")

pv = dl[("PersistentVolume", "sonarr-downloads-pv")]
check(pv["spec"]["nfs"]["path"] == f"{nas_root}/{vals['app']['downloadsPath']}",
      "the downloads NFS path is app.downloadsPath under global.cluster.nas.root")
# The export root plus the subPath must be the real directory on the NAS, or the
# kubelet silently creates an empty one and the import still finds nothing.
check(f"{pv['spec']['nfs']['path']}/{m.get('subPath')}" == f"{nas_root}/{vals['app']['downloadsPath']}/{tree}/sonarr",
      "export + subPath is the directory that exists on the NAS")
check(pv["spec"]["accessModes"] == ["ReadWriteMany"],
      "the downloads tree is RWM: the client writes while the importer reads")
check(pv["spec"]["nfs"]["path"] != dl[("PersistentVolume", "sonarr-media-pv")]["spec"]["nfs"]["path"],
      "downloads and media are separate exports, so one mount cannot serve both")
check(("PersistentVolumeClaim", "sonarr-downloads-pvc") in dl,
      "the downloads PVC is derived")
# A PV and PVC that disagree on capacity never bind, and the symptom is a Pending
# pod rather than anything naming the size.
dlpvc = dl[("PersistentVolumeClaim", "sonarr-downloads-pvc")]
check(pv["spec"]["capacity"]["storage"]
      == dlpvc["spec"]["resources"]["requests"]["storage"]
      == vals["downloads"]["size"],
      "the downloads PV and PVC agree on the size from values.yaml, so the claim can bind")
# Group-owned by the NAS group and written by the download client's uid, so the
# importer reads them only through supplementalGroups.
check(dlpod["securityContext"].get("supplementalGroups") == [100],
      "an importer carries the shared NAS group, so it can read what it did not write")

# ── Per-app overrides beat the site facts ───────────────────────────────────
ov = {(d["kind"], d["metadata"]["name"]): d
      for d in yaml.safe_load_all(open(sys.argv[5])) if d}
check(ov[("Ingress", "sonarr-ingress")]["spec"]["rules"][0]["host"] == "sonarr.override.test",
      "app.domain overrides global.cluster.domain")
ovpv = ov[("PersistentVolume", "sonarr-config-pv")]["spec"]["nfs"]
check(ovpv["server"] == "198.51.100.7", "app.nfsServer overrides global.cluster.nas.server")
check(ovpv["path"] == "/abs/cfg/sonarr", "an absolute app.configPath is used as is")
ovenv = {e["name"]: e["value"] for e in ov[("Deployment", "sonarr-app")]["spec"]["template"]["spec"]["containers"][0]["env"]}
check(ovenv.get("TZ") == "Europe/Paris", "an app's own env.TZ beats global.cluster.timezone")
ovcaps = ov[("Deployment", "sonarr-app")]["spec"]["template"]["spec"]["containers"][0]["securityContext"]["capabilities"]
check(ovcaps == {"drop": ["ALL"], "add": ["CHOWN"]},
      "an app's own capabilities.add replaces the list, and ALL stays dropped")

sys.exit(1 if fails else 0)
PY
rc=$?

[ "$rc" -eq 0 ] && [ "$fails" -eq 0 ] || { echo "FAILED"; exit 1; }
echo "PASS: servarr derives an app from its name/uid/port, and its auth edit verifies, runs last, and refuses without a uid"
