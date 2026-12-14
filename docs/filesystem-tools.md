# Files, imports and recovery

[Godot AI tool reference](TOOLS.md)

## Import settings

`filesystem_manage(op="import_get", params={"path":"res://art/icon.png"})` reads one already-imported asset's importer,
current options, stored Variant types, writable option names, sidecar revision,
and native import validity. `import_set(path, options, reimport=True,
expected_revision="")` patches existing scalar options and optionally reimports.
Pass the revision from `import_get` to reject stale edits. Busy imports/scans and
stale revisions refuse before writing. File writes are not undoable; restore the
prior options and reimport to revert. ConfigFile preserves other sections and
UIDs while normalizing text formatting. Windows replacement retains a recovery
backup until commit or restoration; this is not crash-atomic.

Validation reports `schema_source=stored_import_config`: stored keys and scalar
types are available, but built-in importer enum/range schemas are not exposed to
GDScript. Unknown keys, complex/nil options, importer switching and `_subresources`
writes are unsupported. Subresource values remain readable. Godot's public
`EditorImportPlugin.append_import_external_resource` requires an import already
in progress; it cannot switch an arbitrary asset's importer. These remaining
parts of #1166 need a supported schema/importer-selection API.

Results distinguish `settings_committed`, `import_attempted`, `import_pending`
and `import_valid` (null when native status is unknown). A native import failure
after a successful settings write is an error with committed outcome metadata.
Some native importers (WAV in Godot 4.7) return OK despite load/save errors and
leave native validity true. `import_succeeded` therefore also requires no errors
captured during the import. `import_diagnostics` includes up to 20 recent editor
diagnostics, with message text capped at 2,048 characters, and
`import_error_count` counts all captured errors. `diagnostics_scope` is
`editor_during_reimport`: background errors may be unrelated to the requested
asset. A failure leaves `import_pending=True`; do not blindly retry.
With `reimport=False`, native validity describes the previous import and
`import_pending=True`. Imports are synchronous and may exceed the 120-second
command budget; a timeout cannot cancel native work. Inspect current settings
and editor state before retrying.

## Reimport assets

For batch `reimport`, `failed_imports` contains paths with false/unknown native
validity. Valid paths become `unconfirmed_imports` if any editor errors occurred
during the batch, since errors cannot reliably be attributed to individual assets.
Only confirmed paths are listed in `reimported`; `import_status` preserves the
native validity reported for every requested imported path.

`filesystem_manage(op="reimport")` is intended for imported assets such as textures,
models, and audio. Godot scripts (`.gd`) are not imported resources: a successful
`.gd` entry only refreshes its editor filesystem cache entry and does not prove the
script was parsed or diagnostics were produced. Use `script_patch` or
`script_create` to save scripts and receive fresh diagnostics.

## Scan the project

`filesystem_manage(op="scan")` coalesces concurrent callers and waits for native
scan completion, including script registration. Joining an existing scan, or an
uncertain native start, may require additional full scanning to include files
present when the request began. `was_already_scanning=true` identifies a joined operation.
Completion covers that operation; another editor listener may start later work.
A caller that reaches the 28-second wait limit receives `scan_completed=false`
and `scan_settle="timeout"`. Native work remains owned until its completion,
so a caller timeout does not permit overlapping plugin replacement.

## Move, rename and remove

`filesystem_manage(op="move"|"rename"|"remove")` performs bounded,
fail-closed resource-group mutations. Moves carry `.uid`/`.import` sidecars and
preserve verified UID references; they refuse literal-path dependencies,
project-setting references, affected open scene tabs and missing destination
parents. Automatic dependency rewriting is not supported.

Remove defaults to OS trash. `force=true` permits known dangling references,
not unknown ownership. `permanent=true` supports files only; permanent directory
removal is refused. None of these operations participates in editor undo.
Call directly rather than through `batch_execute`. Directory mutations return
`scan_required=true`; follow with `filesystem_manage(op="scan")` to refresh the
editor tree.

If a required fixup fails, check `data.outcome` (`unchanged`,
`rolled_back` or `partial`) and actual affected/unrestored paths. A partial result
has `retry_safe=false`; inspect it before taking further action. File and sidecar
moves attempt rollback on failure, but multi-file disk operations and separate
OS trash calls are not claimed to be atomic against crashes or external writers.

## Dependency checks

Discovery includes literal relative, `res://` and `uid://` references in `.gd`, `.cs`, `.gdshader`,
`.gdshaderinc`, `.tscn` and `.tres` owners. Binary `.res`/`.scn` owners are
checked through Godot's resource dependency records, and those whose payload
is at most 256 KiB, after expanding a compressed container, are also scanned
for exact serialized path/UID bytes. Serialized strings in larger binary
owners that are not engine dependencies remain outside static discovery, like
computed runtime paths. A script or text resource over 256 KiB is searched in
pieces for each affected file's name and `uid://` text; one that contains
neither is skipped, and one that contains either (or an affected name that is
not ASCII) refuses the operation with `DISCOVERY_OWNER_TOO_LARGE`. Such a file
written within the last three seconds returns `DISCOVERY_CHANGED`; retry.
Discovery does not lock files. It re-reads the files it inspected before the
change, which catches most saves made while it runs, but it can miss one
that lands after a file's re-read or at the instant of the change. Only the
oversized scripts and text resources above get a last size and modified-time
check with nothing in between, and that check cannot see a write that
restores the modified time.

