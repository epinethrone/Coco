"""Authorized local inference runner (G4 candidate), outside any DB transaction.

Runs one registered local runtime identity as a child process:
- program files are opened without following symlinks, must be regular,
  owned by the user or root, not group/world writable, and must hash to the
  exact SHA-256 digests the local administrator registered (digest is the
  identity, paths are trusted host configuration and never persisted);
- ``verify_isolation(runtime)`` must return True before any spawn. It is the
  installed OS-enforced deny-egress / dedicated runtime identity attestation
  required by ADR-072; no production implementation exists yet, so the
  production default is fail closed;
- on macOS the child additionally runs under ``sandbox-exec`` with network and
  file writes denied (defense in depth, not a substitute for the attestation);
- empty environment (no proxies, credentials, HOME), private empty cwd, no
  inherited descriptors, stderr discarded (no provider error logs), new
  process group killed at completion or at the 30 s monotonic deadline;
- request and response each capped at 64 KiB, one request, no retry here.

No network, remote provider, paid call, tool, shell interpolation or logging
of prompts/evidence. Output bytes are untrusted and validated by the caller.
"""
import hashlib
import os
import selectors
import shutil
import signal
import stat
import subprocess
import tempfile
import time
from typing import NoReturn

MAX_REQUEST_BYTES = 64 * 1024
MAX_RESPONSE_BYTES = 64 * 1024
MAX_PROGRAM_BYTES = 512 * 1024 * 1024
DEADLINE_SECONDS = 60
SANDBOX_EXEC = "/usr/bin/sandbox-exec"
SANDBOX_PROFILE = ("(version 1)(allow default)(deny network*)"
                   "(deny file-write*)(allow file-write* (literal \"/dev/null\"))")


# The Apple adapter is a single executable pinned by digest. The OS model
# service reads its own system frameworks and model caches, while user data
# and temporary directories stay unreadable to the child; only the verified
# executable itself may be read under those prefixes. The boundary is no
# network, no writes, no forks, no user-file reads, plus verified digest.
NATIVE_PROFILE = (
    "(version 1)(allow default)(deny network*)(deny file-write*)"
    "(allow file-write* (literal \"/dev/null\"))(deny process-fork)"
    "(deny file-read-data (subpath \"/Users\") (subpath \"/Volumes\")"
    " (subpath \"/private/tmp\") (subpath \"/private/var/tmp\")"
    " (subpath \"/private/var/folders\"))"
    "(allow file-read-data (literal (param \"MODEL\")))"
)

_MACHO_MAGICS = (
    b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64
    b"\xfe\xed\xfa\xcf",  # MH_CIGAM_64
    b"\xce\xfa\xed\xfe",  # MH_MAGIC
    b"\xfe\xed\xfa\xce",  # MH_CIGAM
)
_FAT_MAGICS = (
    b"\xca\xfe\xba\xbe",  # FAT_MAGIC
    b"\xca\xfe\xba\xbf",  # FAT_MAGIC_64
)


def _is_macho(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    except OSError:
        return False
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            return False
        header = os.read(fd, 8)
    except OSError:
        return False
    finally:
        os.close(fd)
    if len(header) < 4 or not os.access(path, os.X_OK):
        return False
    magic = header[:4]
    if magic in _MACHO_MAGICS:
        return True
    if magic in _FAT_MAGICS and len(header) == 8:
        nfat = int.from_bytes(header[4:8], "big")
        return 1 <= nfat <= 16
    return False


def native_command(path):
    if (type(path) is not str or "\x00" in path or not os.path.isabs(path)
            or os.path.realpath(path) != path):
        _fail("runtime_untrusted")
    return [SANDBOX_EXEC, "-p", NATIVE_PROFILE, "-D", f"MODEL={path}", path]


class InferenceFailure(Exception):
    """Fixed reason code only; never contains output, evidence or paths."""
    def __init__(self, reason, retryable=False):
        super().__init__(reason)
        self.reason = reason
        self.retryable = retryable


def _fail(reason, retryable=False) -> NoReturn:
    raise InferenceFailure(reason, retryable)


def _identity(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns, info.st_mode)


def program_digest(path):
    """(sha256 hex, identity) of a trusted program file; no symlinks."""
    if type(path) is not str or not os.path.isabs(path):
        _fail("runtime_unavailable")
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    except OSError:
        _fail("runtime_unavailable")
    try:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid not in (0, os.getuid())
                or info.st_mode & 0o022 or info.st_size > MAX_PROGRAM_BYTES):
            _fail("runtime_untrusted")
        digest = hashlib.sha256()
        while True:
            chunk = os.read(fd, 1 << 20)
            if not chunk:
                break
            digest.update(chunk)
        if _identity(os.fstat(fd)) != _identity(info):
            _fail("runtime_changed", True)
        return digest.hexdigest(), _identity(info)
    finally:
        os.close(fd)


