# Releasing and self-update

Part of the Godot AI agent guide — see [AGENTS.md](../AGENTS.md) for the
always-loaded rules.

Godot AI v4 has one signed canonical tree and one update path, specified in
[self-update.md](self-update.md). A temporary, signed v3-compatible capsule
carries that same tree across the major-version boundary; it is not a second
v4 runtime shape. See the [v4 migration guide](v4-migration.md) for the
one-click user flow.

## Qualification and publication

Before preparing candidate A, explicitly set `dependency_cutoff` in
`plugin/addons/godot_ai/plugin.cfg` to the reviewed release preparation time,
formatted as `YYYY-MM-DDTHH:MM:SSZ`. Keep it unchanged in candidate B. Advancing
it changes the dependency set eligible for resolution and requires new
qualification. A release may keep the previous cutoff on purpose; say so in its
pull request. The cutoff limits upload times only, so a changed
requirement in `pyproject.toml` can still change which packages are resolved;
compare them. Startup never replaces the cutoff with
the current time.

Production uv launches pass this value as `--exclude-newer`, with
`--exclude-newer-package godot-ai=false` exempting only our own distribution,
which is uploaded after preparation. The cutoff applies to individual artifact
upload times, so a wheel uploaded later for an older dependency version is also
ineligible. It limits future dependency drift; it is not a replacement for
artifact hashes or a security audit. Missing or invalid release metadata fails
closed. Use the qualification workflow's pinned uv version or newer; an older
uv that rejects these options must be upgraded rather than retried without them.

During post-update client repinning, the successful outcome may name the
retained backup at `addons/.godot_ai_update/backup/<from_version>`. Its
`plugin.cfg` must report that same version before the plugin uses its prior
cutoff (or a legacy absent cutoff) to verify an existing client entry. This is
version/path-bound metadata, not independent signature verification of the
previous tree. Missing, malformed or mismatched metadata cannot authorize
cutoff migration. The expected old argv is used only for exact file readback;
server, attach and prewarm launches always use the current release policy.

V4 may publish only immutable, qualified bytes. `release-qualification.yml`
builds and signs the A/B candidate pair once, then runs the release gate on
those exact bytes:

- **Python rows** — `ubuntu-latest`, `macos-latest`, `windows-latest` × Python
  3.11 and 3.14 (the floor and ceiling interpreters; ordinary CI covers 3.12
  and 3.13): retained dependency resolution, offline installs of A's wheel and
  sdist and of B's wheel (the runtime row updates into it from the retained
  index), A's installed test suite in parallel, and the documented
  closed-editor installer for both candidates. B is A plus two version fields
  minus the bundled README, so testing B's install would only repeat A's
  evidence.
- **Runtime rows** — the same three operating systems × Godot 4.7.0 × Python
  3.11, plus one Linux row at Godot 4.7.2, a second pinned build. The runtime case exercises
  an exact A → B hot update through the private HTTPS origin and retained
  package index. It checks the engine executable against its reviewed pin.

