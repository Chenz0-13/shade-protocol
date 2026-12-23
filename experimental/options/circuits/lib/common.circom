pragma circom 2.0.0;

include "circomlib/circuits/poseidon.circom";
include "circomlib/circuits/bitify.circom";
include "circomlib/circuits/comparators.circom";

// Experimental shielded-options helpers. Testnet only, unaudited.
// Domain tags are distinct from the Core / legacy pool tags so a hash
// preimage from one tree cannot be replayed as another note type.
//
// DOMAIN.usdcCommit   = 11
// DOMAIN.usdcNullifier = 12
// DOMAIN.owner        = 13
// DOMAIN.optionCommit = 14
// DOMAIN.optionNullifier = 15
// DOMAIN.ext          = 16
// DOMAIN.rho          = 17
// DOMAIN.asset        = 18
// DOMAIN.chain        = 19

template MerklePath(depth) {
    signal input leaf;
    signal input pathElements[depth];
    signal input pathIndices[depth];
    signal output root;

    component hashers[depth];
    signal level[depth + 1];
    level[0] <== leaf;
    for (var i = 0; i < depth; i++) {
        pathIndices[i] * (pathIndices[i] - 1) === 0;
        hashers[i] = Poseidon(2);
        hashers[i].inputs[0] <== level[i] + pathIndices[i] * (pathElements[i] - level[i]);
        hashers[i].inputs[1] <== pathElements[i] + pathIndices[i] * (level[i] - pathElements[i]);
        level[i + 1] <== hashers[i].out;
    }
    root <== level[depth];
}

template AssertRange(bits) {
    signal input value;
    component bitsOf = Num2Bits(bits);
    bitsOf.in <== value;
    signal acc[bits + 1];
    acc[0] <== 0;
    var pow = 1;
    for (var i = 0; i < bits; i++) {
        acc[i + 1] <== acc[i] + bitsOf.out[i] * pow;
        pow = pow + pow;
    }
    acc[bits] === value;
}

template LeafIndex(depth) {
    signal input pathIndices[depth];
    signal output out;
    signal acc[depth + 1];
    acc[0] <== 0;
    var pow = 1;
    for (var i = 0; i < depth; i++) {
        acc[i + 1] <== acc[i] + pathIndices[i] * pow;
        pow = pow + pow;
    }
    out <== acc[depth];
}

template AssetTag() {
    signal input assetId;
    signal input chainHome;
    signal output out;
    component asset = Poseidon(2);
    asset.inputs[0] <== 18;
    asset.inputs[1] <== assetId;
    component chain = Poseidon(2);
    chain.inputs[0] <== 19;
    chain.inputs[1] <== chainHome;
    component packed = Poseidon(2);
    packed.inputs[0] <== asset.out;
    packed.inputs[1] <== chain.out;
    out <== packed.out;
}

template OwnerPub() {
    signal input spendingKey;
    signal output out;
    component hasher = Poseidon(2);
    hasher.inputs[0] <== 13;
    hasher.inputs[1] <== spendingKey;
    out <== hasher.out;
}

template UsdcCommitment() {
    signal input value;
    signal input blinding;
    signal input rho;
    signal input ownerPub;
    signal input assetTag;
    signal output out;
    component hasher = Poseidon(6);
    hasher.inputs[0] <== 11;
    hasher.inputs[1] <== value;
    hasher.inputs[2] <== blinding;
    hasher.inputs[3] <== rho;
    hasher.inputs[4] <== ownerPub;
    hasher.inputs[5] <== assetTag;
    out <== hasher.out;
}

// Spec OptionNote fields, hashed with a distinct commitment domain.
// Nested Poseidon(6)+Poseidon(5) keeps the on-chain hasher set to T3/T7
// if a later adapter needs to recompute. The pool inserts the public
// commitment and does not recompute it.
template OptionCommitment() {
    signal input assetId;
    signal input isCall;
    signal input strikeLow;
    signal input strikeHigh;
    signal input expiry;
    signal input sizeBucket;
    signal input ownerPub;
    signal input blinding;
    signal output out;

    isCall * (isCall - 1) === 0;

    component inner = Poseidon(6);
    inner.inputs[0] <== 14;
    inner.inputs[1] <== assetId;
    inner.inputs[2] <== isCall;
    inner.inputs[3] <== strikeLow;
    inner.inputs[4] <== strikeHigh;
    inner.inputs[5] <== expiry;

    component outer = Poseidon(4);
    outer.inputs[0] <== inner.out;
    outer.inputs[1] <== sizeBucket;
    outer.inputs[2] <== ownerPub;
    outer.inputs[3] <== blinding;
    out <== outer.out;
}

