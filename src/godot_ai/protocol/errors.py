"""Structured error codes for the Godot AI protocol."""

from enum import StrEnum


class ErrorCode(StrEnum):
    # Kept for Python API compatibility; missing pinned sessions now emit
    # PLUGIN_DISCONNECTED with data.reason == "session_not_found".
    SESSION_NOT_FOUND = "SESSION_NOT_FOUND"
    EDITED_SCENE_MISMATCH = "EDITED_SCENE_MISMATCH"
    EDITOR_NOT_READY = "EDITOR_NOT_READY"
    INVALID_PARAMS = "INVALID_PARAMS"
    PLUGIN_DISCONNECTED = "PLUGIN_DISCONNECTED"
    # Emitted when a dispatched call lacks a usable backend or editor response.
    # Automatic replay is forbidden because the operation may have completed.
    TRANSPORT_OUTCOME_UNKNOWN = "TRANSPORT_OUTCOME_UNKNOWN"
    # Python editor bridge exhausted its bounded pending-command capacity.
    TRANSPORT_OVERLOADED = "TRANSPORT_OVERLOADED"
    # Emitted by attach when package/protocol drift cannot be repaired inside
    # the running upstream MCP session.
    NEW_CLIENT_SESSION_REQUIRED = "NEW_CLIENT_SESSION_REQUIRED"
    # Python-originated attach startup failures. Mirrored in GDScript as
    # public registry constants even though the plugin has no emit path.
    ATTACH_LOCK_TIMEOUT = "ATTACH_LOCK_TIMEOUT"
    ATTACH_LOCK_ERROR = "ATTACH_LOCK_ERROR"
    ATTACH_RUNTIME_DIR_ERROR = "ATTACH_RUNTIME_DIR_ERROR"
    PORT_OCCUPIED = "PORT_OCCUPIED"
    BACKEND_START_FAILED = "BACKEND_START_FAILED"
    BACKEND_START_TIMEOUT = "BACKEND_START_TIMEOUT"
    UNKNOWN_COMMAND = "UNKNOWN_COMMAND"
    INTERNAL_ERROR = "INTERNAL_ERROR"
    DEFERRED_TIMEOUT = "DEFERRED_TIMEOUT"
    # #1120: filesystem mutation discovery failed before any disk effect
    # (deadline/cancellation, entry/byte limits, unreadable owner metadata, a
    # linked entry in the project walk, entries changing mid-discovery, or a
    # UID the cache does not resolve). Kept separate from INVALID_PARAMS so
    # callers can distinguish an environmental discovery failure from a bad
    # filesystem_manage request. ``error.data.sub_code`` carries a
    # FilesystemDiscoverySubCode naming the refusal path.
    FILESYSTEM_DISCOVERY_FAILED = "FILESYSTEM_DISCOVERY_FAILED"
    # A test run aborted at its between-test ceiling before finishing;
    # error.data carries the partial summary and get_test_results keeps the
    # partial results. Keep in sync with utils/error_codes.gd.
    TEST_RUN_TIMEOUT = "TEST_RUN_TIMEOUT"
    # game_eval failure codes (#490): distinguish a compile/parse failure
    # or a runtime error from the generic 10s timeout so agents get a fast,
    # actionable reply. Keep in sync with utils/error_codes.gd.
    EVAL_COMPILE_ERROR = "EVAL_COMPILE_ERROR"
    EVAL_RUNTIME_ERROR = "EVAL_RUNTIME_ERROR"
    # #518/#859: the play session is up but the game cannot service evals: the
    # autoload did not register within the readiness wait, its main-loop beacon
    # is stale, or its debugger session closed mid-eval. Carved out of
    # INTERNAL_ERROR so these fast, caller-actionable failures do not burn the
    # opaque 10s eval backstop. Keep in sync with utils/error_codes.gd.
    EVAL_GAME_NOT_READY = "EVAL_GAME_NOT_READY"
    # #518: the eval genuinely never finished inside the timeout ladder (hung
    # await caught by the game-side 8s deadline, or no game reply at all by the
    # editor-side 10s backstop). Carved out of INTERNAL_ERROR so the "eval code
    # never finished" failure stops reading as an internal fault. Keep in sync
    # with utils/error_codes.gd.
    EVAL_HUNG = "EVAL_HUNG"
    # #518: the eval finished but its serialized result exceeds what the
    # debugger + WebSocket pipeline can carry (the debugger TCP peer silently
    # drops messages over ~8 MiB, which previously surfaced as a phantom 10s
    # "hang"). Keep in sync with utils/error_codes.gd.
    EVAL_RESULT_TOO_LARGE = "EVAL_RESULT_TOO_LARGE"
    # #777: a game-side request (currently editor_screenshot source="game")
    # reached a live game helper but no reply came back before the editor-side
    # timer fired (backgrounded window with a frozen main loop and nothing
    # rendered to fall back on, a blocked main thread, or a helper that died
    # mid-run). Top-level code — the editor gates already passed, so this is
    # not an EDITOR_NOT_READY sub-state. Keep in sync with
    # utils/error_codes.gd.
    GAME_HELPER_TIMEOUT = "GAME_HELPER_TIMEOUT"
    ## audit-v2 #21 (issue #365): finer-grained codes carved out of the
    ## 471 INVALID_PARAMS sites so agents can distinguish recoverable
    ## input errors from structural ones. INVALID_PARAMS stays for
    ## genuinely catch-all input errors that don't fit any of the
    ## buckets below. See plugin/.../error_codes.gd for the full
    ## taxonomy comment.
    NODE_NOT_FOUND = "NODE_NOT_FOUND"
    RESOURCE_NOT_FOUND = "RESOURCE_NOT_FOUND"
    PROPERTY_NOT_ON_CLASS = "PROPERTY_NOT_ON_CLASS"
    VALUE_OUT_OF_RANGE = "VALUE_OUT_OF_RANGE"
    WRONG_TYPE = "WRONG_TYPE"
    MISSING_REQUIRED_PARAM = "MISSING_REQUIRED_PARAM"
    CUSTOM_TOOL_NOT_UNDOABLE = "CUSTOM_TOOL_NOT_UNDOABLE"
    CUSTOM_TOOL_DISABLED = "CUSTOM_TOOL_DISABLED"


