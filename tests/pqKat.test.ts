import { readFileSync } from "node:fs";
import { ml_kem768_x25519 } from "@noble/post-quantum/hybrid.js";
import { ml_kem768 } from "@noble/post-quantum/ml-kem.js";
import { describe, expect, it } from "vitest";

// NIST ACVP (FIPS 203) ML-KEM-768 vectors and the X-Wing draft-11 Appendix C vectors, extracted by
// tools/pq/kem_fixtures.py (sources and sha256 in that file). These pin the exact library the note format uses.
type Hex = string;
interface Acvp {
  keyGen: { tcId: number; d: Hex; z: Hex; ek: Hex; dk: Hex }[];
  encapsulation: { tcId: number; ek: Hex; c: Hex; k: Hex; m: Hex }[];
  decapsulation: { tcId: number; dk: Hex; c: Hex; k: Hex; testPassed: boolean }[];
  encapsulationKeyCheck: { tcId: number; ek: Hex; testPassed: boolean; reason: string }[];
  decapsulationKeyCheck: { tcId: number; dk: Hex; testPassed: boolean; reason: string }[];
}
const acvp = JSON.parse(readFileSync("tests/fixtures/pq/mlkem768_acvp.json", "utf8")) as Acvp;
const xwing = JSON.parse(readFileSync("tests/fixtures/pq/xwing_draft11.json", "utf8")) as {
  seed: Hex; pk: Hex; eseed: Hex; ct: Hex; ss: Hex;
}[];
const b = (h: Hex) => Uint8Array.from(Buffer.from(h, "hex"));
const h = (u: Uint8Array) => Buffer.from(u).toString("hex").toUpperCase();

describe("ML-KEM-768 NIST ACVP known-answer tests (FIPS 203)", () => {
  it("keyGen: (d, z) -> (ek, dk)", () => {
    expect(acvp.keyGen.length).toBeGreaterThan(0);
    for (const t of acvp.keyGen) {
      const k = ml_kem768.keygen(new Uint8Array([...b(t.d), ...b(t.z)]));
      expect(h(k.publicKey), `tc ${t.tcId}`).toBe(t.ek.toUpperCase());
      expect(h(k.secretKey), `tc ${t.tcId}`).toBe(t.dk.toUpperCase());
    }
  });

  it("encapsulation: (ek, m) -> (c, k)", () => {
    for (const t of acvp.encapsulation) {
      const r = ml_kem768.encapsulate(b(t.ek), b(t.m));
      expect(h(r.cipherText), `tc ${t.tcId}`).toBe(t.c.toUpperCase());
      expect(h(r.sharedSecret), `tc ${t.tcId}`).toBe(t.k.toUpperCase());
    }
  });

  it("decapsulation, including implicit rejection of modified ciphertexts", () => {
    expect(acvp.decapsulation.length).toBe(10);
    for (const t of acvp.decapsulation) {
      expect(h(ml_kem768.decapsulate(b(t.c), b(t.dk))), `tc ${t.tcId}`).toBe(t.k.toUpperCase());
    }
  });

  it("encapsulation key check (FIPS 203 7.2) rejects bad moduli", () => {
    const m = new Uint8Array(32).fill(1);
    for (const t of acvp.encapsulationKeyCheck) {
      if (t.testPassed) expect(() => ml_kem768.encapsulate(b(t.ek), m), `tc ${t.tcId}`).not.toThrow();
      else expect(() => ml_kem768.encapsulate(b(t.ek), m), `tc ${t.tcId} ${t.reason}`).toThrow();
    }
  });

  it("decapsulation key check (FIPS 203 7.3) rejects a bad hash", () => {
    const c = new Uint8Array(1088);
    for (const t of acvp.decapsulationKeyCheck) {
      if (t.testPassed) expect(() => ml_kem768.decapsulate(c, b(t.dk)), `tc ${t.tcId}`).not.toThrow();
      else expect(() => ml_kem768.decapsulate(c, b(t.dk)), `tc ${t.tcId} ${t.reason}`).toThrow();
    }
  });
});

describe("X-Wing (draft-connolly-cfrg-xwing-kem-11) test vectors", () => {
  it("keygen, encapsulate with the given eseed, decapsulate", () => {
    expect(xwing.length).toBe(3);
    for (const [i, v] of xwing.entries()) {
      const keys = ml_kem768_x25519.keygen(b(v.seed));
      expect(h(keys.publicKey), `vector ${i}`).toBe(v.pk.toUpperCase());
      const enc = ml_kem768_x25519.encapsulate(b(v.pk), b(v.eseed));
      expect(h(enc.cipherText), `vector ${i}`).toBe(v.ct.toUpperCase());
      expect(h(enc.sharedSecret), `vector ${i}`).toBe(v.ss.toUpperCase());
      expect(h(ml_kem768_x25519.decapsulate(b(v.ct), b(v.seed))), `vector ${i}`).toBe(v.ss.toUpperCase());
    }
  });
});
