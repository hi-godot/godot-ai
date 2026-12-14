# Linux troubleshooting

Startup problems specific to Linux desktops, sandboxes, and directory
permissions. For client setup, see
[client configuration](client-configuration.md).

## Bazzite / Fedora Atomic

Godot AI 4.0.3+ handles the standard root-owned `/home → /var/home` link
automatically. If 4.0.2 or earlier stalls at `Last pending: capability_record`,
update Godot AI. If you need to stay on that version, close Godot and your
MCP client and run these commands as your normal user.

```bash
export GODOT_AI_CAPABILITY_DIR="$(realpath -m "${XDG_CONFIG_HOME:-$HOME/.config}/godot-ai/capabilities")"
install -d -m 700 -- "$GODOT_AI_CAPABILITY_DIR"
```

Start both apps from that terminal so they share the same directory.
Keep credentials out of client settings. Never change system directory permissions.

## Steam, Flatpak, and directory permissions

With a shared home directory, try the default setup first. Check that the
backend launcher is available inside the sandbox. Process ownership checks
use `/proc` in the editor's namespace. On versions after 4.2.3 a sandbox
can accept unmapped owners above the home directory only under restricted
conditions. In versions 4.0.3 through 4.2.3 an unmapped owner can still
block startup. Try the [per-app directory](#flatpak-the-per-app-runtime-directory)
or [verify a shared path](#choose-and-verify-a-shared-location).

If `listener_tools_missing` appears, restore `/proc` access inside the editor
environment or install `lsof` or `iproute2` there and retry. Group or other
write access normally disqualifies an ancestor. Root-owned sticky system
temporary directories (`/tmp`, `/private/tmp` and `/var/tmp`) are exceptions.
Keep the capability directory itself private with mode `0700`.

## Flatpak: the per-app runtime directory

Flatpak shares one private directory per app with the host:
`$XDG_RUNTIME_DIR/app/<app-id>`. It belongs to your user with mode `0700`, it
has the same path inside and outside the sandbox, and every ancestor passes
Godot AI's ownership checks in both views. It needs no extra filesystem
permission. For the Flathub Godot build:

```sh
flatpak override --user org.godotengine.Godot \
  --env=GODOT_AI_CAPABILITY_DIR="$XDG_RUNTIME_DIR/app/org.godotengine.Godot/godot-ai/capabilities"
```

Give the outside AI client the same value as described under
[Configure both launch environments](#configure-both-launch-environments).
Flatpak creates the directory when the app starts, so start Godot before the
client. `flatpak override --user --show org.godotengine.Godot` lists what is
set.

## Client configuration from a restricted Flatpak sandbox

If the editor has a private home, **Configure** and **Remove** refuse to
write settings invisible to host clients. Grant access to the client
directories and the credential directory. For Cursor and VS Code use

```sh
flatpak override --user org.godotengine.Godot \
  --filesystem=~/.cursor \
  --filesystem=xdg-config/Code \
  --filesystem=xdg-config/godot-ai:create
```

`--filesystem=xdg-config` on its own covers the credentials and every client
that keeps its settings under `~/.config`. Flatpak mounts a granted directory
only if it exists when Godot starts, so start the client once first, or add
`:create` as on the last line. Grant the directory, not the settings file: a
grant for the file alone can be read but not replaced. Restart Godot after
changing an override. `flatpak override --user --show org.godotengine.Godot`
lists what is set.

Godot also has to see the launcher the entry names. A restricted sandbox does
not see `uvx` in your home directory, and Configure then reports that no
launcher was found
([client configuration](client-configuration.md#linux-flatpak-editors-and-flatpak-clients)).

Or leave the sandbox as it is and add the entry by hand. The client row's
**Run this manually** panel in the dock shows it whenever Godot can see a
launcher, and
[the remote-agent recipe](client-configuration.md#agents-on-another-machine-or-in-a-container)
shows the command otherwise. Put it in the client's own settings file, then
give Godot and the client the per-app runtime directory above, so the
client's bridge finds Godot's credentials.

## Choose and verify a shared location

Outside Flatpak there is no universal replacement directory. Choose a
directory whose backing files are visible to both the sandboxed editor and the
outside AI client. It must be owned by your user and have mode `0700`. Every
existing ancestor must pass Godot AI's ownership and write-permission checks
in both views. A matching path string, a host-only permission check, or an
`XDG_RUNTIME_DIR` variable does not prove shared access.

Create only your chosen private directory beneath a verified parent, as your
normal user. Replace the example path below; it is a placeholder, not a default:

```sh
export GODOT_AI_CAPABILITY_DIR=/absolute/verified/shared/private/godot-ai
install -d -m 700 -- "$GODOT_AI_CAPABILITY_DIR"
```

Do not apply this command to a system directory. If a parent is untrusted or
unmapped in either view, select another verified shared location. Do not repair
that parent with recursive chmod or chown. If no shared location satisfies the
checks, this namespace configuration is unsupported; launch Godot outside that
namespace instead.

For a diagnostic check, use the Python environment containing the same
`godot-ai` version as the backend, once inside the editor's namespace and once
outside in the client environment:

```sh
GODOT_AI_CAPABILITY_DIR=/absolute/verified/shared/private/godot-ai \
  python -c 'from godot_ai.transport.capability import capability_directory; print(capability_directory())'
```

A successful result validates that view's ancestors. It does not prove that
both processes see the same files. It prints a directory path, not credentials.
If `godot_ai` is not importable, use the backend's Python environment rather
than interpreting that import failure as a directory failure.

## Configure both launch environments

Close Godot and the AI client before changing their launch environments.
For Godot's Steam launch options, use your verified path:

```text
env GODOT_AI_CAPABILITY_DIR=/absolute/verified/shared/private/godot-ai %command%
```

Quote the assignment if your selected path contains spaces. The variable must
reach the Godot process inside the runtime, not only a separate host terminal.
The backend launched by Godot inherits it.

Launch the outside AI client with its corresponding verified path:

```sh
env GODOT_AI_CAPABILITY_DIR=/absolute/verified/shared/private/godot-ai your-ai-client
```

Replace `your-ai-client` with its executable. A desktop shortcut does not inherit
an export from an unrelated terminal. For persistent use, configure the variable
in that application's launcher, or in its supported per-server environment for
`godot-ai attach`. Automatic client configuration does not copy the editor's
capability-directory override into every client's environment. If the same
backing directory has different paths inside and outside the namespace, each
side needs its own valid path to those same files.

Start the sandboxed Godot, then connect with the outside client. Ask the client
for `editor_state` and confirm it identifies the intended project/editor.
This checks the authenticated client-to-backend-to-editor connection. A running
backend, matching environment strings, or a directory-validation result alone
does not establish that connection. Do not print or share the capability JSON.

`GODOT_AI_CAPABILITY_DIR` is a POSIX override and is unsupported on Windows.

See the [earlier Linux test matrix](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/steam-capability-directory.md#verification-and-limits)
for sandbox coverage and limits.
