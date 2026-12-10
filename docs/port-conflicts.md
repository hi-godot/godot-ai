# The HTTP port is in use by another process

Godot AI's local Python backend listens on HTTP port `8642` by default; its
authenticated editor WebSocket listens on `9500`. Earlier versions used
`8000`, which Django, `python -m http.server` and many other development
servers also use by default. An install set up with an earlier version keeps
its port.

When a foreign process owns either port, Godot AI does not kill or reuse it.
The dock reports the conflict and suggests free replacements, for example:

> Port 8642 is in use by an incompatible server. Choose both ports below,
> click Apply and Restart Server, then Configure your AI clients to use the new
> pair.

This guide covers that foreign-process case. If the dock identifies a stale
Godot AI process that it can prove belongs to the same local account, use the
dock's recovery action instead.

## 1. Choose free ports

The plugin needs both an HTTP port and a WebSocket port. The conflict message
suggests values checked by the plugin (for example `8001` and `9501`). On
Windows the check also excludes Hyper-V, WSL2, and Docker reserved ranges.

Move only the occupied port if the other one is free. Moving both is often
simpler when another tool owns the same pair.

## 2. Apply the ports in the dock

1. In the conflict panel, choose distinct HTTP and WebSocket ports.
2. Click **Apply and Restart Server**. The plugin saves the effective pair and
   reloads, which restarts its server on the new ports.
3. Reconfigure your clients as described below.

For manual changes in **Editor → Editor Settings**, a migrated installation's
`godot_ai/v4_endpoint_ports` Dictionary takes precedence over the legacy
`godot_ai/http_port` and `godot_ai/ws_port` settings. Set its `http_port` and
`ws_port` entries to distinct integers between `1024` and `65535`. Without that
override, edit the two legacy settings instead. Then reload the plugin.

These are Editor Settings, not Project Settings. They apply to every project
opened by that Godot editor installation.

## 3. Reconfigure every MCP client

V4 clients do not persist a backend URL or bearer token. Every supported
client launches the `godot-ai attach` stdio bridge, which obtains and rotates
private local capabilities at runtime. The generated command still includes
both port numbers, so a port change requires regeneration.

Open **Clients & Tools** to rewrite existing client entries with the
current exact package version, HTTP and WebSocket ports, excluded
domains, and telemetry preference. Use the button on each client's row to
update the entry. Click **Reconfigure** if nothing runs on the old port.
If another editor is using the old port, click **Use With This Editor**
instead to move the client away from that editor.

If you maintain an attach entry by hand, change the values after `--port` and
`--ws-port`. Its relevant argv should look like:

```text
godot-ai attach --port 8001 --ws-port 9501
```

Do not replace it with `http://127.0.0.1:8001/mcp`. A persistent bare URL
cannot carry the rotating private capability and is rejected by v4.

## Reverting

After the foreign process is gone, restore your previous effective pair using
the manual settings described above, reload the plugin, and run **Configure
all** again. Editing legacy keys alone does not change an existing v4 pair.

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
3. Delete the redirected folder the dock named,
   `%LOCALAPPDATA%\Packages\<package>\LocalCache\Local\godot-ai`.
4. Start the client again, and click **Reload Plugin** in the dock (or
   restart Godot). Either may start first.

Once the shared folder exists, Windows lets processes inside the package
write to it, so the private copy is not recreated. This was observed on
Windows 11; see [#1279](https://github.com/hi-godot/godot-ai/issues/1279).
