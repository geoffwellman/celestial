#!/usr/bin/env python3
"""Set one key's list in a hand-written YAML file, in place (lib/yaml.sh _yaml_set_item_key / _yaml_set_top_key).

Usage: listedit.py <file> <section|-> <item name|-> <key> <json list>

A workspace.yaml is hand-written and commented; a YAML round-trip would delete its comments, so the edit is made
on its lines. The desired list must be the list the key holds now with names added at the end, removed, or both:

  - a name added to a block list is one new line after the list's last item; a name removed loses only its own
    line, and that line's trailing comment with it;
  - a one-line flow list ([a, b]) stays flow, with only the name added or removed;
  - a list that empties takes its key with it, and the key line's trailing comment stays as a standalone line;
  - every other comment and every other line stays as it was.

Refused, with the file left alone and the reason on stderr (exit 1):
  - CRLF line endings (this edit writes LF only);
  - a multi-line flow list, a flow item ({ ... }), a quoted key or name, text after a flow list;
  - a key that is not a list, or a list the parser and this reading disagree about.
Not found: exit 3.

Proof before anything is written: every changed line is inside the key's own span; every comment of the old file, in
order, is in the new one (except the trailing comment of a removed name's line); the parsed document is the old one
with only that key changed; and the new list reads back exactly as asked. The write itself is refused if the file
changed since it was read (the caller holds the workspace lock, so this does not happen between cel writers).
"""
import difflib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile


class Refused(Exception):
    pass


class NotFound(Exception):
    pass


def indent(s):
    return len(s) - len(s.lstrip(" "))


def is_noise(s):
    return s.strip() == "" or s.lstrip().startswith("#")


def split_comment(s):
    """(code, gap, comment): the code without trailing spaces, the spaces before the comment, the comment text."""
    for i, ch in enumerate(s):
        if ch == "#" and (i == 0 or s[i - 1] in " \t"):
            code = s[:i].rstrip(" \t")
            return code, s[len(code):i], s[i:]
    return s.rstrip(" \t"), "", ""


