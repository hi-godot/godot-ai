# Another program is using the port

**Do you already have another editor open?** If both editors work, leave their
settings alone. After an update, one editor may temporarily use a different
pair of ports. **Clients & Tools → Use With This Editor** moves only the app
you select. If no pair is available, close an unused editor and retry.

If the dock identifies an incompatible Godot AI server, review the replacement
prompt before stopping it. Choose a different port if another editor needs it.
If Windows shows a packaged client warning, [check the record first](#windows-a-packaged-ai-client-hides-the-record).

## Change the saved ports

For a permanent conflict, choose free, distinct ports in the dock and click
**Apply and Restart Server**. This changes editor settings shared across
projects. Reconfigure only the clients that should follow this editor.
Keep using the authenticated stdio bridge. A saved HTTP URL will fail.


For manual changes in **Editor → Editor Settings**, a migrated installation's
`godot_ai/v4_endpoint_ports` Dictionary takes precedence over the legacy
`godot_ai/http_port` and `godot_ai/ws_port` settings. Set its `http_port` and
`ws_port` entries to distinct integers between `1024` and `65535`. Without that
override, edit the two legacy settings instead. Then reload the plugin.

These are Editor Settings, not Project Settings. They apply to every project
opened by that Godot editor installation.

## Windows: a packaged AI client hides the record

**Symptom.** On Windows the dock reports `Port 8642 held by another process`
although the occupant is the Godot AI server your AI client started. The
editor makes no WebSocket connection attempt, and moving the port does not
help, because the next server the client starts is hidden the same way.

**Cause.** Some AI clients ship as MSIX packages, the Claude desktop app
among them. Windows runs their child processes, including `godot-ai attach`
and the server it starts, inside the package's file-system virtualization.
If such a process is the first to create `%LOCALAPPDATA%\godot-ai`, Windows
puts the folder in the package's private
`%LOCALAPPDATA%\Packages\<package>\LocalCache\Local\godot-ai` instead. The
server publishes its private capability record there, where an editor started
normally cannot see it. Without the record the editor cannot authenticate the
server, so it treats it as a foreign process. Godot AI does not read records
from another location and has no capability-directory override on Windows,
because the record holds a secret.

**What the dock shows.** When the port is held, no readable record exists,
and an entry named `http-<port>.json` exists under
`%LOCALAPPDATA%\Packages\*\LocalCache\Local\godot-ai\capabilities`, the
heading reads `Port 8642 held (packaged client?)`. The panel names the package
folder and the steps below. This is an existence check only: the plugin never
opens that file, never uses its contents, and never follows a link while
looking for it. The check runs only when the probe blocks on an occupied port.

The lookup has limits, so a different heading does not rule this cause out:
it examines at most the first 4096 folders under `Packages`, and a port held by
a Godot AI 3.x server shows the pre-v4 message instead. Conversely, a matching
copy is a clue, not proof: a stale copy can remain while an unrelated process
holds the port. Check the occupant before applying the fix: in PowerShell,
`Get-NetTCPConnection -LocalPort 8642 -State Listen` lists only the listener
on local port 8642, and its `OwningProcess` is the PID to look up in Task
Manager.

**Fix.**

1. Quit the packaged AI client, then wait until nothing listens on the port
   the dock names (for port 8642, `Get-NetTCPConnection -LocalPort 8642 -State
   Listen` reports that no matching connection exists). Its server can outlive the client briefly
   while its idle grace period runs out.
2. Make sure `%LOCALAPPDATA%\godot-ai` exists. Starting Godot normally once
   with the plugin enabled, before the client, creates it; you can also
   create the empty folder yourself.
3. Move the redirected folder the dock named to a private backup location,
   preserving the original `%LOCALAPPDATA%\Packages\<package>\LocalCache\Local\godot-ai` contents.
4. Start the client again, and click **Reload Plugin** in the dock (or
   restart Godot). Either may start first.

Once the shared folder exists, Windows lets processes inside the package
write to it, so the private copy is not recreated. This was observed on
Windows 11; see [#1279](https://github.com/hi-godot/godot-ai/issues/1279).