class EditorNotReadySubCode(StrEnum):
    """#651 stage 1: sub-codes carried in ``error.data.sub_code`` on
    EDITOR_NOT_READY errors.

    Never emitted as a top-level ``error.code`` — existing callers and
    dashboards key on EDITOR_NOT_READY, so the top-level code is frozen.
    Each value names the concrete editor state at rejection time, limited
    to what EditorInterface/EditorFileSystem report deterministically.
    Undetectable busy states (script compilation, resource reload, modal
    dialogs) intentionally have no sub-code — a bare EDITOR_NOT_READY with
    no ``data.sub_code`` is the honest fallback, not a guessed label.
    Keep in sync with utils/error_codes.gd ``SUB_*`` constants — enforced
    by tests/unit/test_editor_not_ready_hint_contract.py.
    """

    EDITOR_IMPORTING = "EDITOR_IMPORTING"
    EDITOR_PLAYING = "EDITOR_PLAYING"
    EDITOR_NO_SCENE = "EDITOR_NO_SCENE"
    EDITOR_GAME_NOT_RUNNING = "EDITOR_GAME_NOT_RUNNING"
    EDITOR_VIEWPORT_UNAVAILABLE = "EDITOR_VIEWPORT_UNAVAILABLE"
    EDITOR_VIEWPORT_NOT_3D = "EDITOR_VIEWPORT_NOT_3D"
    EDITOR_VIEWPORT_EMPTY = "EDITOR_VIEWPORT_EMPTY"
    EDITOR_UNAVAILABLE = "EDITOR_UNAVAILABLE"
    # Emitted plugin-side by the exclusive-run transport servicing path: a
    # command arrived while a synchronous test run held the editor main
    # thread and was rejected (retryable) instead of buffered.
    EDITOR_TEST_RUNNING = "EDITOR_TEST_RUNNING"


