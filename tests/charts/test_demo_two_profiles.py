"""The two-profile demo (docs/demo-two-profiles.md): the personal assistant
over on-cluster sources in a VM workspace, and opencode in a container
workspace limited to one GitHub repository."""

import base64
import copy
import importlib.util
import json
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[2]
HELM = shutil.which("helm")
pytestmark = pytest.mark.skipif(not HELM, reason="helm is not installed")
GLOBAL = {"clusterDomain": "cluster.example.com", "repoURL": "https://github.com/example/saw",
          "targetRevision": "test", "vpArgoNamespace": "vp-gitops"}


def helm(chart, values, *args):
    return subprocess.run([HELM, "template", "t", str(ROOT / chart), "-f", "-", *args],
                          input=json.dumps(values), text=True, capture_output=True)


def render(chart, values, *args):
    result = helm(chart, values, *args)
    assert result.returncode == 0, result.stderr
    return [d for d in yaml.safe_load_all(result.stdout) if d]


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# -- personal assistant (VM) ---------------------------------------------------

def test_demo_assistant_harness_gets_the_owner_scope_from_saw_users():
    users = render("charts/saw-users", {"global": GLOBAL, "users": [
        {"name": "alice", "profiles": ["demo-assistant"], "vaultPrefix": "secret/data/hub/saw-alice"}]},
        "-f", str(ROOT / "overrides/saw-container-defaults.yaml"))
    apps = {d["spec"]["source"]["path"].rsplit("/", 1)[-1]: d for d in users if d["kind"] == "Application"}
    helm_values = apps["saw-bom"]["spec"]["source"]["helm"]
    bom_values = helm_values.get("valuesObject") or yaml.safe_load(helm_values["values"])
    assert bom_values["demoAssistant"] == {"clusterDomain": "cluster.example.com",
                                           "demoId": "alice", "tenantUser": "alice"}
    assert bom_values["harnessEnabled"] is True
    secrets_values = apps["pattern-secrets"]["spec"]["source"]["helm"]
    secrets = (secrets_values.get("valuesObject") or yaml.safe_load(secrets_values["values"]))["secrets"]
    assert {"mailpit", "mattermost", "calendar", "inference"} <= set(secrets)

    bom = render("charts/saw-bom", bom_values)
    data = next(d["data"] for d in bom if d["kind"] == "ConfigMap")
    files = json.loads(base64.b64decode(data["harness__demo-assistant__map"]))
    config_hash = next(h for h, rel in files.items() if rel == "config.json")
    config = json.loads(base64.b64decode(data[f"harness__demo-assistant__{config_hash}"]))
    assert config == bom_values["demoAssistant"]
    assert {"mcp/briefing-lib.mjs", "mcp/briefing-writer.mjs"} <= set(files.values())


def test_demo_assistant_harness_requires_its_scope():
    result = helm("charts/saw-bom", {"profiles": ["demo-assistant"], "harnessEnabled": True})
    assert result.returncode != 0
    assert "demoAssistant is required" in result.stderr


def test_other_profiles_get_no_demo_scope():
    users = render("charts/saw-users", {"global": GLOBAL, "users": [{"name": "alice", "profiles": ["data-science"]}]},
                   "-f", str(ROOT / "overrides/saw-container-defaults.yaml"))
    bom = next(d for d in users if d["kind"] == "Application" and d["spec"]["source"]["path"].endswith("saw-bom"))
    helm_values = bom["spec"]["source"]["helm"]
    assert "demoAssistant" not in (helm_values.get("valuesObject") or yaml.safe_load(helm_values["values"]))


def test_demo_tools_are_allowed_in_both_tool_policies_and_mattermost_is_no_chat_channel():
    for path in ("charts/governance-policy/tool-actions.yaml", "charts/openshell-saw/files/installer/tool-actions.yaml"):
        text = (ROOT / path).read_text()
        for tool in ("mailpit_reader__saw_read_email", "mattermost_reader__saw_read_chat",
                     "calendar_reader__saw_read_calendar", "briefing_writer__save_briefing"):
            assert f"tool: {tool}\n    action: allow" in text, (path, tool)
    assert '"mattermost"' in (ROOT / "charts/openshell-saw/files/installer/apply_bom.py").read_text().split(
        "OPENCLAW_CHAT_CHANNELS = ", 1)[1].splitlines()[0]


def test_demo_source_profiles_carry_a_header_credential_and_read_only_endpoints():
    for name, env in (("mailpit", "MAILPIT_AUTHORIZATION"), ("calendar", "CALENDAR_AUTHORIZATION"),
                      ("mattermost", "MM_TOKEN")):
        profile = yaml.safe_load((ROOT / "demo/profiles" / f"{name}.yaml").read_text())
        assert env in profile["credentials"][0]["env_vars"]
        assert all(e["host"].endswith(".apps.CLUSTER_DOMAIN") and e["access"] == "read-only"
                   for e in profile["endpoints"])


@pytest.mark.parametrize("chart", ["mailpit", "radicale"])
def test_demo_source_auth_is_optional_and_from_a_secret(chart):
    plain = render(f"demo/charts/{chart}", {})
    assert "saw-demo-sources-auth" not in json.dumps(plain)
    authed = render(f"demo/charts/{chart}", {"auth": {"secretName": "saw-demo-sources-auth"}})
    assert "saw-demo-sources-auth" in json.dumps(authed)


# -- opencode (container) -------------------------------------------------------

