#!/usr/bin/env python3
"""Writes tests/fixtures/pq/mlkem768_acvp.json (NIST ACVP, FIPS 203) and tests/fixtures/pq/xwing_draft11.json.

Sources (fetched 15 Dec 2026):
  https://raw.githubusercontent.com/usnistgov/ACVP-Server/master/gen-val/json-files/ML-KEM-keyGen-FIPS203/internalProjection.json
    sha256 1708c2d54d17a53577cd56694c002ef7a6687baaf05d567a077fee770a56d713
  https://raw.githubusercontent.com/usnistgov/ACVP-Server/master/gen-val/json-files/ML-KEM-encapDecap-FIPS203/internalProjection.json
    sha256 42d4cf0816c9998fd43259ffd28773944be096a94dff2140346fa3f6de75f055
  https://www.ietf.org/archive/id/draft-connolly-cfrg-xwing-kem-11.txt (Appendix C)
    sha256 1353f61f0d706199d86b6802eab83cabbb5195b2d99fb35bca20f5e4f83db786
Usage: python3 tools/pq/kem_fixtures.py keyGen.json encapDecap.json xwing-11.txt tests/fixtures/pq"""
import json, re, sys

keygen_src, encap_src, xwing_src, out = sys.argv[1:5]
P = "ML-KEM-768"

kg = json.load(open(keygen_src))
cases = {"keyGen": [], "encapsulation": [], "decapsulation": [], "encapsulationKeyCheck": [], "decapsulationKeyCheck": []}
for g in kg["testGroups"]:
    if g["parameterSet"] == P:
        for t in g["tests"][:5]:
            cases["keyGen"].append({"tcId": t["tcId"], "d": t["d"], "z": t["z"], "ek": t["ek"], "dk": t["dk"]})
ed = json.load(open(encap_src))
for g in ed["testGroups"]:
    if g["parameterSet"] != P:
        continue
    fn = g["function"]
    tests = g["tests"][:5] if fn == "encapsulation" else g["tests"]
    for t in tests:
        keep = {k: t[k] for k in ("tcId", "ek", "dk", "c", "k", "m", "testPassed", "reason") if k in t}
        if fn == "encapsulation":
            keep.pop("dk", None)
        if fn == "encapsulationKeyCheck":
            keep.pop("dk", None)
        if fn == "decapsulationKeyCheck":
            keep.pop("ek", None)
        if fn == "decapsulation":
            keep.pop("ek", None)
        cases[fn].append(keep)
json.dump(cases, open(out + "/mlkem768_acvp.json", "w"), separators=(",", ":"))

text = open(xwing_src).read()
text = text[text.index("Appendix C.  Test vectors"):]
lines = []
for line in text.splitlines():
    if line.startswith("Connolly, et al.") or line.startswith("Internet-Draft") or "\x0c" in line:
        continue
    lines.append(line)
vectors, cur, field = [], None, None
for line in lines:
    m = re.match(r"^(seed|sk|pk|eseed|ct|ss)\s*([0-9a-f]*)\s*$", line)
    if m:
        field = m.group(1)
        if field == "seed":
            cur = {}
            vectors.append(cur)
        cur[field] = m.group(2)
        continue
    h = re.match(r"^\s+([0-9a-f]+)\s*$", line)
    if h and cur is not None and field:
        cur[field] += h.group(1)
    elif line.strip() and not h:
        field = None
vectors = [v for v in vectors if all(k in v for k in ("seed", "pk", "eseed", "ct", "ss"))]
json.dump(vectors, open(out + "/xwing_draft11.json", "w"), separators=(",", ":"))
print(len(vectors), "x-wing vectors;", {k: len(v) for k, v in cases.items()})