def _argv(paths):
    if len(paths) == 1:
        return [paths[0]]
    # Interpreter + script: isolated mode, no user site, no bytecode writes.
    return [paths[0], "-I", "-B", paths[1]]


def run_local(runtime, program_paths, request, *, verify_isolation, seconds=DEADLINE_SECONDS,
              sandbox=True):
    """Execute one bounded local inference request; returns raw stdout bytes.

    runtime is the active generation_runtimes record (RunPlan.runtime).
    Raises InferenceFailure with a fixed reason; retryable only for
    transient process/deadline failures.
    """
    deadline = time.monotonic() + min(seconds, DEADLINE_SECONDS)
    if not callable(verify_isolation):
        _fail("local_isolation_unverified")
    digests = runtime.get("program_digests") if isinstance(runtime, dict) else None
    paths = list(program_paths) if isinstance(program_paths, (list, tuple)) else None
    if not digests or not paths or len(digests) != len(paths):
        _fail("runtime_unavailable")
    if type(request) is not bytes or not request or len(request) > MAX_REQUEST_BYTES:
        _fail("request_oversized")
    identities = []
    for path, expected in zip(paths, digests):
        digest, identity = program_digest(path)
        if digest != expected:
            _fail("runtime_digest_mismatch")
        identities.append(identity)
    if verify_isolation(dict(runtime)) is not True:
        _fail("local_isolation_unverified")
    argv = _argv(paths)
    if sandbox:
        if not os.path.exists(SANDBOX_EXEC):
            _fail("sandbox_unavailable")
        # Only the compiled Apple adapter gets the native profile. Generic
        # scripts must keep the workspace profile the rest of the suite expects.
        native = len(paths) == 1 and _is_macho(paths[0])
        argv = (native_command(paths[0]) if native else
                [SANDBOX_EXEC, "-p", SANDBOX_PROFILE] + argv)
    workdir = tempfile.mkdtemp(prefix="coco-gen-")
    os.chmod(workdir, 0o700)
    process = None
    try:
        process = subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            cwd=workdir, env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"}, close_fds=True,
            start_new_session=True)
        output = _exchange(process, request, deadline)
        try:
            code = process.wait(timeout=max(0.0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            _fail("deadline_exceeded", True)
        for path, identity in zip(paths, identities):
            try:
                if _identity(os.lstat(path)) != identity:
                    _fail("runtime_changed", True)
            except OSError:
                _fail("runtime_changed", True)
        if code != 0:
            _fail("runtime_failed", True)
        return bytes(output)
    finally:
        if process is not None:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            for stream in (process.stdin, process.stdout):
                try:
                    if stream is not None:
                        stream.close()
                except OSError:
                    pass
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        shutil.rmtree(workdir, ignore_errors=True)


def _exchange(process, request, deadline):
    selector = selectors.DefaultSelector()
    os.set_blocking(process.stdin.fileno(), False)
    os.set_blocking(process.stdout.fileno(), False)
    selector.register(process.stdin, selectors.EVENT_WRITE)
    selector.register(process.stdout, selectors.EVENT_READ)
    pending = memoryview(request)
    output = bytearray()
    open_streams = 2
    try:
        while open_streams:
            left = deadline - time.monotonic()
            if left <= 0:
                _fail("deadline_exceeded", True)
            for key, _events in selector.select(timeout=left):
                if key.fileobj is process.stdin:
                    try:
                        written = os.write(process.stdin.fileno(), pending[:65536])
                    except BlockingIOError:
                        continue
                    except BrokenPipeError:
                        written = len(pending)
                    pending = pending[written:]
                    if not pending:
                        selector.unregister(process.stdin)
                        process.stdin.close()
                        open_streams -= 1
                else:
                    try:
                        chunk = os.read(process.stdout.fileno(), 65536)
                    except BlockingIOError:
                        continue
                    if not chunk:
                        selector.unregister(process.stdout)
                        open_streams -= 1
                        continue
                    output.extend(chunk)
                    if len(output) > MAX_RESPONSE_BYTES:
                        _fail("response_oversized")
        return output
    finally:
        selector.close()
