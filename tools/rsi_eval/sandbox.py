"""Isolated neutral-slot sandbox, seed-session sanitization, input digests, and archival."""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
from typing import Any, Iterable

from .schema import (
    CaseSpec,
    SafetyError,
    SchemaError,
    SeedSessionError,
    is_path_inside,
    parse_strict_json,
    read_regular_file_safe,
)

CASE_WORKDIR_PLACEHOLDER = "__HANU_CASE_WORKDIR__"
MAX_SEED_META_BYTES = 16 * 1024 * 1024
MAX_SEED_JOURNAL_BYTES = 64 * 1024 * 1024
MAX_CONFIG_BYTES = 1024 * 1024

_ENV_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
_RESERVED_SECRET_ENV_NAMES = frozenset(
    {
        "HANU_API_KEY",
        "HANU_WORKER_KEY",
        "HANU_EXTRA_HEADERS",
        "ARTIFICIAL_ANALYSIS_API_KEY",
    }
)


def _mkdir_0700(path: Path) -> None:
    """Create `path` and any missing parents with mode 0700 (leaving pre-existing parents untouched)."""
    missing: list[Path] = []
    cur = path
    while not cur.exists():
        missing.append(cur)
        parent = cur.parent
        if parent == cur:
            break
        cur = parent
    for d in reversed(missing):
        d.mkdir(mode=0o700, exist_ok=True)
        os.chmod(d, 0o700)


def _write_0600(path: Path, data: bytes) -> None:
    _mkdir_0700(path.parent)
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    if hasattr(os, "O_CLOEXEC"):
        flags |= os.O_CLOEXEC
    fd = os.open(os.fspath(path), flags, 0o600)
    try:
        view = memoryview(data)
        while view:
            written = os.write(fd, view)
            view = view[written:]
    finally:
        os.close(fd)
    os.chmod(path, 0o600)


def _rmtree_force(path: Path) -> None:
    """Remove a directory tree even if an arm left read-only files/dirs behind."""
    if not os.path.lexists(path):
        return
    if os.path.islink(path) or not path.is_dir():
        os.unlink(path)
        return

    for root_str, dirs, files in os.walk(path, topdown=True, followlinks=False):
        root_p = Path(root_str)
        try:
            os.chmod(root_p, 0o700)
        except OSError:
            pass
        for name in dirs:
            dp = root_p / name
            if not os.path.islink(dp):
                try:
                    os.chmod(dp, 0o700)
                except OSError:
                    pass
        for name in files:
            fp = root_p / name
            if not os.path.islink(fp):
                try:
                    os.chmod(fp, 0o600)
                except OSError:
                    pass

    shutil.rmtree(path)


@dataclass(frozen=True)
class NeutralSlot:
    """Single reusable neutral execution slot recreated cleanly before every arm."""

    root: Path
    worktree: Path
    xdg_data: Path
    xdg_config: Path
    xdg_cache: Path
    home: Path
    tmp: Path

    @classmethod
    def under(cls, run_tmp: Path) -> NeutralSlot:
        base = Path(os.path.realpath(run_tmp)) / "slot"
        return cls(
            root=base,
            worktree=base / "worktree",
            xdg_data=base / "xdg_data",
            xdg_config=base / "xdg_config",
            xdg_cache=base / "xdg_cache",
            home=base / "home",
            tmp=base / "tmp",
        )

    def reset(self) -> None:
        """Wipe any previous arm state and recreate the empty 0700 neutral slot."""
        _rmtree_force(self.root)
        _mkdir_0700(self.root)
        for sub in (self.worktree, self.xdg_data, self.xdg_config, self.xdg_cache, self.home, self.tmp):
            sub.mkdir(mode=0o700)
            os.chmod(sub, 0o700)

    def wipe(self) -> None:
        """Destroy all slot contents after archiving."""
        _rmtree_force(self.root)

    def real_worktree(self) -> str:
        return os.path.realpath(self.worktree)

    def project_key(self) -> str:
        return hashlib.sha256(self.real_worktree().encode("utf-8")).hexdigest()

    def sessions_root(self) -> Path:
        return self.xdg_data / "hanu" / "sessions" / self.project_key()

    def seed_session_dir(self) -> Path:
        return self.sessions_root() / "seed"