A mutation path that is itself linked is refused with `INVALID_PARAMS`
(`MUTATION_LINKED_PATH`), including when `force=true`. Engine metadata, VCS
internals and the loaded plugin implementation are excluded. Hidden folders and
folders holding a `.gdignore`, which Godot neither imports nor tracks, are left
out of discovery unless they hold or lie inside the mutation path; their
entries do not count toward the entry budget and links inside them do not
refuse the operation.

## Discovery limits

Discovery yields between bounded work units and refuses operations
exceeding 10,000 folders, scripts, scenes, resources and affected files (assets
and sidecars elsewhere do not count), 50,000 project entries of any kind, 256
affected resources, 256 KiB per inspected
target/small-owner file or 64 MiB of inspected bytes, including revalidation.
A project whose first listing is still running after 10 seconds is refused
then, rather than at the 25-second deadline; the deadline can still expire,
during the listing or after it, with `DISCOVERY_EXPIRED`. The two entry limits
and the slow first listing return `DISCOVERY_ENTRY_LIMIT`, name the top-level
folder (or the project root) holding the most entries listed so far, and
suggest a `.gdignore` for folders without game resources.
Larger scripts and text resources that name no affected file do not count
toward those byte limits.

## Error codes

Unreadable metadata, discovery deadline/cancellation, discovery budgets, a link met in
the project walk, entries changing during discovery and a UID the cache does
not resolve return `FILESYSTEM_DISCOVERY_FAILED`, with `data.sub_code` naming
which: `DISCOVERY_EXPIRED`, `DISCOVERY_CANCELLED`, `DISCOVERY_ENTRY_LIMIT`,
`DISCOVERY_BYTE_LIMIT`, `DISCOVERY_OWNER_TOO_LARGE`,
`DISCOVERY_DIRECTORY_UNREADABLE`, `DISCOVERY_OWNER_UNREADABLE`,
`DISCOVERY_BINARY_UNREADABLE`, `DISCOVERY_LINKED_ENTRY`, `DISCOVERY_CHANGED`,
`DISCOVERY_UID_UNRESOLVED` or `DISCOVERY_UID_UNKNOWN`. The two UID refusals
also return `data.uid`, `data.target` and the referencing `data.owner`;
`DISCOVERY_UID_UNRESOLVED` adds `data.mapped_path`, the file the editor has
that UID registered to, and `DISCOVERY_UID_UNKNOWN` means the editor has no
record of it. A cancelled request's response is never
delivered, so callers do not see `DISCOVERY_CANCELLED`; it exists for the
discovery job itself. Semantic refusals remain `INVALID_PARAMS`, with
`data.sub_code` naming the refusal: `MUTATION_DIRECT_CALL_REQUIRED`,
`MUTATION_BUSY`, `MUTATION_PROTECTED_PATH`, `MUTATION_SIDECAR_PATH`,
`MUTATION_INVALID_NEW_NAME`, `MUTATION_SELF_OR_SUBTREE`,
`MUTATION_DESTINATION_PARENT_MISSING`,
`MUTATION_PERMANENT_DIRECTORY_UNSUPPORTED`, `MUTATION_LINKED_PATH`,
`MUTATION_LINK_INSPECTION_UNAVAILABLE`, `MUTATION_SOURCE_EXCLUDED`,
`MUTATION_TARGET_LIMIT`, `MUTATION_STILL_REFERENCED`,
`MUTATION_DESTINATION_EXISTS`, `MUTATION_PROJECT_SETTING_REFERENCE`,
`MUTATION_SCENE_OPEN`, `MUTATION_UID_NOT_AUTHORITATIVE` (with `data.uid`,
`data.target` and `data.mapped_path`) or `MUTATION_UID_UNKNOWN` (with
`data.uid` and `data.target`). A move blocked by
a literal-path owner returns `MUTATION_PATH_REWRITE_<KIND>` for the first
blocking reference, and each such entry in `referenced_by[].references` has a
lowercase `via` naming the same kind: `ext_resource` (`ext_resource` header
without the target's UID), `resource_string` (other string in a
`.tscn`/`.tres`), `script_literal`, `shader_literal`, `relative_literal`,
`binary_resource` or `oversized_binary` (dependency records of a binary owner
too large to read). The sub-code suffix is the same word in uppercase. A
reference whose kind is missing or unknown returns the defensive fallback
`MUTATION_PATH_REWRITE_UNCLASSIFIED`.