def test_generic_sandboxes_get_no_tool_gate_target():
    workspace = load("charts/saw-users/files/workspace.py", "saw_workspace")
    catalog = json.loads((ROOT / "charts/saw-users/files/profile-catalog.json").read_text())["profiles"]
    developer = workspace.sandbox_targets("bob", "a" * 16, catalog["demo-developer"])
    assert developer["default/coder"]["toolGate"] is False
    assistant = workspace.sandbox_targets("alice", "b" * 16, catalog["data-science"])
    assert all("toolGate" not in t for t in assistant.values())


def enrolled(target, slot):
    site = copy.deepcopy(yaml.safe_load((ROOT / "tests/fixtures/container-site.yaml").read_text())
                         ["portal"]["containerSites"]["alice"])
    site["targets"] = {"default/coder": target}
    site["selectedDigest"] = "a" * 64
    site["enrollment"] = dict(
        registration="a8cb6cbd0eb62f31", image="ghcr.io/example/runtime@sha256:" + "b" * 64,
        buildNamespace="builds", revision="1" * 40, approved={},
        intent={"profileRef": {"name": "saw-bom-profiles"}, "bindings": {
            "ownerID": "802fe583-9329-54b6-b5b4-7be58ec171f3", "ownerSubject": site["subject"],
            "namespace": "saw-alice", "namespaceUID": "uid", "mode": "container",
            "bindings": {"default/coder": slot}}})
    return helm("charts/saw-portal-container", dict(
        site=site, owner="alice", ownerSubject=site["subject"], registration="a8cb6cbd0eb62f31",
        installationID="802fe583-9329-54b6-b5b4-7be58ec171f3", intentGeneration=1,
        vaultPrefix="secret/data/hub/saw-alice", **{"global": GLOBAL}),
        "--namespace", "saw-alice", "--api-versions", "agents.x-k8s.io/v1beta1",
        "--api-versions", "policy.networking.k8s.io/v1alpha1/AdminNetworkPolicy",
        "--api-versions", "admissionregistration.k8s.io/v1/ValidatingAdmissionPolicy")


def test_generic_slot_enrolls_without_gate_preparation():
    target = {"workspace": "default", "sandbox": "coder", "ui": False, "image": "x", "base": "alice",
              "relayID": "a8cb6cbd0eb62f31", "subjectMap": "saw-portal-relay-subject", "toolGate": False}
    result = enrolled(target, {"workspace": {"claimName": "workspace-alice"}})
    assert result.returncode == 0, result.stderr
    docs = [d for d in yaml.safe_load_all(result.stdout) if d]
    assert not [d for d in docs if d["kind"] == "Job" and d["metadata"]["name"].startswith("saw-gate-preparation")]
    gated = enrolled(target, {"workspace": {"claimName": "workspace-alice"},
                              "toolGate": {"trusted": {"claimName": "saw-gate-alice"},
                                           "audit": {"claimName": "saw-audit-alice"},
                                           "ownerLogin": "alice", "localAudit": True}})
    assert gated.returncode != 0 and "takes no tool gate" in gated.stderr


def test_agent_slot_still_requires_its_gate():
    target = {"workspace": "default", "sandbox": "coder", "ui": False, "image": "x", "base": "alice",
              "relayID": "a8cb6cbd0eb62f31", "subjectMap": "saw-portal-relay-subject"}
    result = enrolled(target, {"workspace": {"claimName": "workspace-alice"}})
    assert result.returncode != 0 and "invalid storage binding" in result.stderr


def test_github_profile_reaches_one_repository_without_graphql_merge_or_delete():
    profile = yaml.safe_load((ROOT / "overrides/governance-profiles/devx-demo-github.yaml").read_text())
    # Published by the deployment (like custom-inference), not shipped: the
    # container runtime accepts it without a new image.
    assert not (ROOT / "charts/openshell-saw/files/provider-profiles/devx-demo-github.yaml").exists()
    listed = yaml.safe_load((ROOT / "overrides/governance-profiles/kustomization.yaml").read_text())
    assert {"devx-demo-github.yaml", "packages-readonly.yaml"} <= set(listed["configMapGenerator"][0]["files"])
    assert len(profile["credentials"]) == 1 and profile["credentials"][0]["env_vars"][0] == "GH_TOKEN"
    for endpoint in profile["endpoints"]:
        assert endpoint["enforcement"] == "enforce" and "access" not in endpoint
        prefix = "/repos/sauagarwa/devx-demo" if endpoint["host"] == "api.github.com" else "/sauagarwa/devx-demo"
        for rule in endpoint["rules"]:
            allow = rule["allow"]
            assert allow["path"] == prefix or allow["path"].startswith(prefix + ("/" if "repos" in prefix else "")), allow
            assert allow["method"] in {"GET", "POST", "PATCH"}
            assert not allow["path"].endswith("/merge") and "graphql" not in allow["path"]
    assert {e["host"] for e in profile["endpoints"]} == {"api.github.com", "github.com"}


def test_developer_profile_uses_a_keyless_package_profile_and_no_env():
    sandbox = yaml.safe_load((ROOT / "charts/saw-bom/profiles/demo-developer/default/sandbox.yaml").read_text())
    coder = sandbox["spec"]["sandboxes"][0]
    assert coder["type"] == "generic" and "env" not in coder and "inference" not in coder
    packages = yaml.safe_load((ROOT / "overrides/governance-profiles/packages-readonly.yaml").read_text())
    assert not packages.get("credentials")
    assert all(e["access"] == "read-only" for e in packages["endpoints"])