class FilesystemDiscoverySubCode(StrEnum):
    """#1120: sub-codes carried in ``error.data.sub_code`` on
    FILESYSTEM_DISCOVERY_FAILED errors.

    Never emitted as a top-level ``error.code``. Each value names one refusal
    path in ``handlers/filesystem_mutation.gd`` and carries no path, name or
    size, so telemetry can count them. Keep in sync with the
    ``DISCOVERY_SUB_*`` constants in utils/error_codes.gd — enforced by
    tests/unit/test_filesystem_discovery_sub_codes.py.
    """

    DISCOVERY_EXPIRED = "DISCOVERY_EXPIRED"
    # Local to the plugin job: a cancelled job's result is never delivered,
    # so this value does not reach callers or telemetry.
    DISCOVERY_CANCELLED = "DISCOVERY_CANCELLED"
    DISCOVERY_ENTRY_LIMIT = "DISCOVERY_ENTRY_LIMIT"
    DISCOVERY_BYTE_LIMIT = "DISCOVERY_BYTE_LIMIT"
    DISCOVERY_OWNER_TOO_LARGE = "DISCOVERY_OWNER_TOO_LARGE"
    DISCOVERY_DIRECTORY_UNREADABLE = "DISCOVERY_DIRECTORY_UNREADABLE"
    DISCOVERY_OWNER_UNREADABLE = "DISCOVERY_OWNER_UNREADABLE"
    DISCOVERY_BINARY_UNREADABLE = "DISCOVERY_BINARY_UNREADABLE"
    DISCOVERY_LINKED_ENTRY = "DISCOVERY_LINKED_ENTRY"
    DISCOVERY_CHANGED = "DISCOVERY_CHANGED"
    DISCOVERY_UID_UNRESOLVED = "DISCOVERY_UID_UNRESOLVED"
    DISCOVERY_UID_UNKNOWN = "DISCOVERY_UID_UNKNOWN"


class GameNotReadySubCode(StrEnum):
    """Sub-codes carried in ``error.data.sub_code`` on EVAL_GAME_NOT_READY.

    The top-level code stays EVAL_GAME_NOT_READY. Each sub-code names the
    game state that stopped a game-side request, so telemetry can separate a
    game parked at a debugger break from one that stopped, is still starting,
    or has a stalled main loop. Keep in sync with
    utils/error_codes.gd GAME_NOT_READY_SUB_* — enforced by
    tests/unit/test_game_not_ready_sub_codes.py.
    """

    GAME_NOT_READY_NO_RUN = "GAME_NOT_READY_NO_RUN"
    GAME_NOT_READY_RUN_ENDED = "GAME_NOT_READY_RUN_ENDED"
    GAME_NOT_READY_RUN_CHANGED = "GAME_NOT_READY_RUN_CHANGED"
    GAME_NOT_READY_SESSION_GONE = "GAME_NOT_READY_SESSION_GONE"
    GAME_NOT_READY_LAUNCHING = "GAME_NOT_READY_LAUNCHING"
    GAME_NOT_READY_NOT_LIVE = "GAME_NOT_READY_NOT_LIVE"
    GAME_NOT_READY_BREAK = "GAME_NOT_READY_BREAK"
    GAME_NOT_READY_NO_HELPER = "GAME_NOT_READY_NO_HELPER"
    GAME_NOT_READY_LIVENESS_TIMEOUT = "GAME_NOT_READY_LIVENESS_TIMEOUT"
    GAME_NOT_READY_LOOP_STALLED = "GAME_NOT_READY_LOOP_STALLED"


