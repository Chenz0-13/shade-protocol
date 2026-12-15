#!/usr/bin/env python3
"""Writes contracts/evm/test/fixtures/pq/acvp_sha2_128s_{internal,external}.json from NIST's ACVP vectors for FIPS 205.
Source: https://raw.githubusercontent.com/usnistgov/ACVP-Server/master/gen-val/json-files/SLH-DSA-sigVer-FIPS205/internalProjection.json
Usage: python3 tools/pq/acvp_fixtures.py internalProjection.json contracts/evm/test/fixtures/pq"""
import json, sys
src, out = sys.argv[1], sys.argv[2]
d = json.load(open(src))
for iface in ("internal", "external"):
    cases = []
    for g in d["testGroups"]:
        if g["parameterSet"] != "SLH-DSA-SHA2-128s" or g["signatureInterface"] != iface:
            continue
        if iface == "external" and g.get("preHash") != "pure":
            continue
        for t in g["tests"]:
            cases.append({"a_ctx": "0x" + t.get("context", ""), "b_message": "0x" + t["message"], "c_ok": t["testPassed"],
                          "d_pk": "0x" + t["pk"], "e_signature": "0x" + t["signature"], "f_tcId": t["tcId"],
                          "g_reason": t.get("reason", "")})
    with open(f"{out}/acvp_sha2_128s_{iface}.json", "w") as f:
        json.dump(cases, f)
