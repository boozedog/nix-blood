import json
import os
import stat
import sys

EXCLUDED_DIRS = {".git", ".direnv", ".blood", "node_modules"}
RESERVED = {"blood-lint.json", "package.blood", "workspace.blood"}


def check_target_symlinks(raw):
    if raw == "":
        raise ValueError("empty target")
    stripped = raw.rstrip("/")
    if stripped == "":
        stripped = "/"
    if os.path.isabs(stripped):
        cur = "/"
        parts = [part for part in stripped.split("/") if part != ""]
        for part in parts:
            if part == ".":
                continue
            cur = os.path.join(cur, part)
            if os.path.islink(cur):
                raise ValueError(
                    f"{raw}: symlink component is forbidden: {cur}"
                )
    else:
        cur = "."
        for part in stripped.split("/"):
            if part in ("", "."):
                continue
            cur = os.path.join(cur, part)
            if os.path.islink(cur):
                raise ValueError(
                    f"{raw}: symlink component is forbidden: {cur}"
                )


def resolve_target(raw):
    check_target_symlinks(raw)
    path = os.path.normpath(raw)
    if not os.path.isabs(path):
        path = os.path.abspath(path)
    return path


def read_regular_bytes(path, label):
    flags = os.O_RDONLY | os.O_NOFOLLOW
    try:
        fd = os.open(path, flags)
    except OSError as exc:
        raise ValueError(f"{path}: cannot open {label}: {exc}")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError(f"{path}: {label} must be a regular file")
        handle = os.fdopen(fd, "rb")
        fd = -1
        with handle:
            return handle.read()
    except ValueError:
        raise
    except OSError as exc:
        raise ValueError(f"{path}: cannot read {label}: {exc}")
    finally:
        if fd >= 0:
            os.close(fd)


def decode_json_text(path, raw):
    if raw.startswith(b"\xef\xbb\xbf"):
        raise ValueError(f"{path}: UTF-8 BOM is forbidden")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ValueError(f"{path}: not UTF-8: {exc}")
    if text.startswith("\ufeff"):
        raise ValueError(f"{path}: UTF-8 BOM is forbidden")
    return text


def parse_strict_json(path, text):
    def no_duplicate_keys(pairs):
        obj = {}
        for key, value in pairs:
            if key in obj:
                raise ValueError(f"duplicate key {key!r}")
            obj[key] = value
        return obj

    def reject_constant(value):
        raise ValueError(f"invalid JSON constant {value!r}")

    try:
        return json.loads(
            text,
            object_pairs_hook=no_duplicate_keys,
            parse_constant=reject_constant,
        )
    except ValueError as exc:
        raise ValueError(f"{path}: invalid JSON: {exc}")
    except Exception as exc:
        raise ValueError(f"{path}: invalid JSON: {exc}")


def validate_config_file(path):
    raw = read_regular_bytes(path, "blood-lint.json")
    text = decode_json_text(path, raw)
    data = parse_strict_json(path, text)
    if type(data) is not dict:
        raise ValueError(f"{path}: must be a JSON object")
    if set(data) != {"lexicon"}:
        extra = sorted(set(data) - {"lexicon"})
        missing = sorted({"lexicon"} - set(data))
        detail = []
        if extra:
            detail.append("unexpected keys: " + ", ".join(extra))
        if missing:
            detail.append("missing keys: " + ", ".join(missing))
        suffix = f" ({'; '.join(detail)})" if detail else ""
        raise ValueError(
            f"{path}: only {{\"lexicon\": true}} is permitted{suffix}"
        )
    lexicon = data["lexicon"]
    if not (type(lexicon) is bool and lexicon is True):
        raise ValueError(f"{path}: lexicon must be boolean true")