template Nullifier(domain) {
    signal input spendingKey;
    signal input commitment;
    signal input leafIndex;
    signal output out;
    component hasher = Poseidon(4);
    hasher.inputs[0] <== domain;
    hasher.inputs[1] <== spendingKey;
    hasher.inputs[2] <== commitment;
    hasher.inputs[3] <== leafIndex;
    out <== hasher.out;
}

// Pins floor(raw / 100) and remainder. The `<--` witnesses are fully constrained
// by raw === quot * 100 + rem, rem < 100, and 64-bit ranges.
template Div100() {
    signal input raw;
    signal output quot;
    signal rem;

    quot <-- raw \ 100;
    rem <-- raw % 100;
    raw === quot * 100 + rem;

    component rangeQuot = AssertRange(64);
    rangeQuot.value <== quot;
    component rangeRem = AssertRange(7);
    rangeRem.value <== rem;
    component remLt = LessThan(7);
    remLt.in[0] <== rem;
    remLt.in[1] <== 100;
    remLt.out === 1;
}

template DerivedRho() {
    signal input nullifier;
    signal input outputIndex;
    signal output out;
    component hasher = Poseidon(3);
    hasher.inputs[0] <== 17;
    hasher.inputs[1] <== nullifier;
    hasher.inputs[2] <== outputIndex;
    out <== hasher.out;
}

// Matches ShadeOptionsPool._extDataHash.
// binder0 = Poseidon(16, marketLo, marketHi, isCall, longStrike, shortStrike)
// binder1 = Poseidon(binder0, notional, premium, fee, expiry, chainId)
// binder2 = Poseidon(binder1, poolLo, poolHi, relayerLo, relayerHi, recipientLo)
// extDataHash = Poseidon(binder2, recipientHi)
template ExtDataHash() {
    signal input marketLo;
    signal input marketHi;
    signal input isCall;
    signal input longStrike;
    signal input shortStrike;
    signal input notional;
    signal input premium;
    signal input fee;
    signal input expiry;
    signal input chainId;
    signal input poolLo;
    signal input poolHi;
    signal input relayerLo;
    signal input relayerHi;
    signal input recipientLo;
    signal input recipientHi;
    signal output out;

    isCall * (isCall - 1) === 0;

    component rangeMarketLo = AssertRange(128);
    rangeMarketLo.value <== marketLo;
    component rangeMarketHi = AssertRange(128);
    rangeMarketHi.value <== marketHi;
    component rangePoolLo = AssertRange(128);
    rangePoolLo.value <== poolLo;
    component rangePoolHi = AssertRange(128);
    rangePoolHi.value <== poolHi;
    component rangeRelayerLo = AssertRange(128);
    rangeRelayerLo.value <== relayerLo;
    component rangeRelayerHi = AssertRange(128);
    rangeRelayerHi.value <== relayerHi;
    component rangeRecipientLo = AssertRange(128);
    rangeRecipientLo.value <== recipientLo;
    component rangeRecipientHi = AssertRange(128);
    rangeRecipientHi.value <== recipientHi;

    component b0 = Poseidon(6);
    b0.inputs[0] <== 16;
    b0.inputs[1] <== marketLo;
    b0.inputs[2] <== marketHi;
    b0.inputs[3] <== isCall;
    b0.inputs[4] <== longStrike;
    b0.inputs[5] <== shortStrike;

    component b1 = Poseidon(6);
    b1.inputs[0] <== b0.out;
    b1.inputs[1] <== notional;
    b1.inputs[2] <== premium;
    b1.inputs[3] <== fee;
    b1.inputs[4] <== expiry;
    b1.inputs[5] <== chainId;

    component b2 = Poseidon(6);
    b2.inputs[0] <== b1.out;
    b2.inputs[1] <== poolLo;
    b2.inputs[2] <== poolHi;
    b2.inputs[3] <== relayerLo;
    b2.inputs[4] <== relayerHi;
    b2.inputs[5] <== recipientLo;

    component b3 = Poseidon(2);
    b3.inputs[0] <== b2.out;
    b3.inputs[1] <== recipientHi;
    out <== b3.out;
}

