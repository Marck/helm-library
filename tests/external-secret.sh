#!/bin/sh
# An external secret renders completely, and restarts the pods that read it.
#
# Its value is not in git, so a checksum cannot notice a change: the pods carry
# the names of the Secrets for Reloader instead. A name that is missing there is
# invisible, the app just keeps serving the old password.
set -eu

DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
CHART="$DIR/common-test-chart"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"$DIR/vendor-common.sh" "$CHART"

cat > "$WORK/values.yaml" <<'YAML'
externalSecrets:
  - name: everything
    enabled: true
    path: logins/test/everything
  - name: chosen
    enabled: true
    path: apps/test/chosen
    keys: {DB_PASSWORD: password}
    refreshInterval: 5m
    store: {kind: SecretStore, name: other}
    type: kubernetes.io/basic-auth
    template:
      labels: {example.com/select: "yes", app.kubernetes.io/managed-by: nobody}
      annotations: {example.com/note: hello}
      data: {url: "db://{{ .username }}@host"}
    reloadControllers: [sealed-app]
  - name: elsewhere
    enabled: true
    namespace: second
    path: apps/second/elsewhere
    reload: false
  - name: switched-off
    path: apps/test/off
YAML

render() { helm template test "$CHART" -n first -f "$CHART/values.yaml" "$@"; }
render -f "$WORK/values.yaml" > "$WORK/on.yaml"
render > "$WORK/none.yaml"
render -f "$WORK/values.yaml" --set externalSecretsAccount.create=false > "$WORK/no-account.yaml"
if render --set 'externalSecrets[0].enabled=true' --set 'externalSecrets[0].name=lost' > "$WORK/no-path.yaml" 2> "$WORK/err"; then
  echo "FAIL an entry without a path renders"; exit 1
fi
grep -q 'lost needs a path' "$WORK/err" || { echo "FAIL unclear error for an entry without a path"; exit 1; }
echo "ok   an entry without a path is refused by name"

if python3 -c 'import yaml' 2>/dev/null; then PYRUN() { python3 "$@"; }
else PYRUN() { uv run --quiet --with pyyaml python3 "$@"; }; fi

PYRUN - "$WORK" <<'PY'
import sys, yaml

work, fails = sys.argv[1], []
def docs(name): return [d for d in yaml.safe_load_all(open(f"{work}/{name}.yaml")) if isinstance(d, dict)]
def check(ok, msg):
    print(("ok   " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

on, none = docs("on"), docs("none")
secrets = {d["metadata"]["name"]: d for d in on if d["kind"] == "ExternalSecret"}
accounts = [(d["metadata"]["namespace"], d) for d in on if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == "openbao-reader"]

check(sorted(secrets) == ["chosen", "elsewhere", "everything"], "the enabled entries render, the other one does not")
first, chosen = secrets["everything"]["spec"], secrets["chosen"]["spec"]
check(first["secretStoreRef"] == {"kind": "ClusterSecretStore", "name": "openbao"} and first["refreshInterval"] == "1m", "defaults: the central store, every minute")
check(first["dataFrom"] == [{"extract": {"key": "logins/test/everything"}}] and "data" not in first, "without keys every property is copied")
check(chosen["data"] == [{"secretKey": "DB_PASSWORD", "remoteRef": {"key": "apps/test/chosen", "property": "password"}}] and "dataFrom" not in chosen, "with keys only those")
check(chosen["secretStoreRef"] == {"kind": "SecretStore", "name": "other"} and chosen["refreshInterval"] == "5m", "another store and interval")
for n, s in secrets.items():
    t = s["spec"]["target"]
    check((t["name"], t["creationPolicy"], t["deletionPolicy"]) == (n, "Owner", "Retain"), f"{n}: the copy goes with the app, and stays without the store")
t = chosen["target"]["template"]
check(t["type"] == "kubernetes.io/basic-auth" and t["data"] == {"url": "db://{{ .username }}@host"}, "type and built values reach the Secret unchanged")
check(t["metadata"]["labels"]["example.com/select"] == "yes" and t["metadata"]["labels"]["app.kubernetes.io/managed-by"] != "nobody", "extra labels are added, the chart's own win")
check(t["metadata"]["annotations"] == {"example.com/note": "hello"}, "extra annotations are added")

check(sorted(n for n, _ in accounts) == ["first", "second"], "one account per namespace, however many entries")
check(all(a["automountServiceAccountToken"] is False for _, a in accounts), "the account gives no pod a token by accident")
check(not any(d["metadata"]["name"] == "openbao-reader" for d in docs("no-account")), "externalSecretsAccount.create: false leaves it out")

KEY = "secret.reloader.stakater.com/reload"
def reload(ds):
    return {d["metadata"]["name"].removeprefix("common-test-chart-test-"): (d["spec"]["template"]["metadata"].get("annotations") or {}).get(KEY)
            for d in ds if d["kind"] in ("Deployment", "StatefulSet", "DaemonSet")}
r = reload(on)
check(r["sealed-app"] == "chosen,everything", "the named component restarts for both")
check(r["sealed-sts"] == r["sealed-ds"] == "everything", "another one only for the secret without a list")
check(not any("elsewhere" in (v or "") or "switched-off" in (v or "") for v in r.values()), "never for reload: false or a disabled entry")
check(not any(reload(none).values()) and not any(d["kind"] == "ExternalSecret" for d in none), "without externalSecrets nothing is added")
if fails: sys.exit(f"FAIL: {len(fails)} assertion(s)")
print("PASS: external secrets render and restart their readers")
PY
