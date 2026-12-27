"""Publish a complete set of builder images, or one line, without following links in the QA tree.

    builder_shots.py <workspace> <repo> <number> <head> <image>...
    builder_shots.py <workspace> <repo> <number> <head> --why <one line>

Pictures go to the dashboard's qa-builder-<repo>.shots folder, named for the head. The line (--why) says why there is
nothing to see at that head: it goes to qa-builder-<repo>.why-<head>.txt in the PR's folder, beside the shots and never in
them. Both are bound to the head, so a later head shows neither (lib/qa-record.sh cel qa shots).
"""
import fcntl
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

MAX_BYTES = 25 * 1024 * 1024  # dashboard pr-media limit
MAX_WHY = 200  # characters in the one line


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


def enter_pr_folder(workspace, number):
    """Make .cel/reviews/pr-<number> (every part a plain directory, never a link) and step into it."""
    os.umask(0o077)
    os.chdir(workspace)
    for part in ('.cel', 'reviews', f'pr-{number}'):
        Path(part).mkdir(exist_ok=True)
        fd = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW)
        os.fchdir(fd)
        os.close(fd)


def publish(workspace, repo, number, head, *files):
    sources = [Path(p).absolute() for p in files]
    enter_pr_folder(workspace, number)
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


def publish_why(workspace, repo, number, head, text):
    if not text or len(text) > MAX_WHY or text != text.strip() or any(ord(c) < 32 or ord(c) == 127 for c in text):
        raise ValueError(f'the line must be one line of 1 to {MAX_WHY} characters')
    enter_pr_folder(workspace, number)
    fcntl.flock(os.open('.', os.O_DIRECTORY), fcntl.LOCK_EX)
    fd, tmp = tempfile.mkstemp(dir='.', prefix='.why-')
    with os.fdopen(fd, 'w', encoding='utf-8') as file:
        file.write(text + '\n')
    os.replace(tmp, f'qa-builder-{repo}.why-{head}.txt')


if __name__ == '__main__':
    try:
        if len(sys.argv) == 7 and sys.argv[5] == '--why':
            publish_why(*sys.argv[1:5], sys.argv[6])
        else:
            publish(*sys.argv[1:])
    except (OSError, ValueError) as error:
        sys.exit(f'cel qa shots: {error}')