// Integer capped spread payout. Matches OptionMarketRegistry.computeSpreadPayout.
// PRICE_TO_USDC = 100. payout * 100 + rem = raw, rem < 100.
template SpreadPayout() {
    signal input isCall;
    signal input strikeLow;
    signal input strikeHigh;
    signal input settlementPrice;
    signal input size;
    signal input payout;

    isCall * (isCall - 1) === 0;

    component rangeLow = AssertRange(64);
    rangeLow.value <== strikeLow;
    component rangeHigh = AssertRange(64);
    rangeHigh.value <== strikeHigh;
    component rangeSettle = AssertRange(64);
    rangeSettle.value <== settlementPrice;
    component rangeSize = AssertRange(64);
    rangeSize.value <== size;
    component rangePayout = AssertRange(64);
    rangePayout.value <== payout;

    component lowLtHigh = LessThan(64);
    lowLtHigh.in[0] <== strikeLow;
    lowLtHigh.in[1] <== strikeHigh;
    lowLtHigh.out === 1;

    signal width;
    width <== strikeHigh - strikeLow;
    signal maxRaw;
    maxRaw <== width * size;
    component maxDiv = Div100();
    maxDiv.raw <== maxRaw;
    signal maxPayout;
    maxPayout <== maxDiv.quot;

    // Call: 0 if S <= low, max if S >= high, else (S-low)*size/100
    component callLeLow = LessEqThan(64);
    callLeLow.in[0] <== settlementPrice;
    callLeLow.in[1] <== strikeLow;
    component callGeHigh = GreaterEqThan(64);
    callGeHigh.in[0] <== settlementPrice;
    callGeHigh.in[1] <== strikeHigh;

    signal callIntrinsic;
    callIntrinsic <== settlementPrice - strikeLow;
    signal callRaw;
    callRaw <== callIntrinsic * size;
    component callDiv = Div100();
    callDiv.raw <== callRaw;
    signal callMid;
    callMid <== callDiv.quot;

    signal callNotOtm;
    callNotOtm <== 1 - callLeLow.out;
    signal callCapped;
    callCapped <== callNotOtm * callGeHigh.out;
    signal callInner;
    callInner <== callNotOtm * (1 - callGeHigh.out);
    signal callCapPart;
    callCapPart <== callCapped * maxPayout;
    signal callMidPart;
    callMidPart <== callInner * callMid;
    signal callPay;
    callPay <== callCapPart + callMidPart;

    // Put: 0 if S >= high, max if S <= low, else (high-S)*size/100
    component putGeHigh = GreaterEqThan(64);
    putGeHigh.in[0] <== settlementPrice;
    putGeHigh.in[1] <== strikeHigh;
    component putLeLow = LessEqThan(64);
    putLeLow.in[0] <== settlementPrice;
    putLeLow.in[1] <== strikeLow;

    signal putIntrinsic;
    putIntrinsic <== strikeHigh - settlementPrice;
    signal putRaw;
    putRaw <== putIntrinsic * size;
    component putDiv = Div100();
    putDiv.raw <== putRaw;
    signal putMid;
    putMid <== putDiv.quot;

    signal putNotOtm;
    putNotOtm <== 1 - putGeHigh.out;
    signal putCapped;
    putCapped <== putNotOtm * putLeLow.out;
    signal putInner;
    putInner <== putNotOtm * (1 - putLeLow.out);
    signal putCapPart;
    putCapPart <== putCapped * maxPayout;
    signal putMidPart;
    putMidPart <== putInner * putMid;
    signal putPay;
    putPay <== putCapPart + putMidPart;

    signal selectedCall;
    selectedCall <== isCall * callPay;
    signal selectedPut;
    selectedPut <== (1 - isCall) * putPay;
    payout === selectedCall + selectedPut;

    component payoutLeMax = LessEqThan(64);
    payoutLeMax.in[0] <== payout;
    payoutLeMax.in[1] <== maxPayout;
    payoutLeMax.out === 1;
}
