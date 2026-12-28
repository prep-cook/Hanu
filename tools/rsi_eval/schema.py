"""Strict schema validation, path containment, and overlay inspection for Hanu Phase 3 eval."""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
from typing import Any

BASE_PROMPT_VERSION = 1
OVERLAY_SCHEMA_VERSION = 1
CASE_SCHEMA_VERSION = 1
PLAN_SCHEMA_VERSION = 1

MAX_OVERLAY_BYTES = 8 * 1024
ADVISORY_OVERLAY_TEXT_BYTES = 2 * 1024
MAX_OVERLAY_RULES = 64
MAX_EVIDENCE_REFS = 64
MAX_EVIDENCE_REF_BYTES = 128
MAX_TASK_BYTES = 64 * 1024
MAX_JSON_DOC_BYTES = 1024 * 1024
MAX_ID_BYTES = 128
MAX_FAMILY_BYTES = 64
MAX_MODEL_ID_BYTES = 256
MAX_TURNS_PER_ARM = 10000
MAX_CHECK_TIMEOUT_S = 600
DEFAULT_CHECK_TIMEOUT_S = 30
MAX_U64 = (1 << 64) - 1
MAX_U32 = (1 << 32) - 1

VALID_ROLES = ("agent", "advisor")
VALID_EFFORTS = ("none", "minimal", "low", "medium", "high", "xhigh", "max")
VALID_CASE_KINDS = ("recorded", "synthetic")
VALID_PRIMARIES = ("task_pass", "prune_prompt_bytes")
VALID_DRIFT_POLICIES = ("stratify", "strict")

_ID_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
_SESSION_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
_DURATION_RE = re.compile(r"^([1-9][0-9]*)([smhdw])$")
_COST_RE = re.compile(r"^([0-9]+)(?:\.([0-9]{1,6}))?$")
_DURATION_UNITS = {"s": 1, "m": 60, "h": 3600, "d": 86400, "w": 7 * 86400}

_UNICODE_SPACE_SEPARATORS = frozenset(
    {0x20, 0xA0, 0x1680, 0x202F, 0x205F, 0x3000} | set(range(0x2000, 0x200B))
)
_UNICODE_WHITESPACE = _UNICODE_SPACE_SEPARATORS | frozenset(
    {9, 10, 11, 12, 13, 0x85, 0x2028, 0x2029}
)


