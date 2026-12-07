#!/usr/bin/env python3
"""Check a JSON document against a JSON Schema, for the tests: the keywords
the repo's schemas use (type, enum, const, properties, required,
additionalProperties, items, oneOf, allOf, $ref to #/$defs, minimum) and no
others - a schema using one this does not know is an error, never a pass.

  json_schema.py <schema.json> [document.json]   (the document on stdin without one)

Prints each place the document breaks the schema and exits 1; exits 0 when
it conforms."""

import json
import sys

NOTES = {"$schema", "$id", "title", "description", "$defs"}
TYPES = {
    "object": lambda v: isinstance(v, dict),
    "array": lambda v: isinstance(v, list),
    "string": lambda v: isinstance(v, str),
    "integer": lambda v: type(v) is int,
    "number": lambda v: type(v) in (int, float),
    "boolean": lambda v: isinstance(v, bool),
    "null": lambda v: v is None,
}


def check(schema, v, root, at, errs):
    unknown = set(schema) - NOTES - {"type", "enum", "const", "properties", "required", "additionalProperties", "items",
                                      "oneOf", "allOf", "$ref", "minimum"}
    if unknown:
        raise ValueError("%s: keywords this checker does not know: %s" % (at, sorted(unknown)))
    if "$ref" in schema:
        ref = schema["$ref"]
        if not ref.startswith("#/$defs/"):
            raise ValueError("%s: only #/$defs references: %s" % (at, ref))
        check(root["$defs"][ref[len("#/$defs/"):]], v, root, at, errs)
    if "type" in schema:
        kinds = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(TYPES[k](v) for k in kinds):
            errs.append("%s: %s is not %s" % (at, json.dumps(v)[:80], " or ".join(kinds)))
            return
    if "enum" in schema and not any(v == e and type(v) is type(e) for e in schema["enum"]):
        errs.append("%s: %s is not one of %s" % (at, json.dumps(v)[:80], schema["enum"]))
    if "const" in schema and not (v == schema["const"] and type(v) is type(schema["const"])):
        errs.append("%s: %s is not %s" % (at, json.dumps(v)[:80], json.dumps(schema["const"])))
    if "minimum" in schema and TYPES["number"](v) and v < schema["minimum"]:
        errs.append("%s: %s is under %s" % (at, v, schema["minimum"]))
    for sub in schema.get("allOf", []):
        check(sub, v, root, at, errs)
    if "oneOf" in schema:
        fits = []
        for sub in schema["oneOf"]:
            e = []
            check(sub, v, root, at, e)
            fits.append(e)
        if sum(not e for e in fits) != 1:
            best = min(fits, key=len)
            errs.append("%s: matches %d of its oneOf, not exactly one%s" % (
                at, sum(not e for e in fits), (" (closest: %s)" % "; ".join(best[:3])) if best else ""))
    if isinstance(v, dict):
        props = schema.get("properties", {})
        for k in schema.get("required", []):
            if k not in v:
                errs.append("%s: %s is missing" % (at, k))
        for k, x in v.items():
            if k in props:
                check(props[k], x, root, "%s.%s" % (at, k), errs)
            elif schema.get("additionalProperties") is False:
                errs.append("%s: %s is not in the schema" % (at, k))
            elif isinstance(schema.get("additionalProperties"), dict):
                check(schema["additionalProperties"], x, root, "%s.%s" % (at, k), errs)
    if isinstance(v, list) and "items" in schema:
        for i, x in enumerate(v):
            check(schema["items"], x, root, "%s[%d]" % (at, i), errs)


def main(argv):
    if len(argv) not in (2, 3):
        sys.stderr.write("usage: json_schema.py <schema.json> [document.json]\n")
        return 2
    with open(argv[1], encoding="utf-8") as fh:
        schema = json.load(fh)
    if len(argv) == 3:
        with open(argv[2], encoding="utf-8") as fh:
            doc = json.load(fh)
    else:
        doc = json.load(sys.stdin)
    errs = []
    check(schema, doc, schema, "$", errs)
    for e in errs[:40]:
        print(e)
    if len(errs) > 40:
        print("... and %d more" % (len(errs) - 40))
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
