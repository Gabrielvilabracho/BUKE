review_cache() {
  command python3 -I -S -c '
import errno
import hashlib
import json
import os
import secrets
import stat
import subprocess
import sys
from contextlib import contextmanager


VERSION = 1
DIRECTORY = ".buke-cache"


def git_path(option):
    raw = subprocess.check_output(
        ["git", "rev-parse", option], stdin=subprocess.DEVNULL
    )
    if not raw.endswith(b"\n"):
        raise ValueError("invalid Git path")
    return os.path.realpath(os.fsdecode(raw[:-1]))


def identity(info):
    return info.st_dev, info.st_ino


def fingerprint(info):
    return (*identity(info), info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def hash_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        before = os.fstat(stream.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError("not a regular file")
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
        if fingerprint(before) != fingerprint(os.fstat(stream.fileno())):
            raise ValueError("file changed while hashing")
        if fingerprint(before) != fingerprint(os.stat(path)):
            raise ValueError("file replaced while hashing")
    return digest.hexdigest(), fingerprint(before)


def no_extended_acl(fd):
    if sys.platform == "darwin":
        import ctypes

        # Darwin extended ACLs can grant write access despite mode 0600/0700.
        libc = ctypes.CDLL(None, use_errno=True)
        get_acl = libc.acl_get_fd_np
        get_acl.argtypes = (ctypes.c_int, ctypes.c_int)
        get_acl.restype = ctypes.c_void_p
        free_acl = libc.acl_free
        free_acl.argtypes = (ctypes.c_void_p,)
        free_acl.restype = ctypes.c_int
        ctypes.set_errno(0)
        acl = get_acl(fd, 0x100)  # ACL_TYPE_EXTENDED from sys/acl.h
        if acl:
            free_acl(acl)
            return False
        return ctypes.get_errno() == errno.ENOENT
    if sys.platform == "linux":
        acl_names = {"system.posix_acl_access", "system.posix_acl_default", "system.nfs4_acl"}
        return not acl_names.intersection(os.listxattr(fd))
    return False


@contextmanager
def cache_directory(repo_root, git_dir):
    home = os.environ.get("HOME", "")
    if not os.path.isabs(home):
        raise ValueError("no absolute home directory")
    home = os.path.normpath(home)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    home_fd = os.open(home, flags)
    try:
        home_info = os.fstat(home_fd)
        canonical_home = os.path.realpath(home)
        if (home_info.st_uid != os.getuid() or home_info.st_mode & 0o022
                or identity(home_info) != identity(os.stat(canonical_home))):
            raise ValueError("unsafe home directory")
        cache_path = os.path.join(canonical_home, DIRECTORY)
        if any(os.path.commonpath((root, cache_path)) == root for root in (repo_root, git_dir)):
            raise ValueError("cache directory is inside the repository")
        try:
            os.mkdir(DIRECTORY, mode=0o700, dir_fd=home_fd)
        except FileExistsError:
            pass
        directory = os.open(DIRECTORY, flags, dir_fd=home_fd)
        try:
            info = os.fstat(directory)
            if (info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700
                    or not no_extended_acl(directory)):
                raise ValueError("unsafe cache directory")
            yield directory
        finally:
            os.close(directory)
    finally:
        os.close(home_fd)


def approved(directory, key, payload):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        with os.fdopen(os.open(key, flags, dir_fd=directory), "rb") as entry:
            info = os.fstat(entry.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                    or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1
                    or info.st_size != len(payload) or not no_extended_acl(entry.fileno())):
                return False
            return (entry.read(len(payload) + 1) == payload
                    and fingerprint(info) == fingerprint(os.fstat(entry.fileno())))
    except OSError:
        return False


def store(directory, key, payload):
    temporary = "." + secrets.token_hex(16)
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    fd = os.open(temporary, flags, 0o600, dir_fd=directory)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, key, src_dir_fd=directory, dst_dir_fd=directory)
    finally:
        try:
            os.unlink(temporary, dir_fd=directory)
        except FileNotFoundError:
            pass


def main():
    action, mode, provider, review_input, context = sys.argv[1:6]
    repo_root = git_path("--show-toplevel")
    git_dir = git_path("--absolute-git-dir")
    provider_meta = hash_file(provider)
    input_hash, _ = hash_file(review_input)
    material = [VERSION, repo_root, git_dir, identity(os.stat(git_dir)), mode,
                input_hash, provider, os.path.realpath(provider), provider_meta, context]
    key = hashlib.sha256(json.dumps(material, separators=(",", ":")).encode("ascii")).hexdigest()
    payload = (key + " approved\n").encode("ascii")
    os.umask(0o077)
    with cache_directory(repo_root, git_dir) as directory:
        if action == "probe":
            print(("hit:" if approved(directory, key, payload) else "miss:") + key)
        elif action == "store" and key == sys.argv[6]:
            # Recompute after the provider exits; never store under a pre-run key
            # if its input, executable, or repository changed in the meantime.
            store(directory, key, payload)


try:
    main()
except (OSError, ValueError, AttributeError, NotImplementedError, subprocess.SubprocessError):
    sys.exit(1)
' "$@" 2>/dev/null
}