class EvalError(Exception):
    """Base error with machine-readable code."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


class UsageError(EvalError):
    """CLI / plan / case validation failure (exit code 2)."""


class SchemaError(UsageError):
    """Strict JSON schema validation error."""


class SafetyError(SchemaError):
    """Path traversal, escaping symlink, FIFO, or file-containment error."""


class SeedSessionError(EvalError):
    """Seed session sanitization or verification error."""


class ReceiptExistsError(FileExistsError, EvalError):
    """Immutable receipt destination already exists (refuses overwrite)."""

    def __init__(self, path: str | os.PathLike[str]) -> None:
        msg = f"receipt already exists (immutable, refusing overwrite): {path}"
        FileExistsError.__init__(self, msg)
        EvalError.__init__(self, "ReceiptAlreadyExists", msg)


@dataclass(frozen=True)
class OverlayRule:
    id: str
    text: str
    evidence_refs: tuple[str, ...] = ()


@dataclass(frozen=True)
class OverlaySpec:
    version: int
    base_prompt_version: int
    role: str
    rules: tuple[OverlayRule, ...]
    raw_sha256: str
    profile_hash: str
    rule_text_bytes: int
    prompt_bytes: int
    advisory_oversize: bool
    resolved_path: Path | None = None


@dataclass(frozen=True)
class CheckSpec:
    id: str
    rel_path: str | None
    resolved_path: Path | None
    runner_kind: str | None  # "exec" | "python" | "bash" | None
    timeout_s: int = DEFAULT_CHECK_TIMEOUT_S
    broken_reason: str | None = None


@dataclass(frozen=True)
class CaseSource:
    feedback_id: str | None = None
    session_id: str | None = None
    before_node: int | None = None


@dataclass(frozen=True)
class CaseSpec:
    version: int
    id: str
    kind: str
    family: str
    source: CaseSource | None
    case_dir: Path
    initial_state_rel: str
    initial_state_dir: Path
    seed_session_rel: str | None
    seed_session_dir: Path | None
    seed_session_rel_in_initial_state: PurePosixPath | None
    task_rel: str
    task_path: Path
    task_text: str
    task_bytes: bytes
    checks: tuple[CheckSpec, ...]
    pass_policy: str
    case_json_sha256: str


@dataclass(frozen=True)
class ArmSpec:
    label: str
    overlay: str | None
    resolved_overlay_path: Path | None = None
    overlay_spec: OverlaySpec | None = None


@dataclass(frozen=True)
class PlanSpec:
    version: int
    experiment_id: str
    target: str
    role: str
    base_rev: int
    baseline: ArmSpec
    candidate: ArmSpec
    suite: str
    model: str
    effort: str
    mode: str
    primary: str
    target_cases: tuple[str, ...]
    regression_cases: tuple[str, ...]
    pairs_per_case: int
    order: str
    min_target_net_wins: int
    max_regression_losses: int
    max_turns_per_arm: int
    timeout_per_arm: str
    timeout_per_arm_s: int
    max_total_cost_usd: str | None
    max_total_cost_microusd: int | None
    cases_dir: Path
    drift_policy: str
    plan_path: Path
    plan_raw_sha256: str


def is_native_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def is_blank(text: str) -> bool:
    return all(ord(ch) in _UNICODE_WHITESPACE for ch in text)


def valid_id(value: str, *, max_bytes: int = MAX_ID_BYTES) -> bool:
    if not isinstance(value, str):
        return False
    raw = value.encode("utf-8", errors="surrogatepass")
    if len(raw) == 0 or len(raw) > max_bytes:
        return False
    if value in (".", ".."):
        return False
    return _ID_RE.match(value) is not None


def valid_clean_text(value: str, *, allow_multiline: bool = False) -> bool:
    """Validate UTF-8 text without NUL, C0 (except tab/newline when multiline), DEL, or C1."""
    if not isinstance(value, str) or len(value) == 0:
        return False
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        return False
    for ch in value:
        cp = ord(ch)
        if cp == 0:
            return False
        if cp < 0x20:
            if allow_multiline and cp in (0x09, 0x0A):
                continue
            return False
        if 0x7F <= cp <= 0x9F:
            return False
    return True


def valid_model_id(value: str) -> bool:
    if not isinstance(value, str):
        return False
    raw = value.encode("utf-8", errors="surrogatepass")
    if len(raw) == 0 or len(raw) > MAX_MODEL_ID_BYTES:
        return False
    if not valid_clean_text(value, allow_multiline=False):
        return False
    if any(ch.isspace() for ch in value):
        return False
    if value.startswith("/") or value.endswith("/") or "//" in value:
        return False
    return True


def parse_duration_s(text: str) -> int:
    """Parse Hanu duration syntax (`<positive-int>[smhdw]`) into seconds."""
    if not isinstance(text, str):
        raise SchemaError("InvalidDuration", f"duration must be a string, got {type(text).__name__}")
    match = _DURATION_RE.match(text)
    if match is None:
        raise SchemaError("InvalidDuration", f"invalid duration {text!r}: expected [1-9][0-9]*[smhdw]")
    n = int(match.group(1))
    unit = _DURATION_UNITS[match.group(2)]
    seconds = n * unit
    if seconds * 1000 > MAX_U64:
        raise SchemaError("InvalidDuration", f"duration overflows u64 milliseconds: {text!r}")
    return seconds


def parse_microusd(text: str) -> int:
    """Parse positive USD decimal string with <= 6 fractional digits into integer micro-USD."""
    if not isinstance(text, str):
        raise SchemaError("InvalidCost", f"cost must be a decimal string or null, got {type(text).__name__}")
    match = _COST_RE.match(text)
    if match is None:
        raise SchemaError("InvalidCost", f"invalid USD decimal {text!r}: expected positive decimal with <= 6 fractional digits")
    whole = int(match.group(1))
    frac = match.group(2) or ""
    microusd = whole * 1_000_000 + (int(frac) * (10 ** (6 - len(frac))) if frac else 0)
    if microusd <= 0 or microusd > MAX_U64:
        raise SchemaError("InvalidCost", f"cost must be positive and fit in u64 micro-USD: {text!r}")
    return microusd


def format_microusd(microusd: int) -> str:
    """Format positive integer micro-USD into a Hanu `--max-cost` decimal string."""
    if not is_native_int(microusd) or microusd <= 0:
        raise ValueError(f"microusd must be a positive integer, got {microusd!r}")
    whole, frac = divmod(microusd, 1_000_000)
    if frac == 0:
        return str(whole)
    frac_str = f"{frac:06d}".rstrip("0")
    return f"{whole}.{frac_str}"


def parse_strict_json(raw: bytes | str, *, label: str = "json") -> Any:
    """Parse UTF-8 JSON rejecting duplicate keys at any depth and NaN/Infinity constants."""
    if isinstance(raw, (bytes, bytearray)):
        try:
            text = bytes(raw).decode("utf-8")
        except UnicodeDecodeError as exc:
            raise SchemaError("InvalidUtf8", f"{label}: invalid UTF-8: {exc}") from exc
    elif isinstance(raw, str):
        text = raw
    else:
        raise SchemaError("InvalidJson", f"{label}: expected bytes or str")

    def _no_dup_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        obj: dict[str, Any] = {}
        for key, val in pairs:
            if key in obj:
                raise SchemaError("DuplicateKey", f"{label}: duplicate JSON key {key!r}")
            obj[key] = val
        return obj

    def _reject_constant(token: str) -> Any:
        raise SchemaError("InvalidJson", f"{label}: non-standard JSON constant {token!r} is forbidden")

    try:
        return json.loads(text, object_pairs_hook=_no_dup_pairs, parse_constant=_reject_constant)
    except SchemaError:
        raise
    except json.JSONDecodeError as exc:
        raise SchemaError("InvalidJson", f"{label}: invalid JSON at line {exc.lineno} col {exc.colno}: {exc.msg}") from exc


def is_path_inside(root: Path, candidate: Path) -> bool:
    """Return True iff canonical `candidate` equals `root` or lies strictly inside `root`."""
    try:
        candidate.relative_to(root)
        return True
    except ValueError:
        return False


def validate_relpath(raw: str, *, label: str, allow_trailing_slash: bool = False) -> PurePosixPath:
    """Validate a safe relative POSIX path with no NUL, no leading `/`, no `..`, and no empty segments."""
    if not isinstance(raw, str) or len(raw) == 0:
        raise SafetyError("UnsafePath", f"{label}: path must be a non-empty string")
    if "\x00" in raw:
        raise SafetyError("UnsafePath", f"{label}: path contains NUL byte")
    if "\\" in raw:
        raise SafetyError("UnsafePath", f"{label}: backslashes are not allowed in relative path {raw!r}")
    if raw.startswith("/"):
        raise SafetyError("UnsafePath", f"{label}: path must be relative, got {raw!r}")
    cleaned = raw[:-1] if (allow_trailing_slash and raw.endswith("/") and len(raw) > 1) else raw
    if cleaned.endswith("/"):
        raise SafetyError("UnsafePath", f"{label}: invalid trailing slash in {raw!r}")
    parts = cleaned.split("/")
    for part in parts:
        if part in ("", ".", ".."):
            raise SafetyError("UnsafePath", f"{label}: unsafe path component {part!r} in {raw!r}")
    return PurePosixPath(*parts)


def check_raw_path_no_dotdot(raw: str, *, label: str) -> None:
    """Reject empty paths, NUL bytes, or any `..` path component (absolute or relative)."""
    if not isinstance(raw, str) or len(raw) == 0:
        raise SafetyError("UnsafePath", f"{label}: path must be a non-empty string")
    if "\x00" in raw:
        raise SafetyError("UnsafePath", f"{label}: path contains NUL byte")
    for part in raw.replace("\\", "/").split("/"):
        if part == "..":
            raise SafetyError("UnsafePath", f"{label}: '..' path component is forbidden in {raw!r}")


def read_regular_file_safe(
    path: Path,
    *,
    label: str,
    max_bytes: int | None = None,
    root: Path | None = None,
    nofollow_leaf: bool = True,
) -> tuple[bytes, Path]:
    """Safely open a regular file with O_NONBLOCK (+ optional O_NOFOLLOW) and containment check."""
    flags = os.O_RDONLY | os.O_NONBLOCK
    if nofollow_leaf and hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    if hasattr(os, "O_CLOEXEC"):
        flags |= os.O_CLOEXEC
    if hasattr(os, "O_NOCTTY"):
        flags |= os.O_NOCTTY

    try:
        fd = os.open(os.fspath(path), flags)
    except FileNotFoundError as exc:
        raise SchemaError("FileNotFound", f"{label}: file not found: {path}") from exc
    except OSError as exc:
        if exc.errno in (getattr(os, "ELOOP", 62), 40, 62):
            raise SafetyError("UnsafeFile", f"{label}: symlink leaf is forbidden: {path}") from exc
        raise SafetyError("UnsafeFile", f"{label}: cannot safely open {path}: {exc}") from exc

    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise SafetyError("UnsafeFile", f"{label}: not a regular file: {path}")
        if max_bytes is not None and st.st_size > max_bytes:
            raise SchemaError("FileTooLarge", f"{label}: size {st.st_size} exceeds limit {max_bytes} bytes")
        resolved = Path(os.path.realpath(path))
        if root is not None:
            real_root = Path(os.path.realpath(root))
            if not is_path_inside(real_root, resolved):
                raise SafetyError("EscapingSymlink", f"{label}: path {path} escapes root {real_root}")

        chunks: list[bytes] = []
        total = 0
        limit = (max_bytes + 1) if max_bytes is not None else None
        while True:
            to_read = 65536 if limit is None else min(65536, limit - total)
            if to_read <= 0:
                break
            chunk = os.read(fd, to_read)
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if max_bytes is not None and total > max_bytes:
            raise SchemaError("FileTooLarge", f"{label}: file exceeds limit {max_bytes} bytes")
        st_after = os.fstat(fd)
        if st_after.st_size != st.st_size or st_after.st_ctime_ns != st.st_ctime_ns:
            raise SafetyError("FileChanged", f"{label}: file changed while being read: {path}")
        return b"".join(chunks), resolved
    finally:
        os.close(fd)


def assert_tree_no_escaping_symlinks(
    directory: Path,
    *,
    root: Path,
    label: str,
    forbid_all_symlinks: bool = False,
    exclude_dir: Path | None = None,
) -> None:
    """Walk `directory` without following symlinks and reject escaping symlinks and special files."""
    real_root = Path(os.path.realpath(root))
    real_dir = Path(os.path.realpath(directory))
    real_exclude = Path(os.path.realpath(exclude_dir)) if exclude_dir is not None else None
    if not is_path_inside(real_root, real_dir):
        raise SafetyError("EscapingSymlink", f"{label}: directory {directory} escapes {real_root}")
    if not real_dir.is_dir():
        raise SchemaError("NotADirectory", f"{label}: expected directory: {directory}")

    stack = [real_dir]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                entries = sorted(it, key=lambda e: e.name)
        except OSError as exc:
            raise SafetyError("UnsafeDirectory", f"{label}: cannot scan {cur}: {exc}") from exc
        for entry in entries:
            entry_path = Path(entry.path)
            if real_exclude is not None and entry_path == real_exclude:
                continue
            st = os.lstat(entry_path)
            mode = st.st_mode
            if stat.S_ISLNK(mode):
                if forbid_all_symlinks:
                    raise SafetyError("EscapingSymlink", f"{label}: symlink forbidden in {entry_path}")
                target_real = Path(os.path.realpath(entry_path))
                if not is_path_inside(real_root, target_real):
                    raise SafetyError(
                        "EscapingSymlink",
                        f"{label}: symlink {entry_path} -> {target_real} escapes {real_root}",
                    )
                if real_exclude is not None and is_path_inside(real_exclude, target_real):
                    raise SafetyError(
                        "EscapingSymlink",
                        f"{label}: symlink {entry_path} -> {target_real} targets excluded path {real_exclude}",
                    )
            elif stat.S_ISDIR(mode):
                stack.append(entry_path)
            elif stat.S_ISREG(mode):
                continue
            else:
                raise SafetyError("UnsafeFile", f"{label}: special file forbidden: {entry_path}")


def compute_profile_hash(version: int, base_prompt_version: int, role: str, rules: tuple[OverlayRule, ...]) -> str:
    """Match Zig `m.prompt_overlay.profileHash`: SHA-256 of compact JSON [v, bpv, role, [[id, text], ...]]."""
    payload = [version, base_prompt_version, role, [[r.id, r.text] for r in rules]]
    canon = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return hashlib.sha256(canon).hexdigest()


def compute_overlay_prompt_bytes(rules: tuple[OverlayRule, ...]) -> int:
    """Compute exact UTF-8 byte length contributed by overlay rules in `src/model/prompt.zig`."""
    if not rules:
        return 0
    parts = ["\nAdditional instructions:\n"]
    for rule in rules:
        parts.append("- ")
        parts.append(rule.text)
        if not rule.text.endswith("\n"):
            parts.append("\n")
    return len("".join(parts).encode("utf-8"))


def parse_overlay_bytes(raw: bytes, *, label: str = "overlay", resolved_path: Path | None = None) -> OverlaySpec:
    """Strictly validate an overlay JSON document per Blueprint #65 Section 1.1."""
    if len(raw) > MAX_OVERLAY_BYTES:
        raise SchemaError("OverlayTooLarge", f"{label}: overlay exceeds {MAX_OVERLAY_BYTES} bytes")
    data = parse_strict_json(raw, label=label)
    if not isinstance(data, dict):
        raise SchemaError("InvalidOverlay", f"{label}: top-level value must be a JSON object")

    expected_keys = {"version", "base_prompt_version", "role", "rules"}
    actual_keys = set(data.keys())
    unknown = actual_keys - expected_keys
    if unknown:
        raise SchemaError("InvalidOverlay", f"{label}: forbidden/unknown top-level keys: {sorted(unknown)}")
    missing = expected_keys - actual_keys
    if missing:
        raise SchemaError("InvalidOverlay", f"{label}: missing required top-level keys: {sorted(missing)}")

    version = data["version"]
    if not is_native_int(version) or version != OVERLAY_SCHEMA_VERSION:
        raise SchemaError("UnsupportedOverlayVersion", f"{label}: version must be integer 1, got {version!r}")

    bpv = data["base_prompt_version"]
    if not is_native_int(bpv) or bpv < 1 or bpv > MAX_U32:
        raise SchemaError("InvalidOverlay", f"{label}: base_prompt_version must be integer 1..{MAX_U32}, got {bpv!r}")

    role = data["role"]
    if not isinstance(role, str) or role not in VALID_ROLES:
        raise SchemaError("InvalidOverlay", f"{label}: role must be 'agent' or 'advisor', got {role!r}")

    raw_rules = data["rules"]
    if not isinstance(raw_rules, list):
        raise SchemaError("InvalidOverlay", f"{label}: rules must be a JSON array")
    if len(raw_rules) > MAX_OVERLAY_RULES:
        raise SchemaError("InvalidOverlay", f"{label}: at most {MAX_OVERLAY_RULES} rules allowed, got {len(raw_rules)}")

    seen_ids: set[str] = set()
    parsed_rules: list[OverlayRule] = []
    text_bytes = 0

    for idx, item in enumerate(raw_rules):
        if not isinstance(item, dict):
            raise SchemaError("InvalidOverlay", f"{label}: rules[{idx}] must be a JSON object")
        item_keys = set(item.keys())
        bad_keys = item_keys - {"id", "text", "evidence_refs"}
        if bad_keys:
            raise SchemaError("InvalidOverlay", f"{label}: rules[{idx}] has unknown keys: {sorted(bad_keys)}")
        if "id" not in item or "text" not in item:
            raise SchemaError("InvalidOverlay", f"{label}: rules[{idx}] requires 'id' and 'text'")

        rule_id = item["id"]
        if not isinstance(rule_id, str) or not valid_id(rule_id):
            raise SchemaError("InvalidOverlay", f"{label}: rules[{idx}].id is invalid: {rule_id!r}")
        if rule_id in seen_ids:
            raise SchemaError("DuplicateOverlayRuleId", f"{label}: duplicate rule id {rule_id!r}")
        seen_ids.add(rule_id)

        rule_text = item["text"]
        if not isinstance(rule_text, str) or is_blank(rule_text) or not valid_clean_text(rule_text, allow_multiline=True):
            raise SchemaError("InvalidOverlay", f"{label}: rules[{idx}].text must be non-blank clean UTF-8")
        text_bytes += len(rule_text.encode("utf-8"))
        if text_bytes > MAX_OVERLAY_BYTES:
            raise SchemaError("OverlayTooLarge", f"{label}: total rule text exceeds {MAX_OVERLAY_BYTES} bytes")

        refs_tuple: tuple[str, ...] = ()
        if "evidence_refs" in item:
            refs = item["evidence_refs"]
            if not isinstance(refs, list):
                raise SchemaError("InvalidOverlay", f"{label}: rules[{idx}].evidence_refs must be a list (not null)")
            if len(refs) > MAX_EVIDENCE_REFS:
                raise SchemaError("InvalidOverlay", f"{label}: rules[{idx}].evidence_refs exceeds {MAX_EVIDENCE_REFS}")
            cleaned_refs: list[str] = []
            for ridx, ref in enumerate(refs):
                if (
                    not isinstance(ref, str)
                    or is_blank(ref)
                    or not valid_clean_text(ref, allow_multiline=False)
                    or len(ref.encode("utf-8")) > MAX_EVIDENCE_REF_BYTES
                ):
                    raise SchemaError(
                        "InvalidOverlay",
                        f"{label}: rules[{idx}].evidence_refs[{ridx}] is invalid: {ref!r}",
                    )
                cleaned_refs.append(ref)
            refs_tuple = tuple(cleaned_refs)

        parsed_rules.append(OverlayRule(id=rule_id, text=rule_text, evidence_refs=refs_tuple))

    rules_tuple = tuple(parsed_rules)
    return OverlaySpec(
        version=version,
        base_prompt_version=bpv,
        role=role,
        rules=rules_tuple,
        raw_sha256=hashlib.sha256(raw).hexdigest(),
        profile_hash=compute_profile_hash(version, bpv, role, rules_tuple),
        rule_text_bytes=text_bytes,
        prompt_bytes=compute_overlay_prompt_bytes(rules_tuple),
        advisory_oversize=text_bytes > ADVISORY_OVERLAY_TEXT_BYTES,
        resolved_path=resolved_path,
    )