`complete-qualification` requires every one of those rows to be present,
passed, and bound to the same candidate pair; the runtime row's required case
set is exactly `exact-a-to-b-hot-update`, and that case runs with a real
`godot-ai attach` bridge, pinned to A and resolved from the retained index,
attached through the whole update: the driver clicks Update only once the
bridge has listed the session A serves, and the case passes only once the
same bridge process has listed the session B serves (the row's
`attached_bridge` evidence). For historical context, see the original
[verification plan](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/architecture-simplification-verification-plan.md); the
[PR #949 follow-up](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/v4-release-review-followup.md) records the development
evidence behind it.

`release-qualification.yml` separates credential-free packaging from protected
signing. A must equal the reviewed `main` workflow commit. B must be its immediate
single-parent child with only the two version edits and the bundled README
deletion; its version is never typed, it is always A's next patch. Make B with

```bash
python -m script.release_support prepare-b --a <A commit> --version-a <A version>
```

which commits that exact child under a fixed identity and date (the same A
always yields the same B), validates it, and prints its SHA. Every job fetches
B by SHA, so push it to a branch on this repository for the run's duration
(`git push origin <B>:refs/heads/qualify/v<A version>-b`) and delete the branch
afterwards; promotion never needs it. The packager creates required version
tags only in disposable local checkouts; it never pushes B's tag or publishes
B. Python regression fixtures that patch sources remain development evidence,
not exact-candidate runtime proof.

The signing and publishing jobs install nothing beyond the interpreter, so the
Python-side signature check runs through the OpenSSL command line there; with
the `cryptography` package present (the dev extra) the same check uses it.

After the qualification run's `Require complete release evidence` job is
green, run `release-validation.yml` in **predecessor** mode with that
`qualification_run_id` and the previous published version. Its six OS/Python
rows install the published predecessor and update to the exact signed A bytes,
with the same attached bridge across the update. This is required for 4.1.0;
the A-to-B qualification row does not substitute for the public-to-A hop.
Require `Require complete supplemental release evidence` to pass and retain
the `v4-predecessor-attestation` artifact before promotion. Each predecessor
row resolves and retains the published predecessor's binary dependencies for
its OS and Python version, separately from A's qualified dependency set. The
private index contains both sets; matching filenames must have identical
bytes. Both exact wheels must install offline and pass `pip check` before the
editor starts. Retained inventories and install reports bind this preflight
to the supplemental attestation, including when dependency pins change between
releases.

Failed editor runs retain available `godot.log`, `attached-bridge.log`,
`runtime-result.json`, and `runtime-progress.json` diagnostics before the
temporary project is removed. `runtime-diagnostics.json` records whether each
file was retained, absent, empty, or could not be collected. Private values
are replaced in place (`redacted_private_value`); output is withheld only if a
value survives that masking (`withheld_private_value`). Either still fails the
row. Collection failures do not replace
an active runtime failure, including a process-identity failure before the
driver writes its normal result. Retained diagnostic files never count as a
passed upgrade case. Subprocess timeouts retain captured output when available.
Qualification enables startup tracing so retained `godot.log` output includes
bounded launcher lookup outcomes and candidate paths.

Then dispatch `release.yml`. Select **patch**, **minor**, or **major**, and
provide the previous published version and the qualification run ID. The
`verify-approval` job checks the run's provenance before downloading anything,
then rebuilds the expected release record from the downloaded candidates and
the complete qualification evidence: signatures, exact file inventories, A as
the reviewed workflow source, A's version as the requested bump of the
previous version, the canonical `qualification.json`, and every mandatory
evidence row. The human approval is the `release-publish` environment's
required reviewer; promotion reads no approval file in another repository.
The workflow then publishes the already-qualified wheel and sdist first, then
creates the tag and GitHub Release from A's already-qualified six assets.
Publishing jobs check out trusted workflow tooling only; they never install,
execute, check out, or rebuild the candidate. Before any artifact download,
each job checks the qualification workflow path, canonical repository,
`workflow_dispatch` event, `main` branch, successful run, and successful
complete job set, and each publishing command recomputes the release record
before its write.

The `v4-publication-receipt` artifact records the promoted identity: version,
tag, source commit, qualification run and attempt, the embedded public-key
SPKI fingerprint, and the size and SHA-256 of every release asset (all six),
distribution (wheel and sdist), and verifier file, plus the public PyPI and
GitHub URLs that were re-downloaded and compared.

### Partial publication recovery

Existing public version data is a recovery case, not an automatic success:
PyPI's existing files must match approved metadata **and downloaded bytes**.
Only missing files are uploaded; `skip-existing` is disabled. Before any PyPI
upload, a pre-existing GitHub tag/release must also match the approved source
and asset inventory. A partial matching draft release can resume; mismatches
fail without overwriting tags or clobbering assets. The GitHub job verifies
public PyPI bytes again before publishing and re-downloads all six public
assets afterward.

After successful promotion, run `release-validation.yml` in **public** mode,
with the same qualification run and the successful `publication_run_id`.
It re-downloads the public distributions and six assets, checks their approved
digests, resolves fresh wheel and sdist installs on all three OSes with Python
3.11 and 3.14, and verifies each resolved public dependency's bytes. The final
job binds every row to A and the publication receipt. Retain the immutable
`v4-public-attestation` Actions artifact and its digest; it has a 90-day
retention window. The release is complete only after that job passes.

The old `bump-and-release.yml` remains retired. Version changes are reviewed
source changes: prepare A with the chosen next semantic version and B as its
qualification-only child carrying A's next patch number before dispatching
qualification. This keeps the familiar major/minor/patch release choice
without letting a release button silently mutate a reviewed source tree.

B's patch number is **not** reserved. `4.0.0` qualifies with B `4.0.1`; the
next **patch** publication is `4.0.1` (a fresh reviewed A, qualified with B
`4.0.2`), and **minor** and **major** choices advance to `4.1.0` and `5.0.0`.
B validation rejects a different minor/major or a non-adjacent patch, so an
operator cannot accidentally label B with an unrelated release number.

Accepted residual: a signed, test-only build carrying the next patch identity
exists in the qualification run's Actions artifacts (`v4-candidate-b`) for
the retention window. It is byte-equivalent to A except the two version
fields and the removed bundled README, it is never published to PyPI or
GitHub Releases, and the plugin's updater consumes only GitHub Releases, so
no installation can discover or select it. When that patch number is later
published, the published bytes are a fresh reviewed A, not the retained B.

`verify-signing.yml` is safe to dispatch separately: it exercises the protected
`release-signing` environment against a synthetic payload and publishes
nothing. A green signing check proves only that the stored private key matches
the embedded public key; it is not release qualification.

### Release notes, the changelog, and Discord

[`CHANGELOG.md`](CHANGELOG.md) in `docs/` is the human-facing changelog. Add the
release's entry (version, date, what changed for users, known issues) to
candidate A, the reviewed `main` commit, before dispatching qualification: the
published release body links to that file at candidate A's commit, so an entry
added afterward is invisible from the release page until the next release. The
body the promotion writes is `release_notes()` in
`script/release_promotion.py`: the version-pinned migration guide, the pinned
`docs/CHANGELOG.md`, then GitHub's generated "What's Changed" list from the
`previous_version` tag to candidate A's commit. If GitHub cannot generate the
list, the body carries the two links alone and the operator edits the notes by
hand; notes are mutable and are not a trust anchor, so this is never a reason
to refuse publication.

A successful promotion run starts `discord-changelog.yml` through its
`workflow_run` trigger. That workflow downloads the promotion's
`v4-publication-receipt` artifact, reads the released tag from it, and posts
the release name, URL, and notes to the Discord `#changelog` channel through
the `DISCORD_CHANGELOG_WEBHOOK` repository secret, silently (no push
notifications). It fails red when the post fails so a broken webhook is
noticed. A failed or cancelled run skips this announcement. **Check PyPI and GitHub
separately before retrying.** PyPI publishes first. A later failure can leave
packages public even if GitHub publication or receipt verification failed.
Compare downloaded bytes against the approved qualification and follow
[partial publication recovery](#partial-publication-recovery).

The workflow also listens for GitHub's `release: published` event, but the
promotion publishes the draft with the workflow token, and GitHub never starts
a workflow from an event the workflow token raised. That trigger only fires
for a draft flipped live by hand. The v3 line posted from inside its release
workflow; the v4 publishing jobs deliberately run nothing but the promotion,
so the post lives in its own workflow. Dispatch it by hand with a `tag` input
to re-post a release or to backfill one that neither trigger covered.

### Operator setup before candidate signing

Inspect the live repository configuration; an environment name in YAML does
not establish that it is protected. The release operator must:

1. Configure `release-signing` with a designated required reviewer and an
   explicit allowed release-source branch/tag policy. Resolve who dispatches
   and who approves before enabling prevention of self-review.
2. Confirm the **existing** `RELEASE_SIGNING_KEY_PEM` is an environment secret
   and run the synthetic signing check against the embedded key. Do not rotate
   the key: released v3 updaters already trust its public half. Do not place
   private-key material in chat, logs, source, or build artifacts.
3. Confirm no repository-scoped signing-key fallback exists: jobs must not be
   able to obtain the key without the environment approval gate.
4. Protect `release-publish` with the designated required reviewer, no admin
   bypass, and an explicit `main`-only branch policy. Both publishing jobs use
   it. PyPI's trusted publisher must be owner `hi-godot`, repository `godot-ai`,
   workflow `release.yml`, environment **`release-publish`**. Remove any older
   matching publisher whose environment is `(Any)`; otherwise it still grants
   the broader publishing authority.

See GitHub's [environment protection model](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments).
The synthetic signing check publishes no release. Its approval does not approve
candidate hashes or waive qualification. The environment-copy check must not be
mistaken for proof that the repository-scoped fallback has been removed; inspect
both secret-name lists after the change.

The one-time repository-to-environment transfer completed on 2026-09-01;
the protected copy passed a fresh signing check before the repository fallback
was removed. The temporary token secret and transfer code have been removed.
The operator must also revoke the temporary token at its issuer; deleting an
Actions secret does not revoke the credential. See the
[setup checkpoint](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/v4-pr-head-checkpoint.md#signing-and-attestation-setup--owner-approved-boundary)
for run links and the revocation status. No bootstrap operation approves a release.

### Trust roots and the retired attestation channel

The owner approved [dsarno/godot-ai-release-attestations](https://github.com/dsarno/godot-ai-release-attestations)
on 2026-09-01 as a separately permissioned approval channel; its
[bootstrap record](https://github.com/dsarno/godot-ai-release-attestations/blob/c39ec40245e83aa2143a0e4361a97eee48407563/README.md)
names `dsarno`, the existing SPKI fingerprint, and the boundary. That
repository is **no longer a promotion dependency** and promotion never reads
it. The required reviewer on `release-publish` is the approval, and the
public-key fingerprint plus the six release-asset hashes are recorded in the
publication receipt artifact.

This is one human approval checkpoint, not independent administration.
Compromise of `dsarno`, GitHub, or the signing key remains outside this
guarantee; the signing key and the same GitHub owner account are the trust
roots.

The `release-signing` environment requires approval by `dsarno`, permits only
`main`, and disallows admin bypass. The obsolete
`v4/architecture-simplification` branch policy was removed on 2026-09-02 after
that branch merged; no signing key was changed. Self-review remains allowed
because dispatch and approval may both use
`dsarno`; this is one human approval checkpoint, not a two-person rule.

On 2026-09-02, `release-publish` was configured with reviewer `dsarno`, a
`main`-only policy, and no admin bypass (self-review allowed). PyPI was visually
verified to have exactly the environment-bound publisher above after the owner
removed the old `(Any)` entry. These are setup checks, not a successful publish
or approval of candidate bytes. Recheck the live settings before publication.

## Exact release asset set

Every stable release exposes exactly six same-version assets. The canonical v4
triple is:

- `godot-ai-v4-plugin.zip` — canonical `addons/godot_ai/**` tree;
- `godot-ai-v4-plugin.manifest.json` — canonical identity, archive metadata,
  and complete file inventory;
- `godot-ai-v4-plugin.manifest.sig` — 512-byte detached RSA signature over the
  exact manifest bytes.

The v3 migration triple is:

- `godot-ai-plugin.zip` — deterministic temporary bridge with the canonical
  triple embedded beneath `addons/godot_ai/migration_payload/`;
- `godot-ai-plugin.zip.sha256` — checksum in the exact format consumed by the
  signed v3 updater; and
- `godot-ai-plugin.zip.sha256.sig` — 512-byte RSA signature over that checksum.

The legacy-named ZIP is a migration capsule, not an alias for the canonical v4
archive and not a final install tree. The manifest binds repository, channel,
tag, semantic version, source commit, canonical ZIP hash and size, and every
canonical file hash. Both ZIPs are deterministic.

## Build, sign, and verify candidate bytes

`script/v4-release` is the source-of-truth CLI. Package unsigned deterministic
bytes first. These examples use 4.0.0 for illustration. Substitute the approved
version, tag, paths and commit throughout.

```bash
python3 script/v4-release package \
  --repo-root . \
  --output-dir /absolute/path/to/candidate \
  --channel stable \
  --tag v4.0.0 \
  --version 4.0.0 \
  --source-commit <40-hex-source-commit>
```

Sign that prebuilt manifest in the protected signing environment; do not pass
private-key material through logs or commit it to the repository:

```bash
python3 script/v4-release sign \
  --manifest /absolute/path/to/candidate/godot-ai-v4-plugin.manifest.json \
  --signature /absolute/path/to/candidate/godot-ai-v4-plugin.manifest.sig \
  --private-key /secure/path/release-private-key.pem \
  --expected-repository hi-godot/godot-ai \
  --expected-channel stable \
  --expected-tag v4.0.0 \
  --expected-version 4.0.0 \
  --expected-source <40-hex-source-commit>
```

`build` produces and verifies the complete six-asset release set, including the
signed migration capsule. It is not permission to rebuild a qualified public
candidate. `package` and `sign` remain lower-level canonical-triple primitives.
Verify the canonical tree in any candidate with:

```bash
python3 script/v4-release verify \
  --archive /absolute/path/to/candidate/godot-ai-v4-plugin.zip \
  --manifest /absolute/path/to/candidate/godot-ai-v4-plugin.manifest.json \
  --signature /absolute/path/to/candidate/godot-ai-v4-plugin.manifest.sig \
  --expected-repository hi-godot/godot-ai \
  --expected-channel stable \
  --expected-tag v4.0.0 \
  --expected-version 4.0.0 \
  --expected-source <40-hex-source-commit>
```

The standalone migration verifier is exactly `script/v4-release` plus
`src/godot_ai/release_verify.py` from the named source commit. GitHub release
notes are mutable and must not be treated as a trust anchor. The required
reviewer on `release-publish` is the approval, and the publication receipt
artifact records the embedded public-key SPKI fingerprint plus the six
release-asset hashes alongside the wheel, sdist, and verifier-file digests of
the promoted source commit. The two verifier files and repository
documentation are not their own trust anchor.

## The update path

The [current updater](self-update.md) and the [final v3 capsule](v4-migration.md)
verify, stage, swap and verify again in the same editor. Check the editor PID,
scene, selection, undo history and authenticated bridge after activation. An
untouched older updater such as 4.0.4 can restart on its first update.
Interrupted-install recovery may also require a restart.

`script/v4-release install` performs the same verify, stage, swap sequence
from outside a running editor. It exists for release qualification and for
recovery; it is not an end-user path.

## Recovering the 4.0.0 / 4.0.1 HTTP 302 download failure

These versions reject GitHub's download redirect before staging an update.
The fix in 4.0.2 cannot repair an already-installed updater through that same
broken download path. Release support must use the existing closed-editor
installer to install a published, verified release once; normal in-editor
updates can resume afterward. Do not overlay files into the installed add-on.

Close the project's editor. From a trusted checkout of the published release,
download its canonical ZIP, manifest, and signature using a client that follows
HTTPS redirects, then run `script/v4-release install` with those three files,
`--project-root` set to the affected project, and all `--expected-*` fields set
to the published repository, stable channel, tag, version, and full source SHA.
The installer verifies the signature and complete inventory before swapping
the tree and retains the previous add-on for recovery. Reopen Godot and confirm
the installed version and client connection. An unqualified candidate is not a
recovery release.

The private qualification origin now redirects asset URLs before serving
their bytes, so every exact A-to-B update test exercises this path.

## Recovery: the three marker states

Everything the updater writes lives under `addons/.godot_ai_update/` inside the
project, a `.gdignore`d and `.gitignore`d directory beside the live tree:

- `pending.json` — the marker: from and to versions, the manifest SHA-256, the
  expected tree hash, the backup path, the editor nonce, and after the
  live-tree check a `status`;
- `backup/<old version>/` — the complete previous add-on tree;
- `stage/addons/godot_ai/` — the verified candidate before the swap;
- `quarantine/` — a live tree that failed the live-tree check;
- `lock.json` — the updating editor's PID and process fingerprint.

Nothing under it is deleted automatically on a failure path. After verification
the marker's `status` is one of:

- **`success`** — the live tree hashed equal to the signed inventory. The
  previous tree stays in `backup/<old version>/` until the next successful
  update replaces it. No action is needed.
- **`rolled_back`** — the live tree did not match. It was renamed to
  `quarantine/` and `backup/<old version>/` was renamed back into place, so the
  editor is running the previous version; the dock shows the reason.
  `quarantine/` is kept as evidence — remove it yourself once it is no longer
  needed.
- **`repair_required`** — the live tree did not match and no backup was found
  to restore. The plugin stays inactive and the dock prints the exact paths.
  Close the editor, keep the project directory as it is, and either run
  `script/v4-release install` against the release you were updating to or
  restore `addons/godot_ai/` from version control. Do not delete
  `addons/.godot_ai_update/` while working out what happened.

A `lock.json` held by a live process that is not the current editor refuses an
update; a lock from a dead process is replaced on the next attempt, so a stale
lock needs no manual cleanup.

### Recovering a stranded client mutation lock

Automatic Configure/Remove writes and post-update repins share one
account-wide durable lock at `OS.get_config_dir()/godot-ai/client_mutation.lock`
(the error prints the exact platform path). Each claim covers the mutation and
its readback. If a timed-out CLI mutation cannot prove that its process tree
stopped, the lock survives plugin reload, editor restart, and crashes, and
later client mutation or post-update repin fails closed.

Stop the relevant MCP client processes—or reboot—then explicitly remove the
**entire exact lock directory printed in the error** before retrying. Restarting
Godot alone is insufficient, and deleting only `owner.json` deliberately leaves
the deny marker in place. This recovery concerns global client configuration;
it does not authorize editing the update marker or rolling back the live
add-on.

## Required verification

Any change to release identity or layout, `utils/release_verifier.gd`,
`utils/update_installer.gd`, `update_manager.gd`, the migration bridge, the
enabled-entry persistence, plugin disable/enable, or client repinning must
pass:

- `tests/godot/tests/test_update_installer.gd` via `test_run` — the verifier
  and installer as pure functions with an injected fixture key pair — and the
  Python verifier/installer unit tests behind `script/v4-release`;
- the [real-editor upgrade suite](../tests/integration/test_self_update_upgrade_paths.py)
  with `GODOT_BIN` set. Cover current activation, the v3 capsule, legacy
  restart and tamper recovery. See [verification](verification.md) for manual checks.

Use [qualification](../.github/workflows/release-qualification.yml) and
[public validation](../.github/workflows/release-validation.yml) for the exact
candidate. Keep the [one-time pre-v4 evidence](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/verification/pre-v4-updater-one-time-evidence.md)
separate from recurring checks.

## Package trust boundaries

The Asset Store is a fresh-install channel. The old Asset Library listing
serves the legacy line. For an existing install, click **Update** in the
dock. For an AI client, copy **Run this manually** from its row to keep the
version, Python selection and dependency cutoff flags in sync with the editor.
See [client configuration](client-configuration.md).

`script/v4-release` loads the sibling verifier from the reviewed source tree.
Compare its identity and the signed inventory with the publication receipt.
Release notes are mutable. The signing key, GitHub account and protected
approval environments form the release trust boundary.

The Python server has a separate trust boundary. The [uv resolution policy](../plugin/addons/godot_ai/utils/uv_resolution_policy.gd)
constrains package sources, interpreter selection and publication dates.
The [runtime version check](../src/godot_ai/runtime_dependencies.py) runs before
FastMCP loads. Later public installs still depend on PyPI, TLS, the local uv
executable and its cache. They do not compare every resolved distribution’s
bytes with the retained qualification inventory.

The private qualification index requires `GODOT_AI_QUALIFICATION_PYTHON_INDEX=1`
and explicit index settings in the launching environment. Keep the switch
and credentials out of client commands, logs and project files.

The v4 SPKI fingerprint compiled into both standalone and in-plugin verification
is:

```text
84ebbd811f3a12c09ff4e236bbbbb9310fc23e03fcfc3717ba546747d0d21072
```

The standalone verifier rejects duplicate JSON keys, non-canonical manifests,
unexpected identity fields, unsafe or colliding paths, links, size violations,
invalid signatures and tree mismatches. It also enforces ZIP timestamps and
compression method. The plugin verifies the signed archive hash and file
contents without separately checking those ZIP attributes.

## Reviewing the uv pin

**Set Up for Me** installs one exact uv version. Its download paths, sizes and
SHA-256 values are in `utils/uv_installer.gd`, so the release signature covers
them. An old pin keeps working: PyPI files never change. Update it for a uv
security fix, or when a server release needs a newer uv:

```sh
script/update-uv-pin 0.14.0
```

Review the diff, compare each SHA-256 with uv's files page on PyPI, and run
**Nightly diagnostics** on the branch: it installs the new build with the button
on macOS, Windows and Linux.

A new pin reaches only people who click the button after updating. Anyone who
already has a private copy keeps it, and so do the client configs that name its
path. A pin raised for a security fix therefore also needs a way to move them.

## Reviewing engine pins

[godot-builds-v1.json](verification/godot-builds-v1.json) pins six executables.
Runtime qualification requires four of them — 4.7.0 on Linux, macOS and
Windows, plus 4.7.2 on Linux. Review pin changes with the release inputs.

The archives were downloaded on September 3, 2026 from the official
[4.7-stable release](https://github.com/godotengine/godot-builds/releases/tag/4.7-stable)
and [4.7.2-stable release](https://github.com/godotengine/godot-builds/releases/tag/4.7.2-stable).
Each archive's SHA-256 matched its GitHub release-asset `digest` before its
listed executable entry was hashed. Linux and Windows are x86_64; macOS uses
the official universal binary (the required runner architecture is arm64).
The Windows pin is the full engine, not the small `_console.exe` launcher.

To reproduce a pin, download the named archive from the corresponding release,
compare `shasum -a 256 ARCHIVE.zip` with the published asset digest, then obtain
the listed entry's size with `unzip -l ARCHIVE.zip` and hash its exact bytes:

```sh
unzip -p ARCHIVE.zip EXECUTABLE_ENTRY | shasum -a 256
```

The qualification workflow's pinned setup action installs the engine and
exports `GODOT`. The runtime harness resolves that path and verifies its exact
size and SHA-256 before executing it. The setup action/cache is not trusted to
choose the expected digest. Aggregate evidence validation checks the retained
identity against this same checked-in manifest.

`archive_sha256` in a runtime case identifies the source of the reviewed pin;
it is not a claim that the runtime job downloaded or retained the archive.
This gate authenticates the main executable only, not the complete app bundle,
system libraries, runner image, or runner integrity. It does not replace the
exact-candidate runtime checks and human approvals. Storm baselines are diagnostic.
