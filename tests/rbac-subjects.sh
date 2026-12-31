#!/bin/sh
# common.rbac binds to `subjects` when they are given, and to nothing else. Without them it
# still binds to the ServiceAccount: every chart from before 0.25.0 counts on that.
set -eu

DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
CHART="$DIR/common-test-chart"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"$DIR/vendor-common.sh" "$CHART"
helm template test "$CHART" -f "$CHART/values.yaml" > "$WORK/render.yaml"

if python3 -c 'import yaml' 2>/dev/null; then PYRUN="python3"; else PYRUN="uv run --with pyyaml python3"; fi

$PYRUN - "$WORK/render.yaml" <<'PY'
import sys, yaml
bindings = {d["metadata"]["name"]: d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] in ("RoleBinding", "ClusterRoleBinding")}
fails = 0
def check(cond, msg):
    global fails
    print(("ok   " if cond else "FAIL ") + msg)
    fails += not cond
group = bindings.pop("group-role", None)
check(group is not None, "the fixture with subjects renders a binding")
if group:
    check(group["subjects"] == [{"kind": "Group", "apiGroup": "rbac.authorization.k8s.io", "name": "developers"}],
          "it is bound to the group, and not to a ServiceAccount too")
    check(group["roleRef"]["name"] == "group-role", "and to its own role")
check(len(bindings) > 0, "other bindings exist to compare against")
check(all([s["kind"] for s in b["subjects"]] == ["ServiceAccount"] for b in bindings.values()),
      "every other binding still goes to one ServiceAccount")
sys.exit(1 if fails else 0)
PY
