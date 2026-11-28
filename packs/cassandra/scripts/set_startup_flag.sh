#!/usr/bin/env bash
set -euo pipefail

exec python3 -I - "$@" <<'PY'
import fcntl
import json
import os
import re
import stat
import sys
import tempfile

try:
    import yaml
except ImportError:
    sys.exit("Startup flag edits require PyYAML for python3.")

setting, requested = sys.argv[1:]
name_pattern = r"[a-z][a-z0-9_]{0,127}"
value_pattern = r"[A-Za-z0-9_+.-]{1,128}"
if not re.fullmatch(name_pattern, setting) or yaml.safe_load(setting) != setting:
    sys.exit("Invalid setting name.")

def label(value):
    if type(value) is bool:
        return "true" if value else "false"
    return str(value)

def tuning_choices():
    try:
        config = json.loads(os.environ.get("CASSANDRA_TUNING_VALUES", "{}"))
        options = config.get(setting) if isinstance(config, dict) else None
        if not isinstance(options, list) or not options:
            sys.exit("Setting has no delegated tuning values on this runner.")
        choices = {}
        for value in options:
            text = label(value)
            if type(value) not in (bool, int, float, str) or not re.fullmatch(value_pattern, text) or text in choices:
                sys.exit("Invalid or ambiguous runner tuning choices.")
            # Reject nonfinite numbers, which are outside the JSON contract.
            json.dumps(value, allow_nan=False)
            choices[text] = value
        return choices
    except (RecursionError, ValueError):
        sys.exit("Invalid runner tuning configuration.")

choices = tuning_choices()
if requested != "@default" and requested not in choices:
    sys.exit("Value is outside the delegated tuning choices.")

def updated_source(source):
    # Compose nodes without constructing objects. Slice the original text at
    # the scalar marks so comments, quoting elsewhere, and line endings survive.
    if any(isinstance(t, (yaml.AnchorToken, yaml.AliasToken, yaml.TagToken)) for t in yaml.scan(source)):
        sys.exit("Config anchors, aliases and explicit tags are unsupported.")
    root = yaml.compose(source, Loader=yaml.SafeLoader)
    if not isinstance(root, yaml.MappingNode):
        sys.exit("Expected one top-level YAML mapping.")
    seen = set()
    target = None
    for key, value in root.value:
        if key.tag != "tag:yaml.org,2002:str" or key.value in seen:
            sys.exit("Ambiguous top-level config keys.")
        seen.add(key.value)
        if key.value == setting:
            target = key, value

    marker = "  # emisar startup override"
    if requested != "@default":
        value = choices[requested]
        literal = json.dumps(value) if isinstance(value, str) else yaml.safe_dump(value).splitlines()[0]
    if target is None:
        if requested == "@default":
            return source, "@default"
        if root.flow_style or root.start_mark.column != 0:
            sys.exit("Adding an override requires a top-level block mapping at column zero.")
        start = root.start_mark.index
        newline = "\r\n" if "\r\n" in source else "\n"
        return source[:start] + f"{setting}: {literal}{marker}{newline}" + source[start:], "@default"

    key, scalar = target
    if not isinstance(scalar, yaml.ScalarNode) or scalar.start_mark.line != scalar.end_mark.line:
        sys.exit("Setting must be a single-line scalar.")
    start, end = scalar.start_mark.index, scalar.end_mark.index
    old = yaml.safe_load(source[start:end])
    previous = label(old)
    if previous not in choices or type(old) != type(choices[previous]):
        sys.exit("Existing value must be a delegated choice for rollback.")
    if requested == previous:
        return source, previous
    if requested == "@default":
        line_start = key.start_mark.index
        suffix = re.match(re.escape(marker) + r"\r?\n", source[end:])
        if not suffix or key.start_mark.column != 0 or source[line_start:start] != setting + ": ":
            sys.exit("Only a pack-added override can be cleared.")
        return source[:line_start] + source[end + suffix.end():], previous
    return source[:start] + literal + source[end:], previous

def edit(directory):
    # Lock a stable inode across rename so concurrent pack edits serialize.
    fcntl.flock(directory, fcntl.LOCK_EX)
    os.fchdir(directory)
    name = "cassandra.yaml"
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as original:
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode) or before.st_nlink != 1:
            sys.exit("Expected a regular, single-link cassandra.yaml.")
        raw = original.read(1048577)
        if len(raw) > 1048576:
            sys.exit("Config exceeds 1 MiB.")
        source = raw.decode("utf-8")
        updated, previous = updated_source(source)
        if updated == source:
            return previous, "unchanged"
        data = updated.encode("utf-8")
        if len(data) > 1048576:
            sys.exit("Updated config exceeds 1 MiB.")
        with tempfile.NamedTemporaryFile(dir=".", delete=False) as replacement:
            temp = replacement.name
            try:
                replacement.write(data)
                replacement.flush()
                new_fd = replacement.fileno()
                fresh = os.fstat(new_fd)
                if (fresh.st_uid, fresh.st_gid) != (before.st_uid, before.st_gid):
                    os.fchown(new_fd, before.st_uid, before.st_gid)
                os.fchmod(new_fd, stat.S_IMODE(before.st_mode))
                attrs = set(os.listxattr(fd))
                for attr in set(os.listxattr(new_fd)) - attrs:
                    os.removexattr(new_fd, attr)
                for attr in attrs:
                    value = os.getxattr(fd, attr)
                    if attr not in os.listxattr(new_fd) or os.getxattr(new_fd, attr) != value:
                        os.setxattr(new_fd, attr, value)
                os.fsync(new_fd)
                current = os.stat(name, follow_symlinks=False)
                if not os.path.samestat(before, current) or before.st_ctime_ns != current.st_ctime_ns:
                    sys.exit("Config changed during edit.")
                os.replace(temp, name)
                temp = None
                os.fsync(directory)
            finally:
                if temp is not None:
                    os.unlink(temp)
        return previous, "changed"

try:
    path = os.environ.get("CASSANDRA_CONF") or "/etc/cassandra"
    directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        # The published grant isolates the writable YAML from sibling configs.
        # Follow only its exact relative link. edit() still opens the file
        # without following links, including links inside the managed directory.
        if os.path.islink(os.path.join(path, "cassandra.yaml")):
            if os.readlink("cassandra.yaml", dir_fd=directory) != "emisar-tuning/cassandra.yaml":
                sys.exit("Unsupported cassandra.yaml symlink.")
            managed = os.open("emisar-tuning", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory)
            directory = managed
        previous, result = edit(directory)
    finally:
        os.close(directory)
except (yaml.YAMLError, UnicodeError, RecursionError, ValueError):
    sys.exit("Invalid or unsupported Cassandra YAML.")
except OSError as exc:
    sys.exit("Config file operation failed: " + exc.strerror)
print(f"{result} {setting} previous={previous} requested={requested} (on disk)")
PY
