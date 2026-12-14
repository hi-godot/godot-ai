# Migrating from Godot AI v3 to v4

Godot AI v4 is a breaking release and requires Godot 4.7 or newer within the
4.x line. The normal migration is one click:

1. Back up or commit the project as you normally would before a major update.
2. Make sure `uvx` is installed and available on `PATH`.
3. Open the project in Godot 4.7+, then click **Update** once in the Godot AI
   dock.

Leave Godot open. The final signed v3 updater loads the migration capsule,
which activates v4 in the same editor. Godot AI verifies the add-on, updates
the client entries it owns and starts the matching server. If one client
stays disconnected, reopen that client.

If an AI client runs on another machine or in a container and reached v3 at
a bare URL such as `http://<host>:8000/mcp`, set up the SSH-launched bridge described in
[Agents on another machine or in a container](client-configuration.md#agents-on-another-machine-or-in-a-container)
before you update. v4 accepts no bare URL, so that client stays disconnected
until the bridge exists.

Cherry Studio is not supported in v4; remove its stale v3 entry in Cherry
Studio itself. Godot AI cannot safely edit that application's internal database.

Use a published, signed v4 release. If an installed 4.0.0 or 4.0.1 reports
`download failed (302)` when updating, retrying cannot fix its redirect bug.
See the [release-support recovery procedure](releasing.md#recovering-the-400--401-http-302-download-failure)
for a verified closed-editor installation; do not overlay add-on files or
install an unpublished candidate into a real project.

## What the Update click does

The final v3 updater verifies a signed migration capsule. Its embedded
[installer](self-update.md) checks the signed inventory, stages the complete
add-on and removes the v3 game helper autoload. It keeps the previous tree
under `addons/.godot_ai_update/backup/`, swaps in the verified files and
checks them again before activating the plugin. The migration replaces
owned v3 entries. An ordinary v4 update only repins matching entries.

A client set up for another running editor (on a different port that a
program is listening on) is left out of the drift banner. You should leave this client alone unless you mean to move it.
To move the client, open **Clients & Tools** and click
**Use With This Editor** on its row.

An individual AI client may still need to be reopened if that application
does not notice its configuration change, but restarting every client is not a
migration step or a server-start gate.

## Supported boundary

The supported path is the final signed v3 line to v4 on Godot 4.7+. V4 does not
carry permanent v3 runtime branches. Very old, unsigned updater generations
are outside the automatic migration security boundary; update them to the
latest v3 release first or ask for recovery help.

Godot 4.5 and 4.6 can load the temporary bridge only far enough to explain the
requirement. They do not activate v4. Upgrade Godot, reopen the project, and
click **Retry migration**.

Cherry Studio is not registered in v4 because its MCP entries live in an
internal database with no verified read/write interface. Remove a stale v3
Cherry Studio entry in Cherry Studio itself. Other supported, owned client
entries are migrated automatically.

## If the migration is interrupted

Reopen the same project in Godot 4.7+. The marker at
`addons/.godot_ai_update/pending.json` and the trees beside it determine what
happens next. Nothing is deleted automatically, and nothing needs to be deleted
to make progress; do not remove `addons/.godot_ai_update/` or the add-on tree
by hand while an outcome is unresolved.

An interruption before the swap — during download, verification, or staging —
touches nothing under `addons/godot_ai/`; start the update again from the
dock. After the swap, the outcome is one of the three marker states:

- **`success`** — the live tree matched the signed inventory. The previous
  add-on stays in `addons/.godot_ai_update/backup/<old version>/` until the
  next successful update replaces it.
- **`rolled_back`** — the live tree did not match. It was moved to
  `addons/.godot_ai_update/quarantine/` and the backup was renamed back into
  place, so the editor is running the previous version; the dock shows the
  reason.
- **`repair_required`** — the live tree did not match and no backup was
  available. The plugin stays inactive and the dock prints the exact paths.
  Close Godot, preserve the project and the full error, and either restore
  `addons/godot_ai/` from version control or use the closed-editor installer
  below.

If v4 is installed but one client is stale, reopen only that client. The
server does not wait for a global client-restart confirmation.

Release engineering retains a closed-editor `script/v4-release install`
interface that performs the same verify, stage, swap sequence from outside a
running editor, for qualification and for recovery. It is not the normal user
migration path and should not be copied into end-user instructions.

## Security boundary

The bridge preserves the existing RSA trust anchor across the major update.
The outer v3 signature prevents an altered capsule from executing; the inner
v4 signature binds repository, channel, tag, version, source commit, canonical
archive hash, and complete file inventory, and is checked inside the editor by
the same installer every v4 update uses. The private key exists only in the
`release-signing` GitHub environment; its public half is embedded in the
plugin.

This does not defend against:

- compromise of the signing key, the signing environment, the repository, or
  GitHub itself;
- power or storage loss in the instant between the two renames — the backup
  and the marker make that a visible, recoverable state, not a silent one, and
  that is the whole guarantee;
- malicious code already running as the same user, or an administrator; or
- two editors on the same project racing past the lock's process check.

GitHub release notes are mutable and are not a trust anchor. The required
reviewer on the `release-publish` environment is the approval, and the
public-key fingerprint plus the six release-asset hashes are recorded in the
publication receipt artifact. The signing key and the same GitHub owner account
are the trust roots. Public migration remains closed until the exact promoted
bytes have passed qualification and that review.