def stage_slot_config(
    slot: NeutralSlot,
    *,
    config_dir: Path | None = None,
    models_json: Path | None = None,
) -> tuple[str, ...]:
    """Copy safe config.json / models.json into slot/xdg_config/hanu (0700/0600), NEVER credentials.

    Returns any configured API key environment variable names referenced by config.json.
    """
    hanu_cfg_dir = slot.xdg_config / "hanu"
    _mkdir_0700(hanu_cfg_dir)
    key_env_names: list[str] = []

    if config_dir is not None:
        cfg_real = Path(os.path.realpath(config_dir))
        if not cfg_real.is_dir():
            raise SchemaError("ConfigDirNotFound", f"config dir not found: {config_dir}")
        for filename in ("config.json", "models.json"):
            src = cfg_real / filename
            if not os.path.lexists(src):
                continue
            raw, _ = read_regular_file_safe(
                src,
                label=f"config_dir/{filename}",
                max_bytes=MAX_CONFIG_BYTES,
                root=cfg_real,
                nofollow_leaf=True,
            )
            _write_0600(hanu_cfg_dir / filename, raw)
            if filename == "config.json":
                key_env_names.extend(_extract_config_key_env_names(raw))

    if models_json is not None:
        raw_models, _ = read_regular_file_safe(
            models_json,
            label="models_json",
            max_bytes=MAX_CONFIG_BYTES,
            root=None,
            nofollow_leaf=True,
        )
        _write_0600(hanu_cfg_dir / "models.json", raw_models)

    # Guarantee credentials never exist in the staged slot config.
    cred_path = hanu_cfg_dir / "credentials"
    if os.path.lexists(cred_path):
        os.unlink(cred_path)

    return tuple(dict.fromkeys(key_env_names))


def _extract_config_key_env_names(raw: bytes) -> list[str]:
    names: list[str] = []
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return names
    if not isinstance(data, dict):
        return names
    for field in ("api_key_env", "worker_api_key_env", "aa_api_key_env"):
        val = data.get(field)
        if isinstance(val, str) and _ENV_NAME_RE.match(val):
            names.append(val)
    providers = data.get("providers")
    if isinstance(providers, dict):
        for pval in providers.values():
            if isinstance(pval, dict):
                env_name = pval.get("api_key_env")
                if isinstance(env_name, str) and _ENV_NAME_RE.match(env_name):
                    names.append(env_name)
    return names


def build_arm_env(
    slot: NeutralSlot,
    *,
    parent_env: dict[str, str] | None = None,
    extra_key_env_names: Iterable[str] = (),
) -> dict[str, str]:
    """Construct a hermetically isolated, arm-neutral process environment for Hanu."""
    src = os.environ if parent_env is None else parent_env
    env: dict[str, str] = {
        "HOME": os.path.realpath(slot.home),
        "XDG_DATA_HOME": os.path.realpath(slot.xdg_data),
        "XDG_CONFIG_HOME": os.path.realpath(slot.xdg_config),
        "XDG_CACHE_HOME": os.path.realpath(slot.xdg_cache),
        "XDG_STATE_HOME": os.path.realpath(slot.xdg_data),
        "TMPDIR": os.path.realpath(slot.tmp),
        "PATH": src.get("PATH", "/usr/bin:/bin"),
        "LANG": "en_US.UTF-8",
        "TERM": "dumb",
    }

    # Forward API key env vars only (never ambient HANU_MODEL/HANU_RUN_PURPOSE/HANU_MAX_*).
    key_vars = ["HANU_API_KEY"]
    custom_key_env = src.get("HANU_API_KEY_ENV")
    if isinstance(custom_key_env, str) and _ENV_NAME_RE.match(custom_key_env):
        env["HANU_API_KEY_ENV"] = custom_key_env
        key_vars.append(custom_key_env)
    for name in extra_key_env_names:
        if _ENV_NAME_RE.match(name):
            key_vars.append(name)

    for var in dict.fromkeys(key_vars):
        val = src.get(var)
        if val:
            env[var] = val

    return env


def collect_active_secrets(
    parent_env: dict[str, str] | None = None,
    extra_key_env_names: Iterable[str] = (),
) -> tuple[str, ...]:
    """Collect active secret values from env to guard against seed-session secret leaks."""
    src = os.environ if parent_env is None else parent_env
    names = set(_RESERVED_SECRET_ENV_NAMES)
    names.update(extra_key_env_names)
    custom = src.get("HANU_API_KEY_ENV")
    if custom:
        names.add(custom)
    secrets: list[str] = []
    for name in sorted(names):
        val = src.get(name, "")
        if len(val) >= 6:
            secrets.append(val)
    return tuple(dict.fromkeys(secrets))


