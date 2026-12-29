"""Contracts for protected signing and digest-bound v4 publication."""

from pathlib import Path

import yaml

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github" / "workflows"


def test_ci_checkouts_do_not_persist_credentials() -> None:
    workflow = yaml.safe_load((WORKFLOWS / "ci.yml").read_text(encoding="utf-8"))
    checkouts = [
        step
        for job in workflow["jobs"].values()
        for step in job["steps"]
        if step.get("uses", "").startswith("actions/checkout@")
    ]
    assert checkouts
    assert all(step["with"]["persist-credentials"] is False for step in checkouts)


def test_signing_secret_check_uses_the_protected_environment() -> None:
    workflow = (WORKFLOWS / "verify-signing.yml").read_text(encoding="utf-8")
    assert "RELEASE_SIGNING_KEY_PEM" in workflow
    assert "environment: release-signing" in workflow
    assert yaml.safe_load(workflow)["permissions"] == {"contents": "read"}
    for retired in ("copy_key_to_environment", "RELEASE_KEY_MIGRATION_TOKEN", "gh secret"):
        assert retired not in workflow


def test_v4_publication_is_manual_and_promotes_only_qualified_bytes() -> None:
    path = WORKFLOWS / "release.yml"
    raw = path.read_text(encoding="utf-8")
    workflow = yaml.safe_load(raw)

    triggers = workflow.get(True, workflow.get("on"))
    assert set(triggers) == {"workflow_dispatch"}
    assert workflow["permissions"] == {"contents": "read", "actions": "read"}
    assert set(workflow["jobs"]) == {"verify-approval", "publish-pypi", "publish-github"}
    assert triggers["workflow_dispatch"]["inputs"]["bump"]["options"] == [
        "patch",
        "minor",
        "major",
    ]
    assert set(triggers["workflow_dispatch"]["inputs"]) == {
        "bump",
        "previous_version",
        "qualification_run_id",
    }
    # The human approval is the release-publish reviewer, not a record in
    # another repository: promotion takes no approval commit/path inputs.
    for retired in ("approval_commit", "approval_path", "attestation", "make-approval"):
        assert retired not in raw
    assert "script.release_promotion verify" in raw
    assert "script.release_promotion pypi-preflight" in raw
    assert "script.release_promotion verify-pypi" in raw
    assert "script.release_promotion github" in raw
    assert workflow["concurrency"]["cancel-in-progress"] is False
    assert "python -m build" not in raw
    for job in workflow["jobs"].values():
        steps = job["steps"]
        check = next(i for i, step in enumerate(steps) if " run-provenance " in step.get("run", ""))
        downloads = [
            i
            for i, step in enumerate(steps)
            if step.get("uses", "").startswith("actions/download-artifact@")
        ]
        assert downloads and check < min(downloads)
        # Check out only the reviewed workflow implementation, never an input
        # candidate source in a publication-credential job.
        for step in job["steps"]:
            if step.get("uses", "").startswith("actions/checkout@"):
                assert "ref" not in step.get("with", {})
                assert step["with"]["persist-credentials"] is False
    for name in ("publish-pypi", "publish-github"):
        assert workflow["jobs"][name]["environment"] == "release-publish"
        assert workflow["jobs"][name]["permissions"]["actions"] == "read"


def test_qualification_builds_and_signs_a_b_once_then_verifies_on_all_platforms() -> None:
    raw = (WORKFLOWS / "release-qualification.yml").read_text(encoding="utf-8")
    workflow = yaml.safe_load(raw)
    assert workflow["permissions"] == {"contents": "read"}
    assert set(workflow["jobs"]) == {
        "validate-inputs",
        "build",
        "sign",
        "python",
        "runtime",
        "complete-qualification",
    }
    assert "environment" not in workflow["jobs"]["build"]
    assert "secrets." not in str(workflow["jobs"]["build"])
    assert workflow["jobs"]["sign"]["environment"] == "release-signing"
    assert "pip install" not in str(workflow["jobs"]["sign"])
    # B's version is never typed by an operator: it is A's next patch.
    triggers = workflow.get(True, workflow.get("on"))
    assert set(triggers["workflow_dispatch"]["inputs"]) == {"source_a", "version_a", "source_b"}
    assert "inputs.version_b" not in raw
    assert "release_support next-version" in raw
    assert workflow["jobs"]["sign"]["needs"] == ["validate-inputs", "build"]
    # Trimmed release gate: package rows at the floor/ceiling interpreters on
    # every desktop OS; one real-editor A -> B row per OS at Godot 4.7.0, plus
    # a single Linux row at the newest supported engine.
    assert workflow["jobs"]["python"]["strategy"]["matrix"]["python"] == ["3.11", "3.14"]
    assert workflow["jobs"]["runtime"]["strategy"]["matrix"]["python"] == ["3.11"]
    assert workflow["jobs"]["runtime"]["strategy"]["matrix"]["godot"] == ["4.7.0"]
    assert workflow["jobs"]["runtime"]["strategy"]["matrix"]["include"] == [
        {"os": "ubuntu-latest", "godot": "4.7.2", "python": "3.11"}
    ]
    assert workflow["jobs"]["runtime"]["needs"] == ["sign", "python"]
    assert "--preflight" not in raw
    assert "release_qualification --complete" in raw
    assert "script.runtime_qualification" in raw
    assert "environment: release-signing" in raw
    assert "RELEASE_SIGNING_KEY_PEM" in raw
    assert "script.release_support package" in raw
    assert "script.release_support sign" in raw
    assert "v4-candidate-${{ matrix.name }}" in raw
    assert "ubuntu-latest, macos-latest, windows-latest" in raw
    assert "gh release create" not in raw
    assert "gh-action-pypi-publish" not in raw