def unquote(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        return v[1:-1]
    return v


def is_dash(s):
    return re.match(r"^ *-( +|$)", s) is not None


# Names that YAML reads as something other than text when written plain (yes, on, null, 123). Such a name is
# written double-quoted, so it reads back as the name the owner gave.
YAML_WORDS = {"y", "n", "yes", "no", "on", "off", "true", "false", "null", "nil", "~"}


def scalar(name):
    if name.lower() in YAML_WORDS or not re.fullmatch(r"[a-z][a-z0-9_-]*", name):
        return json.dumps(name)
    return name


def yq_doc(path):
    try:
        out = subprocess.run(["yq", "-c", ".", path], check=True, capture_output=True, text=True).stdout
    except (subprocess.CalledProcessError, OSError) as e:
        raise Refused("cannot read %s as YAML (%s)" % (path, e))
    # one JSON document per YAML document: a second one means the file holds more than one, which cel does not edit
    decoder = json.JSONDecoder()
    docs, pos = [], 0
    while True:
        while pos < len(out) and out[pos].isspace():
            pos += 1
        if pos >= len(out):
            break
        try:
            value, pos = decoder.raw_decode(out, pos)
        except ValueError:
            raise Refused("cannot read %s as YAML: yq printed text that is not JSON" % path)
        docs.append(value)
    if len(docs) > 1:
        raise Refused("%s holds more than one YAML document (a second one follows a '---' line). cel edits one "
                      "document: merge them by hand, then retry." % path)
    return docs[0] if docs else {}


def section_end(lines, s):
    """The index just past a top-level section's own lines (a '-' at column 0 belongs to the section)."""
    j = s + 1
    while j < len(lines):
        if not is_noise(lines[j]) and indent(lines[j]) == 0 and not lines[j].lstrip().startswith("-"):
            break
        j += 1
    return j


def block_under(lines, k, kcol, end):
    """(last, items): the last non-noise line of the block under the key at line k, and its item lines."""
    last, items = k, []
    j = k + 1
    while j < end:
        ln = lines[j]
        if is_noise(ln):
            j += 1
            continue
        if indent(ln) > kcol or (indent(ln) == kcol and ln.lstrip().startswith("-")):
            last = j
            if ln.lstrip().startswith("-"):
                items.append(j)
            j += 1
            continue
        break
    return last, items


def content_col(line):
    """The column where an item's content starts: after its dash and the spaces that follow it."""
    m = re.match(r"^( *)-( +)", line)
    if m:
        return len(m.group(1)) + 1 + len(m.group(2))
    return indent(line) + 2


def find_key(lines, a, b, col, key):
    """The line holding `key:` at column col in [a, b) (an item's dash line counts at its content column), or None.
    A quoted key is refused, not skipped: it is a key cel would otherwise write a second copy of."""
    quoted = re.compile(r"^\s*(-\s+)?[\"']%s[\"']\s*:" % re.escape(key))
    plain = re.compile(r"^%s:(\s|$)" % re.escape(key))
    found = []
    for i in range(a, b):
        ln = lines[i]
        if quoted.match(ln):
            raise Refused("%s is written in quotes on line %d; cel edits only a plain %s: key" % (key, i + 1, key))
        if is_noise(ln):
            continue
        if i == a and is_dash(ln):
            if plain.match(ln[col:]):
                found.append(i)
        elif indent(ln) == col and plain.match(ln[col:]):
            found.append(i)
    if len(found) > 1:
        raise Refused("%s appears %d times in its scope; cel edits one" % (key, len(found)))
    return found[0] if found else None


def flow_names(inner):
    return [unquote(p.strip()) for p in inner.split(",") if p.strip()]


def locate_item(lines, s, scope_end, section, item, path):
    """(dash line, content column, end) of the item named `item` under section, or raises."""
    dash = None
    for i in range(s + 1, scope_end):
        if is_dash(lines[i]):
            dash = indent(lines[i])
            break
    if dash is None:
        raise NotFound("no entry named %s under %s in %s" % (item, section, path))
    dash_lines = [i for i in range(s + 1, scope_end) if is_dash(lines[i]) and indent(lines[i]) == dash]
    found = []
    for n, i in enumerate(dash_lines):
        end = scope_end
        for j in range(i + 1, scope_end):
            if not is_noise(lines[j]) and indent(lines[j]) <= dash:
                end = j
                break
        col = content_col(lines[i])
        body = lines[i][col:]
        if body.startswith("{"):
            if re.search(r"\bname\s*:\s*[\"']?%s[\"']?\s*[,}]" % re.escape(item), body):
                raise Refused(
                    "%s entry %s is a flow item ({ ... }), which cel cannot edit. Write it by hand in %s: under %s, "
                    "make the %s entry block style (name: %s on its own line, then its other keys), and add or remove "
                    "the names of %s there." % (section, item, path, section, section, item, section))
            continue
        name_val = None
        for k in [i] + [j for j in range(i + 1, end) if not is_noise(lines[j]) and indent(lines[j]) == col]:
            txt = lines[k][col:] if (k == i or indent(lines[k]) == col) else ""
            m = re.match(r"^name\s*:(.*)$", txt)
            if m:
                name_val = unquote(split_comment(m.group(1))[0])
                break
        if name_val == item:
            found.append((i, col, end))
    if not found:
        raise NotFound("no entry named %s under %s in %s" % (item, section, path))
    if len(found) > 1:
        raise Refused("two entries named %s under %s in %s" % (item, section, path))
    return found[0]


def edit(path, section, item, key, want):
    with open(path, "rb") as f:
        raw = f.read()
    if b"\r" in raw:
        raise Refused("%s has CRLF (Windows) line endings: cel edits it with LF only. Convert the file to LF (for "
                      "example: dos2unix %s), then retry." % (path, path))
    text = raw.decode("utf-8")
    trailing_nl = text.endswith("\n")
    lines = text.split("\n")
    if trailing_nl:
        lines.pop()
    doc = yq_doc(path)

    if section == "-":
        scope_a, scope_b, item_at = 0, len(lines), None
        kcol = 0
        k = find_key(lines, 0, len(lines), 0, key)
        parsed = doc.get(key) or []
    else:
        s = None
        for i, ln in enumerate(lines):
            if indent(ln) == 0 and split_comment(ln)[0] == section + ":":
                s = i
                break
        if s is None:
            raise NotFound("no %s: section in %s" % (section, path))
        item_at = locate_item(lines, s, section_end(lines, s), section, item, path)
        kcol = item_at[1]
        k = find_key(lines, item_at[0], item_at[2], kcol, key)
        find_key(lines, item_at[0], item_at[2], kcol, "name")  # a quoted name is refused; a plain one is found
        entries = [e for e in (doc.get(section) or []) if isinstance(e, dict) and e.get("name") == item]
        if len(entries) != 1:
            raise Refused("the parser does not read exactly one %s entry named %s in %s" % (section, item, path))
        parsed = entries[0].get(key) or []
        scope_a, scope_b = item_at[0], item_at[2]

    if not isinstance(parsed, list):
        raise Refused("%s is not a list in %s" % (key, path))
    old = list(parsed)

    # how the file holds the list now, by the same reading: it must agree with the parser
    val, code, comment = "", "", ""
    if k is not None:
        pos = lines[k].index(key + ":", kcol) + len(key) + 1
        code, _, comment = split_comment(lines[k][pos:])
        val = code.strip()
    if k is None:
        file_names = []
    elif val.startswith("["):
        if "]" not in code:
            raise Refused("%s is a multi-line flow list in %s, which cel cannot edit safely: write the list by hand as "
                          "a block list (one '- name' line each), then retry." % (key, path))
        pos_close = code.rindex("]")
        if code[pos_close + 1:].strip():
            raise Refused("%s has text after its list in %s: write it by hand" % (key, path))
        file_names = flow_names(code[code.index("[") + 1:pos_close])
    elif val == "":
        last, items = block_under(lines, k, kcol, scope_b)
        file_names = []
        for j in items:
            body = lines[j].lstrip()[1:].lstrip()
            if body.startswith("{") or body.startswith("["):
                raise Refused("%s has a flow item in %s, which cel cannot edit: write it by hand" % (key, path))
            file_names.append(unquote(split_comment(body)[0]))
    else:
        raise Refused("%s is not a list (%s) in %s: write it by hand" % (key, val, path))
    if file_names != old:
        misread = [x for x in parsed if not isinstance(x, str)] if isinstance(parsed, list) else []
        if misread:
            raise Refused("%s in %s has a name YAML reads as something other than text (%r): write it in quotes, "
                          "like \"%s\", then retry." % (key, path, misread[0], misread[0]))
        raise Refused("cannot read %s's list in %s the way the parser does (%r against %r): edit it by hand"
                      % (key, path, file_names, old))

    if len(set(old)) != len(old) or len(set(want)) != len(want):
        raise Refused("%s has a repeated name; cel edits a list of distinct names" % key)
    removed = [x for x in old if x not in want]
    added = [x for x in want if x not in old]
    if [x for x in old if x in want] + added != want:
        raise Refused("the new %s is not the old one with names added at the end and removed" % key)
    if not removed and not added:
        return None, None

    repl, after, dropped = {}, {}, set()
    first_key = item_at is not None and k == item_at[0]

    if k is None:
        # no key yet: a new block after the item's last line (or at the end of a document with no section)
        if section == "-":
            anchor = last_content(lines, 0, len(lines))
            key_col, item_col = 0, 2
        else:
            anchor = last_content(lines, scope_a, scope_b)
            key_col, item_col = kcol, kcol + 2
        after[anchor] = [" " * key_col + key + ":"] + [" " * item_col + "- " + scalar(n) for n in want]
        touched = [anchor]
    elif val.startswith("["):
        if first_key and not want:
            raise Refused("%s is the first key of its item %s, which cel cannot remove: write it by hand" % (key, item))
        pos_open = lines[k].index("[", lines[k].index(key + ":", kcol))
        pos_close = lines[k].index("]", pos_open)
        if not want:
            repl[k] = [" " * kcol + comment.strip()] if comment else []
        else:
            inner = lines[k][pos_open + 1:pos_close]
            pieces = inner.split(",")
            keep = [p for p in pieces if p.strip() and unquote(p.strip()) not in removed]
            new_inner = ",".join(keep)
            if keep and pieces and unquote(pieces[0].strip()) in removed:
                new_inner = new_inner.lstrip()
            if added:
                sep = ", " if ", " in inner else ","
                base = new_inner.rstrip()
                new_inner = base + sep + sep.join(scalar(n) for n in added) if base.strip() \
                    else ", ".join(scalar(n) for n in added)
            repl[k] = [lines[k][:pos_open] + "[" + new_inner + lines[k][pos_close:]]
        touched = [k]
    else:
        last, items = block_under(lines, k, kcol, scope_b)
        if not want and first_key:
            raise Refused("%s is the first key of its item %s, which cel cannot remove: write it by hand" % (key, item))
        touched = [k]
        for name in removed:
            idx = next((j for j in items if unquote(split_comment(lines[j].lstrip()[1:].lstrip())[0]) == name), None)
            if idx is None:
                raise Refused("cannot find the line of %s in %s" % (name, key))
            repl[idx] = []
            dropped.add(idx)
            touched.append(idx)
        if not want:
            repl[k] = [" " * kcol + comment.strip()] if comment else []
        elif added:
            anchor = items[-1] if items else k
            item_col = indent(lines[anchor]) if items else kcol + 2
            after[anchor] = after.get(anchor, []) + [" " * item_col + "- " + scalar(n) for n in added]
            touched.append(anchor)

    out = []
    for idx, ln in enumerate(lines):
        out.extend(repl[idx] if idx in repl else [ln])
        out.extend(after.get(idx, []))
    new_text = "\n".join(out) + ("\n" if trailing_nl else "")
    return new_text, {"section": section, "item": item, "key": key, "want": want, "old_text": text,
                      "lines": lines, "touched": touched, "dropped": dropped, "path": path}


def last_content(lines, a, b):
    last = a
    for i in range(a, b):
        if not is_noise(lines[i]):
            last = i
    return last


def comments_of(lines):
    out = []
    for ln in lines:
        c = split_comment(ln)[2]
        if c:
            out.append(c)
    return out


def strip_key(doc, ctx):
    d = json.loads(json.dumps(doc))
    if ctx["section"] == "-":
        d.pop(ctx["key"], None)
    else:
        for e in d.get(ctx["section"]) or []:
            if isinstance(e, dict) and e.get("name") == ctx["item"]:
                e.pop(ctx["key"], None)
    return d


def read_back(doc, ctx):
    if ctx["section"] == "-":
        return doc.get(ctx["key"]) or []
    for e in doc.get(ctx["section"]) or []:
        if isinstance(e, dict) and e.get("name") == ctx["item"]:
            return e.get(ctx["key"]) or []
    return []


def prove(new_text, ctx):
    """Raises Refused with the failing check. Returns nothing: the checks are all about new_text."""
    lines = ctx["lines"]
    new_lines = new_text.split("\n")
    if new_text.endswith("\n"):
        new_lines.pop()
    lo, hi = min(ctx["touched"]), max(ctx["touched"])
    # 1. every changed line lies inside the key's span
    for tag, i1, i2, _, _ in difflib.SequenceMatcher(None, lines, new_lines, autojunk=False).get_opcodes():
        if tag != "equal" and (i1 < lo or i2 > hi + 1):
            raise Refused("the edit would change line %d, outside the key" % (i1 + 1))
    # 2. the comments: every comment of the old file, in order, is in the new one (a removed name's own trailing one aside)
    old_c = comments_of([ln for idx, ln in enumerate(lines) if idx not in ctx["dropped"]])
    new_c = comments_of(new_lines)
    if old_c != new_c:
        raise Refused("the edit would change the comments: old %r, new %r" % (old_c, new_c))
    # 3. the data: the old document with only this key changed, and the new list read back exactly
    real = os.path.realpath(ctx["path"])
    fd, tmp = tempfile.mkstemp(prefix=".listedit.", suffix=".yaml", dir=os.path.dirname(real))
    os.close(fd)
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(new_text)
        if strip_key(yq_doc(ctx["path"]), ctx) != strip_key(yq_doc(tmp), ctx):
            raise Refused("the edit would change more than %s" % ctx["key"])
        got = read_back(yq_doc(tmp), ctx)
        if got != ctx["want"]:
            raise Refused("the new %s reads back as %r, not %r" % (ctx["key"], got, ctx["want"]))
    finally:
        os.unlink(tmp)


def write(new_text, ctx):
    real = os.path.realpath(ctx["path"])
    with open(real, "rb") as f:
        if f.read() != ctx["old_text"].encode("utf-8"):
            raise Refused("%s changed while it was being edited; nothing was written" % ctx["path"])
    fd, tmp = tempfile.mkstemp(prefix=".listedit.", suffix=".yaml", dir=os.path.dirname(real))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(new_text)
        shutil.copymode(real, tmp)
        os.replace(tmp, real)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def main(argv):
    if len(argv) != 5:
        print("usage: listedit.py <file> <section|-> <item|-> <key> <json list>", file=sys.stderr)
        return 1
    path, section, item, key, want_json = argv
    try:
        want = json.loads(want_json)
        if not isinstance(want, list) or not all(isinstance(x, str) for x in want):
            raise Refused("the new %s must be a list of names" % key)
        new_text, ctx = edit(path, section, item, key, want)
        if ctx is None:
            return 0
        prove(new_text, ctx)
        write(new_text, ctx)
        return 0
    except NotFound as e:
        print(str(e), file=sys.stderr)
        return 3
    except Refused as e:
        print("refused: %s; nothing was written" % e, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