def materialize_initial_state(case: CaseSpec, slot: NeutralSlot) -> None:
    """Copy `case.initial_state_dir` into `slot.worktree`, excluding `seed_session` if nested."""
    src_root = Path(os.path.realpath(case.initial_state_dir))
    dst_root = slot.worktree
    skip_rel = case.seed_session_rel_in_initial_state
    skip_real = (
        Path(os.path.realpath(src_root / Path(*skip_rel.parts)))
        if skip_rel is not None
        else None
    )

    def _copy_dir(src_dir: Path, dst_dir: Path, rel_prefix: PurePosixPath) -> None:
        with os.scandir(src_dir) as it:
            entries = sorted(it, key=lambda e: e.name)
        for entry in entries:
            child_rel = rel_prefix / entry.name
            if skip_rel is not None and child_rel == skip_rel:
                continue
            src_path = Path(entry.path)
            dst_path = dst_dir / entry.name
            st = os.lstat(src_path)
            mode = st.st_mode
            if stat.S_ISLNK(mode):
                target_real = Path(os.path.realpath(src_path))
                if not is_path_inside(src_root, target_real):
                    raise SafetyError(
                        "EscapingSymlink",
                        f"initial_state symlink {src_path} escapes {src_root}",
                    )
                if skip_real is not None and is_path_inside(skip_real, target_real):
                    raise SafetyError(
                        "EscapingSymlink",
                        f"initial_state symlink {src_path} targets excluded seed_session {skip_real}",
                    )
                # Canonicalize every internal symlink (absolute or bounce-out relative)
                # to a minimal relative path strictly contained inside `slot.worktree`.
                rel_target = os.path.relpath(target_real, os.path.realpath(src_path.parent))
                os.symlink(rel_target, dst_path)
            elif stat.S_ISDIR(mode):
                dst_path.mkdir(mode=0o700)
                os.chmod(dst_path, 0o700)
                _copy_dir(src_path, dst_path, child_rel)
            elif stat.S_ISREG(mode):
                raw, _ = read_regular_file_safe(
                    src_path,
                    label=f"initial_state/{child_rel}",
                    max_bytes=None,
                    root=src_root,
                    nofollow_leaf=True,
                )
                _write_0600(dst_path, raw)
                if mode & 0o100:
                    os.chmod(dst_path, 0o700)
            else:
                raise SafetyError("UnsafeFile", f"initial_state contains special file: {src_path}")

    _copy_dir(src_root, dst_root, PurePosixPath())


def _blob_hash_hex(obj: Any, *, label: str) -> str:
    """Convert Hanu `BlobHash` JSON (`{"digest": [32 ints]}`) or 64-hex string into lowercase 64-hex."""
    if isinstance(obj, str):
        if len(obj) == 64 and all(c in "0123456789abcdefABCDEF" for c in obj):
            return obj.lower()
        raise SeedSessionError("SeedInvalidBlobHash", f"{label}: invalid hex blob hash {obj!r}")
    if isinstance(obj, dict) and set(obj.keys()) == {"digest"}:
        digest = obj["digest"]
        if (
            isinstance(digest, list)
            and len(digest) == 32
            and all(isinstance(b, int) and not isinstance(b, bool) and 0 <= b <= 255 for b in digest)
        ):
            return bytes(digest).hex()
    raise SeedSessionError("SeedInvalidBlobHash", f"{label}: invalid BlobHash structure")


def _check_env_delta_no_secrets(env_delta: Any, private_names: set[str], *, label: str) -> None:
    if not isinstance(env_delta, list):
        return
    for idx, entry in enumerate(env_delta):
        if not isinstance(entry, dict):
            continue
        key = entry.get("key")
        if isinstance(key, str) and key in private_names:
            raise SeedSessionError(
                "SeedPrivateEnvLeak",
                f"{label}: env_delta[{idx}] leaks private_env key {key!r}",
            )


def _check_text_no_secret_leaks(
    text: str,
    *,
    private_names: set[str],
    active_secrets: tuple[str, ...],
    label: str,
) -> None:
    for secret in active_secrets:
        if secret and secret in text:
            raise SeedSessionError("SeedPrivateEnvLeak", f"{label}: contains active secret value")
    for name in sorted(private_names):
        if not name or not _ENV_NAME_RE.match(name):
            continue
        # Detect inline `SECRET_NAME=value` assignments unless explicitly redacted.
        pattern = re.compile(rf"(?<![A-Za-z0-9_]){re.escape(name)}\s*=\s*([^\s\"'`,;}}]+)")
        for match in pattern.finditer(text):
            assigned = match.group(1)
            if assigned in ("[REDACTED]", "REDACTED", "<REDACTED>", "unset"):
                continue
            raise SeedSessionError(
                "SeedPrivateEnvLeak",
                f"{label}: contains unredacted assignment for private_env key {name!r}",
            )


def _rewrite_cwd_value(value: str, orig_root: str, target_workdir: str) -> str:
    if value == CASE_WORKDIR_PLACEHOLDER:
        return target_workdir
    if value.startswith(CASE_WORKDIR_PLACEHOLDER + "/"):
        return target_workdir + value[len(CASE_WORKDIR_PLACEHOLDER) :]
    if orig_root and orig_root != CASE_WORKDIR_PLACEHOLDER:
        clean_orig = orig_root.rstrip("/") if orig_root != "/" else "/"
        if value == clean_orig:
            return target_workdir
        if clean_orig != "/" and value.startswith(clean_orig + "/"):
            return target_workdir + value[len(clean_orig) :]
    return value