def check_overlay_compatibility(
    overlay: OverlaySpec,
    *,
    expected_role: str | None = None,
    expected_base_prompt_version: int | None = BASE_PROMPT_VERSION,
) -> None:
    """Explicit compatibility check against runtime role and base_prompt_version."""
    if expected_base_prompt_version is not None and overlay.base_prompt_version != expected_base_prompt_version:
        raise SchemaError(
            "IncompatibleOverlayVersion",
            f"overlay base_prompt_version={overlay.base_prompt_version} != expected {expected_base_prompt_version}",
        )
    if expected_role is not None and overlay.role != expected_role:
        raise SchemaError(
            "OverlayRoleMismatch",
            f"overlay role={overlay.role!r} != expected {expected_role!r}",
        )


def load_overlay(
    raw_path: str | Path,
    *,
    base_dir: Path | None = None,
    check_role: str | None = None,
    check_base_prompt_version: int | None = None,
) -> OverlaySpec:
    """Safely load and validate a prompt overlay JSON file."""
    raw_str = os.fspath(raw_path)
    check_raw_path_no_dotdot(raw_str, label="overlay")
    path = Path(raw_str)
    contain_root: Path | None = None
    if not path.is_absolute():
        if base_dir is None:
            base_dir = Path.cwd()
        path = base_dir / path
        contain_root = Path(os.path.realpath(base_dir))
    elif base_dir is not None:
        real_base = Path(os.path.realpath(base_dir))
        logical_base = Path(os.path.abspath(os.fspath(base_dir)))
        abs_path = Path(os.path.abspath(os.fspath(path)))
        if (
            is_path_inside(real_base, abs_path)
            or is_path_inside(logical_base, abs_path)
            or any(Path(os.path.realpath(anc)) == real_base for anc in abs_path.parents)
        ):
            contain_root = real_base

    raw_bytes, resolved = read_regular_file_safe(
        path,
        label=f"overlay({raw_str})",
        max_bytes=MAX_OVERLAY_BYTES,
        root=contain_root,
        nofollow_leaf=True,
    )
    spec = parse_overlay_bytes(raw_bytes, label=f"overlay({raw_str})", resolved_path=resolved)
    check_overlay_compatibility(
        spec,
        expected_role=check_role,
        expected_base_prompt_version=check_base_prompt_version,
    )
    return spec


