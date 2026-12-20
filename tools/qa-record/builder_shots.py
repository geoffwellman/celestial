"""Publish a complete set of builder images without following links in the QA tree."""
import fcntl
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

MAX_BYTES = 25 * 1024 * 1024  # dashboard pr-media limit


def copy_image(src, stage, stem):
    fd = os.open(src, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as file:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError(f'{src}: not a regular file')
        data = file.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise ValueError(f'{src}: larger than 25 MiB')
    if data.startswith(b'\x89PNG\r\n\x1a\n') and data[12:16] == b'IHDR':
        ext = 'png'
    elif data.startswith(b'\xff\xd8\xff'):
        ext = 'jpg'
    elif data.startswith(b'RIFF') and data[8:12] == b'WEBP':
        ext = 'webp'
    else:
        raise ValueError(f'{src}: expected a PNG, JPEG or WebP screenshot')
    (stage / f'{stem}.{ext}').write_bytes(data)


def publish(workspace, repo, number, head, *files):
    sources = [Path(p).absolute() for p in files]
    os.umask(0o077)
    os.chdir(workspace)
    for part in ('.cel', 'reviews', f'pr-{number}'):
        Path(part).mkdir(exist_ok=True)
        fd = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW)
        os.fchdir(fd)
        os.close(fd)
    dest = Path(f'qa-builder-{repo}.shots')
    # Only the exact final name is visible to the dashboard. Validate all
    # inputs before replacing anything; serialize submissions for this PR.
    with tempfile.TemporaryDirectory(dir='.') as tmp:
        stage = Path(tmp) / 'new'
        stage.mkdir()
        for i, src in enumerate(sources, 1):
            copy_image(src, stage, f'{i:02d}-{head}')
        # The lock is held by this short-lived CLI process until it exits.
        fcntl.flock(os.open('.', os.O_DIRECTORY), fcntl.LOCK_EX)
        old = Path(tmp) / 'old'
        if dest.is_symlink():
            raise ValueError(f'{dest}: not a plain directory')
        if dest.exists():
            # Only replace our own sets, never an unrelated QA folder.
            for entry in dest.iterdir():
                if not re.fullmatch(r'\d{2}-[0-9a-f]{40}\.(png|jpg|webp)', entry.name) or not stat.S_ISREG(entry.lstat().st_mode):
                    raise ValueError(f'{entry}: unexpected file in builder shots')
            dest.rename(old)
        try:
            stage.rename(dest)
        except OSError:
            if old.exists():
                old.rename(dest)
            raise


if __name__ == '__main__':
    try:
        publish(*sys.argv[1:])
    except (OSError, ValueError) as error:
        sys.exit(f'cel qa shots: {error}')