def scan_configs(targets):
    errors = []
    seen_errors = set()
    configs = set()
    package_roots = set()
    workspace_roots = set()
    walked = set()
    upward_checked = set()
    scheduled = set()
    pending = []

    def add_error(message):
        if message not in seen_errors:
            seen_errors.add(message)
            errors.append(message)

    def schedule(path):
        if path not in scheduled:
            scheduled.add(path)
            pending.append(path)

    def register_upward(directory):
        cur = os.path.abspath(directory)
        while True:
            if cur not in upward_checked:
                upward_checked.add(cur)
                ws = os.path.join(cur, "workspace.blood")
                try:
                    st = os.lstat(ws)
                except FileNotFoundError:
                    pass
                except OSError as exc:
                    add_error(f"{ws}: cannot stat: {exc}")
                else:
                    if stat.S_ISLNK(st.st_mode):
                        add_error(
                            f"{ws}: symlinked workspace.blood is forbidden"
                        )
                    elif not stat.S_ISREG(st.st_mode):
                        add_error(
                            f"{ws}: workspace.blood must be a regular file"
                        )
                    else:
                        workspace_roots.add(cur)
            if cur == "/":
                break
            parent = os.path.dirname(cur)
            if parent == cur:
                break
            cur = parent

    def walk(root):
        if root in walked:
            return
        walked.add(root)
        subdirs = []
        try:
            with os.scandir(root) as it:
                entries = sorted(it, key=lambda entry: entry.name)
                for entry in entries:
                    name = entry.name
                    path = entry.path
                    if name in RESERVED:
                        try:
                            st = os.lstat(path)
                        except OSError as exc:
                            add_error(f"{path}: cannot stat: {exc}")
                            continue
                        if stat.S_ISLNK(st.st_mode):
                            add_error(
                                f"{path}: symlinked {name} is forbidden"
                            )
                            continue
                        if not stat.S_ISREG(st.st_mode):
                            add_error(
                                f"{path}: {name} must be a regular file"
                            )
                            continue
                        if name == "blood-lint.json":
                            configs.add(path)
                        elif name == "package.blood":
                            package_roots.add(root)
                            register_upward(root)
                        else:
                            workspace_roots.add(root)
                            register_upward(root)
                        continue
                    try:
                        if entry.is_symlink():
                            continue
                        if entry.is_dir(follow_symlinks=False):
                            if name in EXCLUDED_DIRS:
                                continue
                            subdirs.append(path)
                    except OSError:
                        continue
        except OSError as exc:
            add_error(f"{root}: cannot walk: {exc}")
            return
        for subdir in subdirs:
            walk(subdir)

    for raw in targets:
        try:
            path = resolve_target(raw)
            st = os.lstat(path)
        except (ValueError, OSError) as exc:
            add_error(str(exc))
            continue
        if stat.S_ISDIR(st.st_mode):
            schedule(path)
            register_upward(path)
        elif stat.S_ISREG(st.st_mode):
            base = os.path.basename(path)
            directory = os.path.dirname(path)
            if base == "blood-lint.json":
                configs.add(path)
                register_upward(directory)
                for manifest, roots in (
                    ("package.blood", package_roots),
                    ("workspace.blood", workspace_roots),
                ):
                    manifest_path = os.path.join(directory, manifest)
                    try:
                        manifest_st = os.lstat(manifest_path)
                    except FileNotFoundError:
                        continue
                    except OSError as exc:
                        add_error(f"{manifest_path}: cannot stat: {exc}")
                        continue
                    if stat.S_ISLNK(manifest_st.st_mode):
                        add_error(
                            f"{manifest_path}: symlinked {manifest} is forbidden"
                        )
                    elif not stat.S_ISREG(manifest_st.st_mode):
                        add_error(
                            f"{manifest_path}: {manifest} must be a regular file"
                        )
                    else:
                        roots.add(directory)
            elif base == "package.blood":
                package_roots.add(directory)
                register_upward(directory)
            elif base == "workspace.blood":
                workspace_roots.add(directory)
                register_upward(directory)
            else:
                add_error(
                    f"{path}: config target must be a directory, "
                    "blood-lint.json, package.blood, or workspace.blood"
                )
        else:
            add_error(f"{path}: unsupported file type")

    while True:
        for workspace in sorted(workspace_roots):
            schedule(workspace)
        if not pending:
            break
        current = pending.pop()
        walk(current)
        register_upward(current)

    for root in sorted(package_roots | workspace_roots):
        config_path = os.path.join(root, "blood-lint.json")
        try:
            st = os.lstat(config_path)
        except FileNotFoundError:
            kinds = []
            if root in package_roots:
                kinds.append("package.blood")
            if root in workspace_roots:
                kinds.append("workspace.blood")
            add_error(
                f"{config_path}: missing (required beside "
                f"{'/'.join(kinds)})"
            )
            continue
        except OSError as exc:
            add_error(f"{config_path}: cannot stat: {exc}")
            continue
        if stat.S_ISLNK(st.st_mode):
            add_error(
                f"{config_path}: symlinked blood-lint.json is forbidden"
            )
            continue
        if not stat.S_ISREG(st.st_mode):
            add_error(f"{config_path}: must be a regular file")
            continue
        configs.add(config_path)

    for path in sorted(configs):
        try:
            validate_config_file(path)
        except ValueError as exc:
            add_error(str(exc))

    return {
        "errors": errors,
        "package_roots": package_roots,
        "workspace_roots": workspace_roots,
    }


def compute_run_roots(package_roots, workspace_roots):
    run_roots = set(workspace_roots)
    for package in package_roots:
        covered = False
        for workspace in workspace_roots:
            prefix = workspace.rstrip("/") + "/"
            if package == workspace or package.startswith(prefix):
                covered = True
                break
        if not covered:
            run_roots.add(package)
    return sorted(run_roots)


def fail_config(errors):
    for error in errors:
        print(f"blood-gate: {error}", file=sys.stderr)
    return 2