def _runner_kind_for_check(path: Path) -> str:
    if path.suffix == ".py":
        return "python"
    if path.suffix == ".sh":
        return "bash"
    return "exec"


def _resolve_check_entry(entry: Any, idx: int, *, case_real: Path, checks_dir_real: Path | None) -> CheckSpec:
    if isinstance(entry, str):
        if not valid_id(entry):
            raise SchemaError("InvalidCase", f"checks[{idx}]: invalid check id {entry!r}")
        check_id = entry
        if checks_dir_real is None:
            return CheckSpec(id=check_id, rel_path=None, resolved_path=None, runner_kind=None, broken_reason="missing_checks_dir")

        candidates: list[tuple[str, Path, str]] = []
        for suffix, kind in (("", "exec"), (".py", "python"), (".sh", "bash")):
            cand_name = f"{check_id}{suffix}"
            cand = checks_dir_real / cand_name
            try:
                st = os.lstat(cand)
            except FileNotFoundError:
                continue
            if stat.S_ISLNK(st.st_mode):
                resolved = Path(os.path.realpath(cand))
                if not is_path_inside(checks_dir_real, resolved):
                    raise SafetyError("EscapingSymlink", f"checks[{idx}]: symlink {cand} escapes checks/")
                try:
                    st = os.stat(resolved)
                except FileNotFoundError:
                    continue
                cand_resolved = resolved
            else:
                cand_resolved = cand
            if not stat.S_ISREG(st.st_mode):
                raise SafetyError("UnsafeFile", f"checks[{idx}]: {cand} is not a regular file")
            if kind == "exec":
                # Only count bare `checks/<id>` as a matching executable candidate; if it exists
                # non-executable and no .py/.sh exists, we still detect it below as not_executable.
                candidates.append((f"checks/{cand_name}", cand_resolved, kind))
            else:
                candidates.append((f"checks/{cand_name}", cand_resolved, kind))

        if len(candidates) == 0:
            return CheckSpec(id=check_id, rel_path=None, resolved_path=None, runner_kind=None, broken_reason="missing")
        if len(candidates) > 1:
            return CheckSpec(id=check_id, rel_path=None, resolved_path=None, runner_kind=None, broken_reason="ambiguous")

        rel_path, resolved_path, kind = candidates[0]
        if kind == "exec" and not os.access(resolved_path, os.X_OK):
            return CheckSpec(
                id=check_id,
                rel_path=rel_path,
                resolved_path=resolved_path,
                runner_kind=kind,
                broken_reason="not_executable",
            )
        return CheckSpec(
            id=check_id,
            rel_path=rel_path,
            resolved_path=resolved_path,
            runner_kind=kind,
            timeout_s=DEFAULT_CHECK_TIMEOUT_S,
            broken_reason=None,
        )

    if isinstance(entry, dict):
        bad_keys = set(entry.keys()) - {"id", "path", "timeout_s"}
        if bad_keys:
            raise SchemaError("InvalidCase", f"checks[{idx}]: unknown keys {sorted(bad_keys)}")
        if "id" not in entry or "path" not in entry:
            raise SchemaError("InvalidCase", f"checks[{idx}]: object check requires 'id' and 'path'")
        check_id = entry["id"]
        if not isinstance(check_id, str) or not valid_id(check_id):
            raise SchemaError("InvalidCase", f"checks[{idx}].id is invalid: {check_id!r}")
        rel_posix = validate_relpath(entry["path"], label=f"checks[{idx}].path", allow_trailing_slash=False)
        if len(rel_posix.parts) < 2 or rel_posix.parts[0] != "checks":
            raise SafetyError("UnsafePath", f"checks[{idx}].path must be confined under 'checks/', got {entry['path']!r}")
        timeout_s = DEFAULT_CHECK_TIMEOUT_S
        if "timeout_s" in entry:
            raw_t = entry["timeout_s"]
            if not is_native_int(raw_t) or raw_t < 1 or raw_t > MAX_CHECK_TIMEOUT_S:
                raise SchemaError(
                    "InvalidCase",
                    f"checks[{idx}].timeout_s must be integer 1..{MAX_CHECK_TIMEOUT_S}, got {raw_t!r}",
                )
            timeout_s = raw_t

        if checks_dir_real is None:
            return CheckSpec(
                id=check_id,
                rel_path=str(rel_posix),
                resolved_path=None,
                runner_kind=None,
                timeout_s=timeout_s,
                broken_reason="missing_checks_dir",
            )

        cand = case_real / Path(*rel_posix.parts)
        try:
            st = os.lstat(cand)
        except FileNotFoundError:
            return CheckSpec(
                id=check_id,
                rel_path=str(rel_posix),
                resolved_path=None,
                runner_kind=None,
                timeout_s=timeout_s,
                broken_reason="missing",
            )
        if stat.S_ISLNK(st.st_mode):
            resolved = Path(os.path.realpath(cand))
            if not is_path_inside(checks_dir_real, resolved):
                raise SafetyError("EscapingSymlink", f"checks[{idx}].path symlink escapes checks/: {cand}")
            try:
                st = os.stat(resolved)
            except FileNotFoundError:
                return CheckSpec(
                    id=check_id,
                    rel_path=str(rel_posix),
                    resolved_path=None,
                    runner_kind=None,
                    timeout_s=timeout_s,
                    broken_reason="missing",
                )
            resolved_path = resolved
        else:
            resolved_path = Path(os.path.realpath(cand))
            if not is_path_inside(checks_dir_real, resolved_path):
                raise SafetyError("EscapingSymlink", f"checks[{idx}].path escapes checks/: {cand}")
        if not stat.S_ISREG(st.st_mode):
            raise SafetyError("UnsafeFile", f"checks[{idx}].path is not a regular file: {cand}")

        kind = _runner_kind_for_check(resolved_path)
        if kind == "exec" and not os.access(resolved_path, os.X_OK):
            return CheckSpec(
                id=check_id,
                rel_path=str(rel_posix),
                resolved_path=resolved_path,
                runner_kind=kind,
                timeout_s=timeout_s,
                broken_reason="not_executable",
            )
        return CheckSpec(
            id=check_id,
            rel_path=str(rel_posix),
            resolved_path=resolved_path,
            runner_kind=kind,
            timeout_s=timeout_s,
            broken_reason=None,
        )

    raise SchemaError("InvalidCase", f"checks[{idx}]: expected string or object, got {type(entry).__name__}")


