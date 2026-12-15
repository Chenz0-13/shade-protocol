pragma circom 2.0.0;

include "lib/common.circom";

// Agent allowance spend (v2). The note commitment binds a spend cap and an expiry.
// A payment is accepted only when amount <= cap, amount <= value, and now <= expiry.
// v2 (plan WS4 #16): the proof binds the payee and resource (payeeHash, computed by the verifier from its own
// address and the resource it charges for, see allowance.ts payeeHash), so an intercepted proof cannot be
// redeemed by anyone else, and it creates a change note with the rest of the value and the rest of the cap
// (same owner, asset, chain and expiry; rho derived from the nullifier), committed in changeCommitment.
// Public inputs: merkleRoot, nullifierHash, amount, now, expiry, payeeHash, changeCommitment.
// This circuit is not part of the default Groth16 setup. Tests check constraints
// with the witness calculator.

template AllowanceSpend(depth, valueBits) {
    signal input merkleRoot;
    signal input nullifierHash;
    signal input amount;
    signal input now;
    signal input expiry;
    signal input payeeHash;
    signal input changeCommitment;

    signal input value;
    signal input cap;
    signal input blinding;
    signal input rho;
    signal input assetId;
    signal input chainHome;
    signal input spendingKey;
    signal input changeBlinding;
    signal input payeeLo;
    signal input payeeHi;
    signal input resourceHash;
    signal input pathElements[depth];
    signal input pathIndices[depth];

    component rangeValue = AssertRange(valueBits);
    rangeValue.value <== value;
    component rangeCap = AssertRange(valueBits);
    rangeCap.value <== cap;
    component rangeAmount = AssertRange(valueBits);
    rangeAmount.value <== amount;
    component rangeNow = AssertRange(valueBits);
    rangeNow.value <== now;
    component rangeExpiry = AssertRange(valueBits);
    rangeExpiry.value <== expiry;

    // Underflow makes the difference larger than 64 bits, so the range check fails.
    component withinCap = AssertRange(valueBits);
    withinCap.value <== cap - amount;
    component withinValue = AssertRange(valueBits);
    withinValue.value <== value - amount;
    component beforeExpiry = AssertRange(valueBits);
    beforeExpiry.value <== expiry - now;

    component owner = Poseidon(2);
    owner.inputs[0] <== 3;
    owner.inputs[1] <== spendingKey;

    component tag = AssetTag();
    tag.assetId <== assetId;
    tag.chainHome <== chainHome;
    component policy = Poseidon(3);
    policy.inputs[0] <== 10;
    policy.inputs[1] <== cap;
    policy.inputs[2] <== expiry;
    component packed = Poseidon(2);
    packed.inputs[0] <== tag.out;
    packed.inputs[1] <== policy.out;

    component commit = Poseidon(6);
    commit.inputs[0] <== 1;
    commit.inputs[1] <== value;
    commit.inputs[2] <== blinding;
    commit.inputs[3] <== rho;
    commit.inputs[4] <== owner.out;
    commit.inputs[5] <== packed.out;

    component membership = MerklePath(depth);
    membership.leaf <== commit.out;
    for (var i = 0; i < depth; i++) {
        membership.pathElements[i] <== pathElements[i];
        membership.pathIndices[i] <== pathIndices[i];
    }
    membership.root === merkleRoot;

    component index = LeafIndex(depth);
    for (var i = 0; i < depth; i++) {
        index.pathIndices[i] <== pathIndices[i];
    }
    component nullifier = Poseidon(4);
    nullifier.inputs[0] <== 2;
    nullifier.inputs[1] <== spendingKey;
    nullifier.inputs[2] <== commit.out;
    nullifier.inputs[3] <== index.out;
    nullifier.out === nullifierHash;

    // Payee binder, same pattern as extDataHash in shielded_transfer: the verifier recomputes
    // payeeHash = Poseidon(11, payeeLo, payeeHi, resourceHash) from its own address and resource.
    component payeeBinder = Poseidon(4);
    payeeBinder.inputs[0] <== 11;
    payeeBinder.inputs[1] <== payeeLo;
    payeeBinder.inputs[2] <== payeeHi;
    payeeBinder.inputs[3] <== resourceHash;
    payeeBinder.out === payeeHash;

    // Change note: value - amount, cap - amount (both already range-checked above), same expiry and owner.
    component changeRho = Poseidon(3);
    changeRho.inputs[0] <== 6;
    changeRho.inputs[1] <== nullifier.out;
    changeRho.inputs[2] <== 1;
    component changePolicy = Poseidon(3);
    changePolicy.inputs[0] <== 10;
    changePolicy.inputs[1] <== cap - amount;
    changePolicy.inputs[2] <== expiry;
    component changePacked = Poseidon(2);
    changePacked.inputs[0] <== tag.out;
    changePacked.inputs[1] <== changePolicy.out;
    component change = Poseidon(6);
    change.inputs[0] <== 1;
    change.inputs[1] <== value - amount;
    change.inputs[2] <== changeBlinding;
    change.inputs[3] <== changeRho.out;
    change.inputs[4] <== owner.out;
    change.inputs[5] <== changePacked.out;
    change.out === changeCommitment;
}

component main {public [merkleRoot, nullifierHash, amount, now, expiry, payeeHash, changeCommitment]} = AllowanceSpend(20, 64);
