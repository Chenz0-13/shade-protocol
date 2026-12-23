pragma circom 2.0.0;

include "lib/common.circom";

// OptionNote Join-Split. Testnet only, unaudited.
// Spends one shielded USDC note into one OptionNote plus one USDC change note.
//
// Public: usdcRoot, usdcNullifier, optionCommitment, changeCommitment, premium, fee, extDataHash
// Value conservation: valueIn == premium + fee + changeAmount
//
// A single-party development setup is devnet-only. Real funds require an MPC
// ceremony and an independent ZK audit. This file is not that ceremony.

template OptionJoinSplit(depth, valueBits) {
    signal input usdcRoot;
    signal input usdcNullifier;
    signal input optionCommitment;
    signal input changeCommitment;
    signal input premium;
    signal input fee;
    signal input extDataHash;

    signal input valueIn;
    signal input blindingIn;
    signal input rhoIn;
    signal input spendingKey;
    signal input assetIn;
    signal input chainHome;
    signal input pathElements[depth];
    signal input pathIndices[depth];

    signal input changeAmount;
    signal input blindingChange;
    signal input ownerChange;

    signal input assetId;
    signal input isCall;
    signal input strikeLow;
    signal input strikeHigh;
    signal input expiry;
    signal input size;
    signal input sizeBucket;
    signal input ownerOption;
    signal input blindingOption;

    signal input marketLo;
    signal input marketHi;
    signal input longStrike;
    signal input shortStrike;
    signal input notional;
    signal input chainId;
    signal input poolLo;
    signal input poolHi;
    signal input relayerLo;
    signal input relayerHi;
    signal input recipientLo;
    signal input recipientHi;

    component rangeIn = AssertRange(valueBits);
    rangeIn.value <== valueIn;
    component rangePremium = AssertRange(valueBits);
    rangePremium.value <== premium;
    component rangeFee = AssertRange(valueBits);
    rangeFee.value <== fee;
    component rangeChange = AssertRange(valueBits);
    rangeChange.value <== changeAmount;
    component rangeLow = AssertRange(64);
    rangeLow.value <== strikeLow;
    component rangeHigh = AssertRange(64);
    rangeHigh.value <== strikeHigh;
    component rangeExpiry = AssertRange(64);
    rangeExpiry.value <== expiry;
    component rangeSize = AssertRange(64);
    rangeSize.value <== size;
    component rangeBucket = AssertRange(64);
    rangeBucket.value <== sizeBucket;
    component rangeNotional = AssertRange(64);
    rangeNotional.value <== notional;
    component rangeLong = AssertRange(64);
    rangeLong.value <== longStrike;
    component rangeShort = AssertRange(64);
    rangeShort.value <== shortStrike;
    component rangeChain = AssertRange(64);
    rangeChain.value <== chainId;

    isCall * (isCall - 1) === 0;
    valueIn === premium + fee + changeAmount;
    assetIn === assetId;
    size === notional;

    // Call: long = low, short = high. Put: long = high, short = low.
    signal longFromCall;
    longFromCall <== isCall * (strikeLow - strikeHigh);
    longStrike === longFromCall + strikeHigh;
    signal shortFromCall;
    shortFromCall <== isCall * (strikeHigh - strikeLow);
    shortStrike === shortFromCall + strikeLow;

    component lowLtHigh = LessThan(64);
    lowLtHigh.in[0] <== strikeLow;
    lowLtHigh.in[1] <== strikeHigh;
    lowLtHigh.out === 1;

    component owner = OwnerPub();
    owner.spendingKey <== spendingKey;

    component tagIn = AssetTag();
    tagIn.assetId <== assetIn;
    tagIn.chainHome <== chainHome;

    component commitIn = UsdcCommitment();
    commitIn.value <== valueIn;
    commitIn.blinding <== blindingIn;
    commitIn.rho <== rhoIn;
    commitIn.ownerPub <== owner.out;
    commitIn.assetTag <== tagIn.out;

    component membership = MerklePath(depth);
    membership.leaf <== commitIn.out;
    for (var i = 0; i < depth; i++) {
        membership.pathElements[i] <== pathElements[i];
        membership.pathIndices[i] <== pathIndices[i];
    }
    membership.root === usdcRoot;

    component leafIndex = LeafIndex(depth);
    for (var i = 0; i < depth; i++) {
        leafIndex.pathIndices[i] <== pathIndices[i];
    }

    component nullifier = Nullifier(12);
    nullifier.spendingKey <== spendingKey;
    nullifier.commitment <== commitIn.out;
    nullifier.leafIndex <== leafIndex.out;
    nullifier.out === usdcNullifier;

    component optionNote = OptionCommitment();
    optionNote.assetId <== assetId;
    optionNote.isCall <== isCall;
    optionNote.strikeLow <== strikeLow;
    optionNote.strikeHigh <== strikeHigh;
    optionNote.expiry <== expiry;
    optionNote.sizeBucket <== sizeBucket;
    optionNote.ownerPub <== ownerOption;
    optionNote.blinding <== blindingOption;
    optionNote.out === optionCommitment;

    component rhoChange = DerivedRho();
    rhoChange.nullifier <== nullifier.out;
    rhoChange.outputIndex <== 1;

    component tagChange = AssetTag();
    tagChange.assetId <== assetIn;
    tagChange.chainHome <== chainHome;
    component commitChange = UsdcCommitment();
    commitChange.value <== changeAmount;
    commitChange.blinding <== blindingChange;
    commitChange.rho <== rhoChange.out;
    commitChange.ownerPub <== ownerChange;
    commitChange.assetTag <== tagChange.out;
    commitChange.out === changeCommitment;

    component ext = ExtDataHash();
    ext.marketLo <== marketLo;
    ext.marketHi <== marketHi;
    ext.isCall <== isCall;
    ext.longStrike <== longStrike;
    ext.shortStrike <== shortStrike;
    ext.notional <== notional;
    ext.premium <== premium;
    ext.fee <== fee;
    ext.expiry <== expiry;
    ext.chainId <== chainId;
    ext.poolLo <== poolLo;
    ext.poolHi <== poolHi;
    ext.relayerLo <== relayerLo;
    ext.relayerHi <== relayerHi;
    ext.recipientLo <== recipientLo;
    ext.recipientHi <== recipientHi;
    ext.out === extDataHash;
}

component main {public [usdcRoot, usdcNullifier, optionCommitment, changeCommitment, premium, fee, extDataHash]} = OptionJoinSplit(20, 64);