def load_case(case_dir: str | Path) -> CaseSpec:
    """Load and strictly validate a frozen case directory (`case.json`, `initial_state`, `task`, `checks`)."""
    raw_dir = Path(case_dir)
    if not raw_dir.exists() or not raw_dir.is_dir():
        raise SchemaError("CaseNotFound", f"case directory not found: {case_dir}")
    case_real = Path(os.path.realpath(raw_dir))
    dir_name = raw_dir.name

    case_json_path = case_real / "case.json"
    raw_case_bytes, _ = read_regular_file_safe(
        case_json_path,
        label=f"case({dir_name})/case.json",
        max_bytes=MAX_JSON_DOC_BYTES,
        root=case_real,
        nofollow_leaf=True,
    )
    data = parse_strict_json(raw_case_bytes, label=f"case({dir_name})/case.json")
    if not isinstance(data, dict):
        raise SchemaError("InvalidCase", f"{dir_name}: case.json must be a JSON object")

    allowed_keys = {
        "version",
        "id",
        "kind",
        "family",
        "source",
        "initial_state",
        "seed_session",
        "task",
        "checks",
        "pass",
    }
    required_keys = {"id", "kind", "family", "initial_state", "task", "checks", "pass"}
    unknown = set(data.keys()) - allowed_keys
    if unknown:
        raise SchemaError("InvalidCase", f"{dir_name}: unknown keys in case.json: {sorted(unknown)}")
    missing = required_keys - set(data.keys())
    if missing:
        raise SchemaError("InvalidCase", f"{dir_name}: missing required keys in case.json: {sorted(missing)}")

    version = CASE_SCHEMA_VERSION
    if "version" in data:
        raw_v = data["version"]
        if not is_native_int(raw_v) or raw_v != CASE_SCHEMA_VERSION:
            raise SchemaError("UnsupportedCaseVersion", f"{dir_name}: version must be integer 1, got {raw_v!r}")
        version = raw_v

    case_id = data["id"]
    if not isinstance(case_id, str) or not valid_id(case_id):
        raise SchemaError("InvalidCase", f"{dir_name}: invalid case id {case_id!r}")
    if case_id != dir_name:
        raise SchemaError("InvalidCase", f"{dir_name}: case.json id {case_id!r} does not match directory name {dir_name!r}")

    kind = data["kind"]
    if not isinstance(kind, str) or kind not in VALID_CASE_KINDS:
        raise SchemaError("InvalidCase", f"{dir_name}: kind must be 'recorded' or 'synthetic', got {kind!r}")

    family = data["family"]
    if not isinstance(family, str) or not valid_id(family, max_bytes=MAX_FAMILY_BYTES):
        raise SchemaError("InvalidCase", f"{dir_name}: invalid family {family!r}")

    source: CaseSource | None = None
    if "source" in data:
        raw_src = data["source"]
        if not isinstance(raw_src, dict):
            raise SchemaError("InvalidCase", f"{dir_name}: source must be an object")
        bad_src = set(raw_src.keys()) - {"feedback_id", "session_id", "before_node"}
        if bad_src:
            raise SchemaError("InvalidCase", f"{dir_name}: unknown source keys {sorted(bad_src)}")
        fb_id = raw_src.get("feedback_id")
        if fb_id is not None and (not isinstance(fb_id, str) or not valid_id(fb_id)):
            raise SchemaError("InvalidCase", f"{dir_name}: invalid source.feedback_id {fb_id!r}")
        sess_id = raw_src.get("session_id")
        if sess_id is not None and (not isinstance(sess_id, str) or not valid_id(sess_id)):
            raise SchemaError("InvalidCase", f"{dir_name}: invalid source.session_id {sess_id!r}")
        before_node = raw_src.get("before_node")
        if before_node is not None and (not is_native_int(before_node) or before_node < 0):
            raise SchemaError("InvalidCase", f"{dir_name}: source.before_node must be non-negative int")
        source = CaseSource(feedback_id=fb_id, session_id=sess_id, before_node=before_node)

    pass_policy = data["pass"]
    if pass_policy != "all":
        raise SchemaError("InvalidCase", f"{dir_name}: pass policy must be 'all', got {pass_policy!r}")

    init_rel = validate_relpath(data["initial_state"], label=f"{dir_name}.initial_state", allow_trailing_slash=True)
    init_candidate = case_real / Path(*init_rel.parts)
    if not init_candidate.exists():
        raise SchemaError("InvalidCase", f"{dir_name}: initial_state does not exist: {init_rel}")
    init_real = Path(os.path.realpath(init_candidate))
    if not is_path_inside(case_real, init_real) or not init_real.is_dir():
        raise SafetyError("EscapingSymlink", f"{dir_name}: initial_state escapes case dir or is not a directory")

    seed_rel_str: str | None = None
    seed_real: Path | None = None
    seed_in_init: PurePosixPath | None = None
    if "seed_session" in data:
        seed_rel = validate_relpath(data["seed_session"], label=f"{dir_name}.seed_session", allow_trailing_slash=True)
        seed_rel_str = str(seed_rel)
        seed_candidate = case_real / Path(*seed_rel.parts)
        if not seed_candidate.exists():
            raise SchemaError("InvalidCase", f"{dir_name}: seed_session does not exist: {seed_rel}")
        seed_real = Path(os.path.realpath(seed_candidate))
        if not is_path_inside(case_real, seed_real) or not seed_real.is_dir():
            raise SafetyError("EscapingSymlink", f"{dir_name}: seed_session escapes case dir or is not a directory")
        assert_tree_no_escaping_symlinks(seed_real, root=seed_real, label=f"{dir_name}.seed_session", forbid_all_symlinks=True)
        if is_path_inside(init_real, seed_real):
            rel_sub = seed_real.relative_to(init_real)
            if rel_sub == Path("."):
                raise SchemaError("InvalidCase", f"{dir_name}: seed_session cannot equal initial_state root")
            seed_in_init = PurePosixPath(*rel_sub.parts)

    assert_tree_no_escaping_symlinks(
        init_real,
        root=init_real,
        label=f"{dir_name}.initial_state",
        forbid_all_symlinks=False,
        exclude_dir=seed_real if seed_in_init is not None else None,
    )

    task_rel = validate_relpath(data["task"], label=f"{dir_name}.task", allow_trailing_slash=False)
    task_candidate = case_real / Path(*task_rel.parts)
    # Reject escaping symlink leaf as well as escaping intermediate dir; allow non-escaping regular files.
    try:
        task_lstat = os.lstat(task_candidate)
    except FileNotFoundError as exc:
        raise SchemaError("InvalidCase", f"{dir_name}: task file not found: {task_rel}") from exc
    if stat.S_ISLNK(task_lstat.st_mode):
        task_resolved = Path(os.path.realpath(task_candidate))
        if not is_path_inside(case_real, task_resolved):
            raise SafetyError("EscapingSymlink", f"{dir_name}: task symlink escapes case directory")
    task_bytes, task_real = read_regular_file_safe(
        task_candidate,
        label=f"{dir_name}.task",
        max_bytes=MAX_TASK_BYTES,
        root=case_real,
        nofollow_leaf=False,
    )
    try:
        task_text = task_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise SchemaError("InvalidUtf8", f"{dir_name}.task: invalid UTF-8: {exc}") from exc
    if "\x00" in task_text or is_blank(task_text):
        raise SchemaError("InvalidCase", f"{dir_name}.task: prompt must be non-blank UTF-8 without NUL")

    raw_checks = data["checks"]
    if not isinstance(raw_checks, list) or len(raw_checks) == 0:
        raise SchemaError("InvalidCase", f"{dir_name}: checks must be a non-empty list")

    checks_dir_cand = case_real / "checks"
    checks_dir_real: Path | None = None
    if os.path.lexists(checks_dir_cand):
        checks_dir_real = Path(os.path.realpath(checks_dir_cand))
        if not is_path_inside(case_real, checks_dir_real) or not checks_dir_real.is_dir():
            raise SafetyError("EscapingSymlink", f"{dir_name}: checks/ escapes case directory or is not a directory")

    seen_check_ids: set[str] = set()
    parsed_checks: list[CheckSpec] = []
    for idx, entry in enumerate(raw_checks):
        chk = _resolve_check_entry(entry, idx, case_real=case_real, checks_dir_real=checks_dir_real)
        if chk.id in seen_check_ids:
            raise SchemaError("DuplicateCheckId", f"{dir_name}: duplicate check id {chk.id!r}")
        seen_check_ids.add(chk.id)
        parsed_checks.append(chk)

    return CaseSpec(
        version=version,
        id=case_id,
        kind=kind,
        family=family,
        source=source,
        case_dir=case_real,
        initial_state_rel=str(init_rel),
        initial_state_dir=init_real,
        seed_session_rel=seed_rel_str,
        seed_session_dir=seed_real,
        seed_session_rel_in_initial_state=seed_in_init,
        task_rel=str(task_rel),
        task_path=task_real,
        task_text=task_text,
        task_bytes=task_bytes,
        checks=tuple(parsed_checks),
        pass_policy=pass_policy,
        case_json_sha256=hashlib.sha256(raw_case_bytes).hexdigest(),
    )