def materialize_seed_session(
    seed_src: Path,
    slot: NeutralSlot,
    *,
    active_secrets: tuple[str, ...] = (),
) -> Path:
    """Sanitize `seed_src`, rewrite paths/record hashes, and install into slot/xdg_data/.../seed/."""
    if not seed_src.exists() or not seed_src.is_dir():
        raise SeedSessionError("SeedSessionInvalid", f"seed_session directory not found: {seed_src}")
    seed_real = Path(os.path.realpath(seed_src))

    # 1. Tree-wide safety check: no symlinks, no `credentials`, no special files.
    for root_str, dirs, files in os.walk(seed_real, topdown=True, followlinks=False):
        root_p = Path(root_str)
        for name in list(dirs) + list(files):
            entry = root_p / name
            st = os.lstat(entry)
            if stat.S_ISLNK(st.st_mode):
                raise SeedSessionError("SeedEscapingSymlink", f"seed_session contains forbidden symlink: {entry}")
            if name.lower() == "credentials":
                raise SeedSessionError("SeedCredentialsForbidden", f"seed_session contains forbidden credentials file: {entry}")
            if not (stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode)):
                raise SeedSessionError("SeedUnsafeFile", f"seed_session contains non-regular file: {entry}")

    # 2. Read & validate meta.json strictly.
    meta_path = seed_real / "meta.json"
    if not meta_path.is_file():
        raise SeedSessionError("SeedSessionInvalid", f"seed_session missing meta.json: {seed_src}")
    try:
        meta_raw, _ = read_regular_file_safe(
            meta_path,
            label="seed_session/meta.json",
            max_bytes=MAX_SEED_META_BYTES,
            root=seed_real,
            nofollow_leaf=True,
        )
        meta = parse_strict_json(meta_raw, label="seed_session/meta.json")
    except (SchemaError, SafetyError) as exc:
        raise SeedSessionError("SeedSessionInvalid", f"invalid seed meta.json: {exc}") from exc

    if not isinstance(meta, dict):
        raise SeedSessionError("SeedSessionInvalid", "seed meta.json must be a JSON object")

    intents = meta.get("intents")
    if intents is not None:
        if not isinstance(intents, list) or len(intents) != 0:
            raise SeedSessionError("SeedUnsettledMeta", "seed meta.json must have empty intents")
    intent_details = meta.get("intent_details")
    if intent_details is not None:
        if not isinstance(intent_details, list) or len(intent_details) != 0:
            raise SeedSessionError("SeedUnsettledMeta", "seed meta.json must have empty intent_details")
    pending_bg = meta.get("pending_bg")
    if pending_bg is not None:
        if not isinstance(pending_bg, list) or len(pending_bg) != 0:
            raise SeedSessionError("SeedUnsettledMeta", "seed meta.json must have empty pending_bg")

    private_names: set[str] = set(_RESERVED_SECRET_ENV_NAMES)
    raw_private_env = meta.get("private_env", [])
    if not isinstance(raw_private_env, list):
        raise SeedSessionError("SeedPrivateEnvLeak", "seed meta.json private_env must be a list")
    for item in raw_private_env:
        if not isinstance(item, str) or "=" in item or not _ENV_NAME_RE.match(item):
            raise SeedSessionError("SeedPrivateEnvLeak", f"seed meta.json private_env has unsafe entry {item!r}")
        private_names.add(item)

    # 3. Read & validate session.jsonl line by line.
    journal_path = seed_real / "session.jsonl"
    if not journal_path.is_file():
        raise SeedSessionError("SeedSessionInvalid", f"seed_session missing session.jsonl: {seed_src}")
    try:
        journal_raw, _ = read_regular_file_safe(
            journal_path,
            label="seed_session/session.jsonl",
            max_bytes=MAX_SEED_JOURNAL_BYTES,
            root=seed_real,
            nofollow_leaf=True,
        )
    except (SchemaError, SafetyError) as exc:
        raise SeedSessionError("SeedSessionInvalid", f"invalid seed session.jsonl: {exc}") from exc

    try:
        journal_text = journal_raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise SeedSessionError("SeedSessionInvalid", f"seed session.jsonl invalid UTF-8: {exc}") from exc

    raw_lines = [ln for ln in journal_text.splitlines() if ln != ""]
    if not raw_lines:
        raise SeedSessionError("SeedSessionInvalid", "seed session.jsonl is empty")

    parsed_lines: list[tuple[str, dict[str, Any]]] = []
    allowed_blobs: set[str] = set()
    referenced_archives: set[str] = set()
    orig_root: str | None = None

    for line_no, raw_line in enumerate(raw_lines, start=1):
        try:
            rec = parse_strict_json(raw_line, label=f"seed_session/session.jsonl:{line_no}")
        except SchemaError as exc:
            raise SeedSessionError("SeedSessionInvalid", f"seed session.jsonl line {line_no}: {exc}") from exc
        if not isinstance(rec, dict) or not isinstance(rec.get("nodes"), list):
            raise SeedSessionError("SeedSessionInvalid", f"seed session.jsonl line {line_no}: invalid record shape")

        for node in rec["nodes"]:
            if not isinstance(node, dict) or not isinstance(node.get("kind"), dict):
                raise SeedSessionError("SeedSessionInvalid", f"seed session.jsonl line {line_no}: invalid node")
            kind = node["kind"]
            if "session_init" in kind:
                init = kind["session_init"]
                if not isinstance(init, dict) or not isinstance(init.get("initial_shell"), dict):
                    raise SeedSessionError("SeedSessionInvalid", "invalid session_init node")
                cwd_val = init["initial_shell"].get("cwd")
                if not isinstance(cwd_val, str) or len(cwd_val) == 0:
                    raise SeedSessionError("SeedSessionInvalid", "session_init.initial_shell.cwd must be non-empty string")
                if orig_root is None:
                    orig_root = cwd_val
                key_names = init.get("key_names", [])
                if not isinstance(key_names, list):
                    raise SeedSessionError("SeedPrivateEnvLeak", "session_init.key_names must be a list")
                for kn in key_names:
                    if not isinstance(kn, str) or "=" in kn or not _ENV_NAME_RE.match(kn):
                        raise SeedSessionError("SeedPrivateEnvLeak", f"session_init.key_names has unsafe entry {kn!r}")
                    private_names.add(kn)
                _check_env_delta_no_secrets(
                    init["initial_shell"].get("env_delta", []),
                    private_names,
                    label=f"session.jsonl:{line_no}:session_init",
                )
            elif "model_turn" in kind:
                mt = kind["model_turn"]
                if isinstance(mt, dict):
                    opaque = mt.get("opaque_blobs", [])
                    if not isinstance(opaque, list) or len(opaque) != 0:
                        raise SeedSessionError(
                            "SeedOpaqueBlobsForbidden",
                            f"seed session.jsonl line {line_no}: model_turn.opaque_blobs must be empty",
                        )
            elif "context_edit" in kind:
                ce = kind["context_edit"]
                if not isinstance(ce, dict) or "snapshot_blob" not in ce:
                    raise SeedSessionError("SeedSessionInvalid", f"line {line_no}: invalid context_edit")
                allowed_blobs.add(_blob_hash_hex(ce["snapshot_blob"], label=f"line {line_no} context_edit"))
            elif "user_message" in kind:
                um = kind["user_message"]
                if isinstance(um, dict):
                    for img in um.get("images", []):
                        if isinstance(img, dict) and "blob" in img:
                            allowed_blobs.add(_blob_hash_hex(img["blob"], label=f"line {line_no} user_message.images"))
                    shell_cmd = um.get("shell")
                    if isinstance(shell_cmd, dict):
                        ns = shell_cmd.get("next_shell")
                        if isinstance(ns, dict):
                            _check_env_delta_no_secrets(
                                ns.get("env_delta", []),
                                private_names,
                                label=f"session.jsonl:{line_no}:user_message.shell",
                            )
                        sp = shell_cmd.get("spill_path")
                        if isinstance(sp, str) and sp:
                            referenced_archives.add(sp)
            elif "tool_exec" in kind:
                te = kind["tool_exec"]
                if isinstance(te, dict):
                    ns = te.get("next_shell")
                    if isinstance(ns, dict):
                        _check_env_delta_no_secrets(
                            ns.get("env_delta", []),
                            private_names,
                            label=f"session.jsonl:{line_no}:tool_exec",
                        )
                    sp = te.get("spill_path")
                    if isinstance(sp, str) and sp:
                        referenced_archives.add(sp)
            elif "background_result" in kind:
                bg = kind["background_result"]
                if isinstance(bg, dict):
                    arc = bg.get("archive")
                    if isinstance(arc, str) and arc:
                        referenced_archives.add(arc)

        parsed_lines.append((raw_line, rec))

    if orig_root is None:
        raise SeedSessionError("SeedSessionInvalid", "seed session.jsonl missing session_init")

    # Re-scan env_delta once `private_names` is complete across all lines.
    for line_no, (_, rec) in enumerate(parsed_lines, start=1):
        for node in rec["nodes"]:
            kind = node["kind"]
            if "session_init" in kind:
                _check_env_delta_no_secrets(
                    kind["session_init"]["initial_shell"].get("env_delta", []),
                    private_names,
                    label=f"session.jsonl:{line_no}:session_init",
                )
            elif "tool_exec" in kind and isinstance(kind["tool_exec"].get("next_shell"), dict):
                _check_env_delta_no_secrets(
                    kind["tool_exec"]["next_shell"].get("env_delta", []),
                    private_names,
                    label=f"session.jsonl:{line_no}:tool_exec",
                )
            elif "user_message" in kind and isinstance(kind["user_message"].get("shell"), dict):
                ns = kind["user_message"]["shell"].get("next_shell")
                if isinstance(ns, dict):
                    _check_env_delta_no_secrets(
                        ns.get("env_delta", []),
                        private_names,
                        label=f"session.jsonl:{line_no}:user_message.shell",
                    )

    # Check raw text of meta.json and session.jsonl for secret leaks.
    _check_text_no_secret_leaks(
        meta_raw.decode("utf-8"),
        private_names=private_names,
        active_secrets=active_secrets,
        label="seed_session/meta.json",
    )
    _check_text_no_secret_leaks(
        journal_text,
        private_names=private_names,
        active_secrets=active_secrets,
        label="seed_session/session.jsonl",
    )

    # 4. Validate blobs/ contents strictly: only context_edit.snapshot_blob and user_message.images blobs allowed.
    blobs_to_copy: dict[str, bytes] = {}
    blobs_src = seed_real / "blobs"
    if os.path.lexists(blobs_src):
        if not blobs_src.is_dir():
            raise SeedSessionError("SeedSessionInvalid", "seed_session/blobs is not a directory")
        with os.scandir(blobs_src) as it:
            for entry in sorted(it, key=lambda e: e.name):
                entry_path = Path(entry.path)
                st = os.lstat(entry_path)
                if not stat.S_ISREG(st.st_mode):
                    raise SeedSessionError("SeedUnsafeFile", f"seed_session/blobs contains non-regular entry: {entry.name}")
                if entry.name not in allowed_blobs:
                    raise SeedSessionError(
                        "SeedOpaqueBlobsForbidden",
                        f"seed_session/blobs contains unpermitted blob {entry.name!r}",
                    )
                blob_bytes, _ = read_regular_file_safe(
                    entry_path,
                    label=f"seed_session/blobs/{entry.name}",
                    max_bytes=MAX_SEED_JOURNAL_BYTES,
                    root=seed_real,
                    nofollow_leaf=True,
                )
                if hashlib.sha256(blob_bytes).hexdigest() != entry.name:
                    raise SeedSessionError("SeedBlobCorrupt", f"seed_session/blobs/{entry.name} hash mismatch")
                try:
                    blob_text = blob_bytes.decode("utf-8")
                except UnicodeDecodeError:
                    blob_text = None
                if blob_text is not None:
                    _check_text_no_secret_leaks(
                        blob_text,
                        private_names=private_names,
                        active_secrets=active_secrets,
                        label=f"seed_session/blobs/{entry.name}",
                    )
                blobs_to_copy[entry.name] = blob_bytes

    # 5. Rewrite cwd fields in session.jsonl & recompute record hashes for modified lines only.
    target_workdir = slot.real_worktree()
    rewritten_lines: list[str] = []
    for raw_line, rec in parsed_lines:
        modified = False
        for node in rec["nodes"]:
            kind = node["kind"]
            if "session_init" in kind:
                init_shell = kind["session_init"]["initial_shell"]
                if init_shell["cwd"] != target_workdir:
                    init_shell["cwd"] = target_workdir
                    modified = True
            elif "tool_exec" in kind:
                te = kind["tool_exec"]
                if isinstance(te.get("effective_cwd"), str):
                    new_cwd = _rewrite_cwd_value(te["effective_cwd"], orig_root, target_workdir)
                    if new_cwd != te["effective_cwd"]:
                        te["effective_cwd"] = new_cwd
                        modified = True
                ns = te.get("next_shell")
                if isinstance(ns, dict) and isinstance(ns.get("cwd"), str):
                    new_ns_cwd = _rewrite_cwd_value(ns["cwd"], orig_root, target_workdir)
                    if new_ns_cwd != ns["cwd"]:
                        ns["cwd"] = new_ns_cwd
                        modified = True
            elif "user_message" in kind and isinstance(kind["user_message"].get("shell"), dict):
                te = kind["user_message"]["shell"]
                if isinstance(te.get("effective_cwd"), str):
                    new_cwd = _rewrite_cwd_value(te["effective_cwd"], orig_root, target_workdir)
                    if new_cwd != te["effective_cwd"]:
                        te["effective_cwd"] = new_cwd
                        modified = True
                ns = te.get("next_shell")
                if isinstance(ns, dict) and isinstance(ns.get("cwd"), str):
                    new_ns_cwd = _rewrite_cwd_value(ns["cwd"], orig_root, target_workdir)
                    if new_ns_cwd != ns["cwd"]:
                        ns["cwd"] = new_ns_cwd
                        modified = True

        if modified:
            canon_nodes = json.dumps(rec["nodes"], separators=(",", ":"), ensure_ascii=False).encode("utf-8")
            rec["hash"] = hashlib.sha256(canon_nodes).hexdigest()
            rewritten_lines.append(json.dumps(rec, separators=(",", ":"), ensure_ascii=False))
        else:
            rewritten_lines.append(raw_line)

    # 6. Rewrite meta.json: clear git_* and rewrite cwd.
    meta["git_branch"] = ""
    meta["git_worktree"] = ""
    meta["git_common_dir"] = ""
    if isinstance(meta.get("cwd"), str) and meta["cwd"]:
        meta["cwd"] = _rewrite_cwd_value(meta["cwd"], orig_root, target_workdir)

    # 7. Install into slot/xdg_data/hanu/sessions/<project_key>/seed/ with 0700/0600 permissions.
    dest_dir = slot.seed_session_dir()
    _rmtree_force(dest_dir)
    _mkdir_0700(dest_dir)
    _mkdir_0700(dest_dir / "blobs")
    _mkdir_0700(dest_dir / "working")

    meta_out = json.dumps(meta, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    journal_out = ("\n".join(rewritten_lines) + "\n").encode("utf-8")
    _write_0600(dest_dir / "meta.json", meta_out)
    _write_0600(dest_dir / "session.jsonl", journal_out)
    for blob_name, blob_bytes in blobs_to_copy.items():
        _write_0600(dest_dir / "blobs" / blob_name, blob_bytes)

    # Copy any referenced spill archives under artifacts/ if present.
    artifacts_src = seed_real / "artifacts"
    if referenced_archives and artifacts_src.is_dir():
        for ref in sorted(referenced_archives):
            leaf = os.path.basename(ref)
            if ref.startswith("artifacts/bg/"):
                cand = artifacts_src / "bg" / leaf
                dst = dest_dir / "artifacts" / "bg" / leaf
            else:
                cand = artifacts_src / leaf
                dst = dest_dir / "artifacts" / leaf
            if cand.is_file():
                raw_arc, _ = read_regular_file_safe(
                    cand,
                    label=f"seed_session/{ref}",
                    max_bytes=MAX_SEED_JOURNAL_BYTES,
                    root=seed_real,
                    nofollow_leaf=True,
                )
                _write_0600(dst, raw_arc)

    return dest_dir


def verify_seed_session(
    hanu_bin: Path,
    slot: NeutralSlot,
    arm_env: dict[str, str],
    *,
    timeout_s: int = 20,
) -> dict[str, Any]:
    """Verify materialized seed session via `hanu session show seed -f json`, requiring `complete == True`."""
    try:
        proc = subprocess.run(
            [os.fspath(hanu_bin), "session", "show", "seed", "-f", "json"],
            cwd=slot.real_worktree(),
            env=arm_env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout_s,
        )
    except subprocess.TimeoutExpired as exc:
        raise SeedSessionError("SeedSessionInvalid", f"hanu session show seed timed out after {timeout_s}s") from exc
    except OSError as exc:
        raise SeedSessionError("SeedSessionInvalid", f"failed to launch hanu for seed verification: {exc}") from exc

    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()[:300]
        raise SeedSessionError("SeedSessionInvalid", f"hanu session show seed exited {proc.returncode}: {detail}")

    try:
        info = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise SeedSessionError("SeedSessionInvalid", f"hanu session show seed returned invalid JSON: {exc}") from exc

    if not isinstance(info, dict) or info.get("complete") is not True:
        raise SeedSessionError(
            "SeedSessionInvalid",
            f"seed session failed verification (complete={info.get('complete') if isinstance(info, dict) else None!r})",
        )
    return info


def _hash_tree(hasher: hashlib._Hash, root: Path, *, tag: str) -> None:
    hasher.update(f"TREE:{tag}\n".encode("utf-8"))
    if not root.exists():
        hasher.update(b"ABSENT\n")
        return
    root_real = Path(os.path.realpath(root))
    for cur_str, dirs, files in os.walk(root_real, topdown=True, followlinks=False):
        dirs.sort()
        files.sort()
        cur_p = Path(cur_str)
        rel_dir = cur_p.relative_to(root_real).as_posix()
        hasher.update(f"D:{rel_dir}\n".encode("utf-8"))
        for name in dirs:
            dp = cur_p / name
            if os.path.islink(dp):
                rel = dp.relative_to(root_real).as_posix()
                hasher.update(f"L:{rel}->{os.readlink(dp)}\n".encode("utf-8"))
        for name in files:
            fp = cur_p / name
            rel = fp.relative_to(root_real).as_posix()
            st = os.lstat(fp)
            if stat.S_ISLNK(st.st_mode):
                hasher.update(f"L:{rel}->{os.readlink(fp)}\n".encode("utf-8"))
            else:
                exec_flag = "x" if (st.st_mode & 0o100) else "-"
                fh = hashlib.sha256()
                with open(fp, "rb") as f:
                    while True:
                        chunk = f.read(65536)
                        if not chunk:
                            break
                        fh.update(chunk)
                hasher.update(f"F:{rel}:{exec_flag}:{st.st_size}:{fh.hexdigest()}\n".encode("utf-8"))


def compute_input_digest(slot: NeutralSlot, case: CaseSpec) -> str:
    """Compute deterministic SHA-256 over materialized slot/worktree + seed_session + task.md + checks/."""
    h = hashlib.sha256()
    _hash_tree(h, slot.worktree, tag="worktree")
    if case.seed_session_dir is not None:
        _hash_tree(h, slot.seed_session_dir(), tag="seed_session")
    else:
        h.update(b"TREE:seed_session\nNONE\n")
    h.update(f"TASK:{len(case.task_bytes)}:{hashlib.sha256(case.task_bytes).hexdigest()}\n".encode("utf-8"))
    h.update(b"CHECKS\n")
    for chk in case.checks:
        chk_hash = "NONE"
        if chk.resolved_path is not None and chk.resolved_path.is_file():
            chk_hash = hashlib.sha256(chk.resolved_path.read_bytes()).hexdigest()
        line = json.dumps(
            [chk.id, chk.rel_path, chk.runner_kind, chk.timeout_s, chk.broken_reason, chk_hash],
            separators=(",", ":"),
            ensure_ascii=False,
        )
        h.update((line + "\n").encode("utf-8"))
    return h.hexdigest()


def _copy_tree_private(src: Path, dst: Path) -> None:
    """Copy a post-run tree into an archive directory with owner-only 0700/0600 permissions."""
    _mkdir_0700(dst)
    src_real = Path(os.path.realpath(src))
    for cur_str, dirs, files in os.walk(src_real, topdown=True, followlinks=False):
        dirs.sort()
        files.sort()
        cur_p = Path(cur_str)
        rel = cur_p.relative_to(src_real)
        dst_cur = dst if rel == Path(".") else (dst / rel)
        _mkdir_0700(dst_cur)
        for name in dirs:
            dp = cur_p / name
            if os.path.islink(dp):
                os.symlink(os.readlink(dp), dst_cur / name)
        for name in files:
            fp = cur_p / name
            dst_fp = dst_cur / name
            st = os.lstat(fp)
            if stat.S_ISLNK(st.st_mode):
                os.symlink(os.readlink(fp), dst_fp)
            elif stat.S_ISREG(st.st_mode):
                with open(fp, "rb") as rf:
                    data = rf.read()
                _write_0600(dst_fp, data)
                if st.st_mode & 0o100:
                    os.chmod(dst_fp, 0o700)


def archive_arm_slot(
    slot: NeutralSlot,
    dest_dir: Path,
    *,
    arm_session_dir: Path | None,
    events_bytes: bytes,
    stderr_bytes: bytes,
    result_obj: dict[str, Any] | None,
    checks_report: list[dict[str, Any]],
    arm_summary: dict[str, Any],
) -> Path:
    """Archive slot artifacts to `<artifacts_dir>/<case_id>/pair-<i:02d>-<arm>/` (0700/0600)."""
    _rmtree_force(dest_dir)
    _mkdir_0700(dest_dir)

    if slot.worktree.is_dir():
        _copy_tree_private(slot.worktree, dest_dir / "worktree")
    if arm_session_dir is not None and arm_session_dir.is_dir():
        _copy_tree_private(arm_session_dir, dest_dir / "session")

    _write_0600(dest_dir / "events.jsonl", events_bytes)
    _write_0600(dest_dir / "stderr.log", stderr_bytes)
    _write_0600(
        dest_dir / "result.json",
        (json.dumps(result_obj if result_obj is not None else {}, indent=2, ensure_ascii=False) + "\n").encode("utf-8"),
    )
    _write_0600(
        dest_dir / "checks.json",
        (json.dumps(checks_report, indent=2, ensure_ascii=False) + "\n").encode("utf-8"),
    )
    _write_0600(
        dest_dir / "arm.json",
        (json.dumps(arm_summary, indent=2, ensure_ascii=False) + "\n").encode("utf-8"),
    )
    return dest_dir