def test_release_workflow_shells_never_interpolate_dispatch_inputs():
    for name in ("release.yml", "release-qualification.yml"):
        workflow = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
        for job in workflow["jobs"].values():
            for step in job["steps"]:
                assert "${{" not in step.get("run", "")
                if step.get("uses", "").startswith("actions/download-artifact@"):
                    assert step["uses"] == (
                        "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333"
                    )


def test_nightly_diagnostics_are_credential_free_and_not_a_release_gate() -> None:
    raw = (WORKFLOWS / "nightly-diagnostics.yml").read_text(encoding="utf-8")
    workflow = yaml.safe_load(raw)
    triggers = workflow.get(True, workflow.get("on"))
    assert set(triggers) == {"schedule", "workflow_dispatch"}
    assert workflow["permissions"] == {"contents": "read"}
    assert workflow["env"]["GODOT_AI_DISABLE_TELEMETRY"] == "true"
    assert set(workflow["jobs"]) == {"updater-scenarios", "storm-baseline"}
    matrix = workflow["jobs"]["updater-scenarios"]["strategy"]["matrix"]
    assert set(matrix["os"]) == {"ubuntu-latest", "macos-latest", "windows-latest"}
    assert matrix["godot"] == ["4.7.2", "4.8.0"]
    # Every OS has a label row; one that matched no OS would add a stray job.
    assert [row["os"] for row in matrix["include"]] == matrix["os"]
    # Diagnostics only: no signing/publishing environment, secret, or
    # release tooling, and nothing that release promotion reads.
    for forbidden in ("secrets.", "environment:", "release_promotion", "release_support sign"):
        assert forbidden not in raw
    assert "chickensoft-games/setup-godot@669df51f7f4c210f0b1d58fde5dd0a1b0f031c63" in raw
    assert "--measure-baseline" in raw
    assert "script.qualification_resources" in raw
    for name, job in workflow["jobs"].items():
        if name == "updater-scenarios":
            assert job["runs-on"] == "${{ matrix.os }}"
        else:
            assert job["runs-on"] == "ubuntu-latest"
        for step in job["steps"]:
            if step.get("uses", "").startswith("actions/checkout@"):
                assert step["with"]["persist-credentials"] is False
            if step.get("uses", "").startswith("actions/upload-artifact@"):
                assert step["with"]["retention-days"] == 14
        assert any(
            step.get("uses", "").startswith("actions/upload-artifact@") for step in job["steps"]
        )


def test_legacy_auto_bump_tag_push_workflow_is_retired() -> None:
    assert not (WORKFLOWS / "bump-and-release.yml").exists()


def test_discord_changelog_follows_a_successful_promotion() -> None:
    raw = (WORKFLOWS / "discord-changelog.yml").read_text(encoding="utf-8")
    workflow = yaml.safe_load(raw)
    release = yaml.safe_load((WORKFLOWS / "release.yml").read_text(encoding="utf-8"))
    triggers = workflow.get(True, workflow.get("on"))
    assert set(triggers) == {"release", "workflow_run", "workflow_dispatch"}
    # The promotion publishes with the workflow token, so `release: published`
    # never starts this workflow; the promotion run completing is what does.
    assert triggers["workflow_run"] == {
        "workflows": [release["name"]],
        "types": ["completed"],
    }
    assert workflow["permissions"] == {"contents": "read", "actions": "read"}
    post = workflow["jobs"]["post"]
    assert "github.event.workflow_run.conclusion == 'success'" in post["if"]
    receipt = next(step for step in post["steps"] if step.get("id") == "receipt")
    assert receipt["if"] == "github.event_name == 'workflow_run'"
    assert "--name v4-publication-receipt" in receipt["run"]
    assert "steps.receipt.outputs.tag" in post["steps"][-1]["env"]["TAG"]
    # The receipt artifact the announcement reads is the one promotion uploads.
    upload = next(
        step
        for step in release["jobs"]["publish-github"]["steps"]
        if step.get("uses", "").startswith("actions/upload-artifact@")
    )
    assert upload["with"]["name"] == "v4-publication-receipt"
    # Publication jobs stay untouched: no announcement step joins them.
    assert "discord" not in str(release).lower()


def test_cutoff_qualification_has_pinned_uv_and_retains_build_resolution():
    qualification = yaml.safe_load(
        (WORKFLOWS / "release-qualification.yml").read_text(encoding="utf-8")
    )
    validation = yaml.safe_load((WORKFLOWS / "release-validation.yml").read_text(encoding="utf-8"))
    jobs = [qualification["jobs"][name] for name in ("build", "python", "runtime")]
    jobs.append(validation["jobs"]["validate"])
    ci = yaml.safe_load((WORKFLOWS / "ci.yml").read_text(encoding="utf-8"))
    jobs.append(ci["jobs"]["python-tests"])
    for job in jobs:
        setup = [
            step for step in job["steps"] if step.get("uses", "").startswith("astral-sh/setup-uv@")
        ]
        assert len(setup) == 1
        assert setup[0]["uses"] == "astral-sh/setup-uv@36300bab3f61b84e19f32b6bd26b7897f3c7e951"
        assert setup[0]["with"]["version"] == "0.13.5"
        assert "python-version" not in setup[0]["with"]
    uploads = [
        step
        for step in qualification["jobs"]["build"]["steps"]
        if step.get("with", {}).get("path") == "candidate-build-evidence/"
    ]
    assert len(uploads) == 1 and uploads[0]["if"] == "always()"
    assert "pip install build" not in (WORKFLOWS / "release-qualification.yml").read_text(
        encoding="utf-8"
    )