class GameFailureSubCode(StrEnum):
    """Additional INTERNAL_ERROR causes for game commands and capture."""

    GAME_COMMAND_TIMEOUT = "GAME_COMMAND_TIMEOUT"
    GAME_CONTROL_TIMEOUT = "GAME_CONTROL_TIMEOUT"
    GAME_REPORTED_ERROR = "GAME_REPORTED_ERROR"
    GAME_CONTROL_UNAVAILABLE = "GAME_CONTROL_UNAVAILABLE"
    GAME_CONTROL_VERIFICATION_FAILED = "GAME_CONTROL_VERIFICATION_FAILED"


class FilesystemMutationSubCode(StrEnum):
    """#1120: sub-codes carried in ``error.data.sub_code`` on the INVALID_PARAMS
    refusals of ``filesystem_manage`` move/rename/remove.

    The top-level code stays INVALID_PARAMS so failure history compares across
    versions; the sub-code names which refusal path in
    ``handlers/filesystem_mutation.gd`` fired. No value carries a path, name or
    size, so telemetry can count them, for ``filesystem_manage`` only. The
    ``MUTATION_PATH_REWRITE_*`` values all mean "Move requires dependency path
    rewrites" and name the kind of the first literal-path reference that
    blocked the move. Keep in sync with the ``MUTATION_SUB_*`` constants in
    utils/error_codes.gd — enforced by
    tests/unit/test_filesystem_mutation_sub_codes.py.
    """

    MUTATION_DIRECT_CALL_REQUIRED = "MUTATION_DIRECT_CALL_REQUIRED"
    MUTATION_BUSY = "MUTATION_BUSY"
    MUTATION_PROTECTED_PATH = "MUTATION_PROTECTED_PATH"
    MUTATION_SIDECAR_PATH = "MUTATION_SIDECAR_PATH"
    MUTATION_INVALID_NEW_NAME = "MUTATION_INVALID_NEW_NAME"
    MUTATION_SELF_OR_SUBTREE = "MUTATION_SELF_OR_SUBTREE"
    MUTATION_DESTINATION_PARENT_MISSING = "MUTATION_DESTINATION_PARENT_MISSING"
    MUTATION_PERMANENT_DIRECTORY_UNSUPPORTED = "MUTATION_PERMANENT_DIRECTORY_UNSUPPORTED"
    MUTATION_LINKED_PATH = "MUTATION_LINKED_PATH"
    MUTATION_LINK_INSPECTION_UNAVAILABLE = "MUTATION_LINK_INSPECTION_UNAVAILABLE"
    MUTATION_SOURCE_EXCLUDED = "MUTATION_SOURCE_EXCLUDED"
    MUTATION_TARGET_LIMIT = "MUTATION_TARGET_LIMIT"
    MUTATION_STILL_REFERENCED = "MUTATION_STILL_REFERENCED"
    MUTATION_PATH_REWRITE_EXT_RESOURCE = "MUTATION_PATH_REWRITE_EXT_RESOURCE"
    MUTATION_PATH_REWRITE_RESOURCE_STRING = "MUTATION_PATH_REWRITE_RESOURCE_STRING"
    MUTATION_PATH_REWRITE_SCRIPT_LITERAL = "MUTATION_PATH_REWRITE_SCRIPT_LITERAL"
    MUTATION_PATH_REWRITE_SHADER_LITERAL = "MUTATION_PATH_REWRITE_SHADER_LITERAL"
    MUTATION_PATH_REWRITE_RELATIVE_LITERAL = "MUTATION_PATH_REWRITE_RELATIVE_LITERAL"
    MUTATION_PATH_REWRITE_BINARY_RESOURCE = "MUTATION_PATH_REWRITE_BINARY_RESOURCE"
    MUTATION_PATH_REWRITE_OVERSIZED_BINARY = "MUTATION_PATH_REWRITE_OVERSIZED_BINARY"
    MUTATION_PATH_REWRITE_UNCLASSIFIED = "MUTATION_PATH_REWRITE_UNCLASSIFIED"
    MUTATION_DESTINATION_EXISTS = "MUTATION_DESTINATION_EXISTS"
    MUTATION_PROJECT_SETTING_REFERENCE = "MUTATION_PROJECT_SETTING_REFERENCE"
    MUTATION_SCENE_OPEN = "MUTATION_SCENE_OPEN"
    MUTATION_UID_NOT_AUTHORITATIVE = "MUTATION_UID_NOT_AUTHORITATIVE"
    MUTATION_UID_UNKNOWN = "MUTATION_UID_UNKNOWN"