def _parse_arm_spec(raw: Any, *, field: str, plan_dir: Path) -> ArmSpec:
    if raw == "base":
        return ArmSpec(label="base", overlay=None, resolved_overlay_path=None, overlay_spec=None)
    if not isinstance(raw, dict):
        raise SchemaError("InvalidPlan", f"{field}: must be 'base' or {{\"label\": str, \"overlay\": str | null}}")
    bad = set(raw.keys()) - {"label", "overlay"}
    if bad:
        raise SchemaError("InvalidPlan", f"{field}: unknown keys {sorted(bad)}")
    if "label" not in raw or "overlay" not in raw:
        raise SchemaError("InvalidPlan", f"{field}: requires 'label' and 'overlay'")
    label = raw["label"]
    if not isinstance(label, str) or is_blank(label) or not valid_clean_text(label) or len(label.encode("utf-8")) > MAX_ID_BYTES:
        raise SchemaError("InvalidPlan", f"{field}.label must be clean non-blank string <= {MAX_ID_BYTES} B")
    overlay = raw["overlay"]
    if overlay is None:
        return ArmSpec(label=label, overlay=None, resolved_overlay_path=None, overlay_spec=None)
    if not isinstance(overlay, str) or len(overlay) == 0:
        raise SchemaError("InvalidPlan", f"{field}.overlay must be a non-empty path string or null")
    spec = load_overlay(overlay, base_dir=plan_dir)
    return ArmSpec(
        label=label,
        overlay=overlay,
        resolved_overlay_path=spec.resolved_path,
        overlay_spec=spec,
    )