class InvalidParamsSubCode(StrEnum):
    """Why the server refused a call's ``params`` before running the op.

    Carried in ``error.data.sub_code`` on INVALID_PARAMS from any tool. No
    value holds a parameter name or value.
    """

    PARAMS_UNKNOWN_OP = "PARAMS_UNKNOWN_OP"
    PARAMS_NOT_OBJECT = "PARAMS_NOT_OBJECT"
    PARAMS_BAD_JSON = "PARAMS_BAD_JSON"
    PARAMS_WRONG_TYPE = "PARAMS_WRONG_TYPE"
    PARAMS_UNEXPECTED = "PARAMS_UNEXPECTED"
    PARAMS_MISSING = "PARAMS_MISSING"
    PARAMS_REJECTED = "PARAMS_REJECTED"
    PARAMS_NON_FINITE = "PARAMS_NON_FINITE"


class InputSequenceSubCode(StrEnum):
    """Which rule an ``input_sequence`` timeline broke (INVALID_PARAMS)."""

    SEQUENCE_EMPTY = "SEQUENCE_EMPTY"
    SEQUENCE_ACTION_MISSING = "SEQUENCE_ACTION_MISSING"
    SEQUENCE_ORDER = "SEQUENCE_ORDER"
    SEQUENCE_LIMIT = "SEQUENCE_LIMIT"
    SEQUENCE_VALUE = "SEQUENCE_VALUE"


class ScriptPatchSubCode(StrEnum):
    """Why ``script_patch`` or ``shader_patch`` could not place its edit.

    Synced with the ``PATCH_SUB_*`` constants in utils/error_codes.gd by
    tests/unit/test_invalid_params_sub_codes.py.
    """

    PATCH_TEXT_NOT_FOUND = "PATCH_TEXT_NOT_FOUND"
    PATCH_TEXT_WHITESPACE = "PATCH_TEXT_WHITESPACE"
    PATCH_TEXT_ALREADY_APPLIED = "PATCH_TEXT_ALREADY_APPLIED"
    PATCH_TEXT_AMBIGUOUS = "PATCH_TEXT_AMBIGUOUS"


class TestRunSubCode(StrEnum):
    """Why ``test_run`` found no suite to run (INVALID_PARAMS).

    Synced with the ``TEST_SUB_*`` constants in utils/error_codes.gd by
    tests/unit/test_invalid_params_sub_codes.py.
    """

    __test__ = False  # not a pytest class

    TEST_SUITE_UNKNOWN = "TEST_SUITE_UNKNOWN"
    TEST_SUITE_FILE_NAME = "TEST_SUITE_FILE_NAME"
    TEST_SUITE_NONE_FOUND = "TEST_SUITE_NONE_FOUND"


class EditorTransportSubCode(StrEnum):
    EDITOR_DISCONNECTED = "EDITOR_DISCONNECTED"
    MALFORMED_EDITOR_RESPONSE = "MALFORMED_EDITOR_RESPONSE"


class EditorTransportError(ConnectionError):
    def __init__(self, sub_code: EditorTransportSubCode, message: str):
        self.sub_code = sub_code
        super().__init__(message)