def load_plan(plan_path: str | Path) -> PlanSpec:
    """Load and strictly validate a frozen experiment plan JSON file per Blueprint #65 Section 3.2."""
    raw_str = os.fspath(plan_path)
    if not isinstance(raw_str, str) or len(raw_str) == 0 or "\x00" in raw_str:
        raise SafetyError("UnsafePath", f"plan: invalid path {raw_str!r}")
    raw_path = Path(raw_str)
    raw_bytes, resolved_plan = read_regular_file_safe(
        raw_path,
        label=f"plan({raw_str})",
        max_bytes=MAX_JSON_DOC_BYTES,
        root=None,
        nofollow_leaf=True,
    )
    data = parse_strict_json(raw_bytes, label=f"plan({raw_str})")
    if not isinstance(data, dict):
        raise SchemaError("InvalidPlan", "plan top-level value must be a JSON object")

    required_keys = {
        "experiment_id",
        "target",
        "base_rev",
        "baseline",
        "candidate",
        "suite",
        "model",
        "effort",
        "mode",
        "primary",
        "target_cases",
        "regression_cases",
        "pairs_per_case",
        "order",
        "min_target_net_wins",
        "max_regression_losses",
        "max_turns_per_arm",
        "timeout_per_arm",
        "max_total_cost_usd",
    }
    optional_keys = {"version", "role", "cases_dir", "drift_policy"}
    unknown = set(data.keys()) - (required_keys | optional_keys)
    if unknown:
        raise SchemaError("InvalidPlan", f"unknown keys in plan: {sorted(unknown)}")
    missing = required_keys - set(data.keys())
    if missing:
        raise SchemaError("InvalidPlan", f"missing required keys in plan: {sorted(missing)}")

    version = PLAN_SCHEMA_VERSION
    if "version" in data:
        raw_v = data["version"]
        if not is_native_int(raw_v) or raw_v != PLAN_SCHEMA_VERSION:
            raise SchemaError("UnsupportedPlanVersion", f"plan version must be integer 1, got {raw_v!r}")
        version = raw_v

    experiment_id = data["experiment_id"]
    if not isinstance(experiment_id, str) or not valid_id(experiment_id):
        raise SchemaError("InvalidPlan", f"invalid experiment_id {experiment_id!r}")

    target = data["target"]
    if not isinstance(target, str) or is_blank(target) or not valid_clean_text(target) or len(target.encode("utf-8")) > 256:
        raise SchemaError("InvalidPlan", f"invalid target {target!r}")

    target_last = target.rsplit("/", 1)[-1]
    if "role" in data:
        role = data["role"]
        if not isinstance(role, str) or role not in VALID_ROLES:
            raise SchemaError("InvalidPlan", f"role must be 'agent' or 'advisor', got {role!r}")
        if target_last in VALID_ROLES and target_last != role:
            raise SchemaError("InvalidPlan", f"plan role {role!r} disagrees with target suffix {target_last!r}")
    else:
        if target_last not in VALID_ROLES:
            raise SchemaError("InvalidPlan", f"cannot infer role from target {target!r}: last segment must be 'agent' or 'advisor'")
        role = target_last

    base_rev = data["base_rev"]
    if not is_native_int(base_rev) or base_rev < 0:
        raise SchemaError("InvalidPlan", f"base_rev must be integer >= 0, got {base_rev!r}")

    plan_dir = resolved_plan.parent
    logical_plan_dir = Path(os.path.abspath(os.fspath(raw_path))).parent
    baseline = _parse_arm_spec(data["baseline"], field="baseline", plan_dir=logical_plan_dir)
    candidate = _parse_arm_spec(data["candidate"], field="candidate", plan_dir=logical_plan_dir)

    suite = data["suite"]
    if not isinstance(suite, str) or not valid_id(suite):
        raise SchemaError("InvalidPlan", f"invalid suite {suite!r}")

    model = data["model"]
    if not isinstance(model, str) or not valid_model_id(model):
        raise SchemaError("InvalidPlan", f"invalid model id {model!r}")

    effort = data["effort"]
    if not isinstance(effort, str) or effort not in VALID_EFFORTS:
        raise SchemaError("InvalidPlan", f"invalid effort {effort!r}: expected one of {VALID_EFFORTS}")

    mode = data["mode"]
    if mode != "headless":
        raise SchemaError("InvalidPlan", f"mode must be 'headless', got {mode!r}")

    primary = data["primary"]
    if not isinstance(primary, str) or primary not in VALID_PRIMARIES:
        raise SchemaError("InvalidPlan", f"primary must be one of {VALID_PRIMARIES}, got {primary!r}")

    raw_target_cases = data["target_cases"]
    if not isinstance(raw_target_cases, list) or len(raw_target_cases) == 0:
        raise SchemaError("InvalidPlan", "target_cases must be a non-empty list")
    target_cases: list[str] = []
    seen_target: set[str] = set()
    for idx, cid in enumerate(raw_target_cases):
        if not isinstance(cid, str) or not valid_id(cid):
            raise SchemaError("InvalidPlan", f"target_cases[{idx}] is invalid: {cid!r}")
        if cid in seen_target:
            raise SchemaError("InvalidPlan", f"duplicate case id in target_cases: {cid!r}")
        seen_target.add(cid)
        target_cases.append(cid)

    raw_reg_cases = data["regression_cases"]
    if not isinstance(raw_reg_cases, list):
        raise SchemaError("InvalidPlan", "regression_cases must be a list")
    regression_cases: list[str] = []
    seen_reg: set[str] = set()
    for idx, cid in enumerate(raw_reg_cases):
        if not isinstance(cid, str) or not valid_id(cid):
            raise SchemaError("InvalidPlan", f"regression_cases[{idx}] is invalid: {cid!r}")
        if cid in seen_reg:
            raise SchemaError("InvalidPlan", f"duplicate case id in regression_cases: {cid!r}")
        if cid in seen_target:
            raise SchemaError("InvalidPlan", f"case id {cid!r} appears in both target_cases and regression_cases")
        seen_reg.add(cid)
        regression_cases.append(cid)

    pairs_per_case = data["pairs_per_case"]
    if not is_native_int(pairs_per_case) or pairs_per_case < 1:
        raise SchemaError("InvalidPlan", f"pairs_per_case must be integer >= 1, got {pairs_per_case!r}")

    order = data["order"]
    if order != "alternate":
        raise SchemaError("InvalidPlan", f"order must be 'alternate', got {order!r}")

    min_target_net_wins = data["min_target_net_wins"]
    if not is_native_int(min_target_net_wins):
        raise SchemaError("InvalidPlan", f"min_target_net_wins must be an integer, got {min_target_net_wins!r}")

    max_regression_losses = data["max_regression_losses"]
    if not is_native_int(max_regression_losses) or max_regression_losses < 0:
        raise SchemaError("InvalidPlan", f"max_regression_losses must be integer >= 0, got {max_regression_losses!r}")

    max_turns_per_arm = data["max_turns_per_arm"]
    if not is_native_int(max_turns_per_arm) or max_turns_per_arm < 1 or max_turns_per_arm > MAX_TURNS_PER_ARM:
        raise SchemaError("InvalidPlan", f"max_turns_per_arm must be integer 1..{MAX_TURNS_PER_ARM}, got {max_turns_per_arm!r}")

    timeout_per_arm = data["timeout_per_arm"]
    timeout_per_arm_s = parse_duration_s(timeout_per_arm)

    raw_cost = data["max_total_cost_usd"]
    if raw_cost is None:
        max_total_cost_usd = None
        max_total_cost_microusd = None
    else:
        max_total_cost_microusd = parse_microusd(raw_cost)
        max_total_cost_usd = raw_cost

    if "cases_dir" in data:
        raw_cdir = data["cases_dir"]
        if not isinstance(raw_cdir, str) or len(raw_cdir) == 0 or "\x00" in raw_cdir:
            raise SchemaError("InvalidPlan", f"cases_dir must be a non-empty path string, got {raw_cdir!r}")
        cpath = Path(raw_cdir)
        cases_dir = Path(os.path.realpath(cpath if cpath.is_absolute() else (plan_dir / cpath)))
    else:
        default_sub = plan_dir / "cases"
        cases_dir = Path(os.path.realpath(default_sub if default_sub.is_dir() else plan_dir))

    drift_policy = data.get("drift_policy", "stratify")
    if not isinstance(drift_policy, str) or drift_policy not in VALID_DRIFT_POLICIES:
        raise SchemaError("InvalidPlan", f"drift_policy must be one of {VALID_DRIFT_POLICIES}, got {drift_policy!r}")

    return PlanSpec(
        version=version,
        experiment_id=experiment_id,
        target=target,
        role=role,
        base_rev=base_rev,
        baseline=baseline,
        candidate=candidate,
        suite=suite,
        model=model,
        effort=effort,
        mode=mode,
        primary=primary,
        target_cases=tuple(target_cases),
        regression_cases=tuple(regression_cases),
        pairs_per_case=pairs_per_case,
        order=order,
        min_target_net_wins=min_target_net_wins,
        max_regression_losses=max_regression_losses,
        max_turns_per_arm=max_turns_per_arm,
        timeout_per_arm=timeout_per_arm,
        timeout_per_arm_s=timeout_per_arm_s,
        max_total_cost_usd=max_total_cost_usd,
        max_total_cost_microusd=max_total_cost_microusd,
        cases_dir=cases_dir,
        drift_policy=drift_policy,
        plan_path=resolved_plan,
        plan_raw_sha256=hashlib.sha256(raw_bytes).hexdigest(),
    )
