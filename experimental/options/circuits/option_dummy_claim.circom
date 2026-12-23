pragma circom 2.0.0;

include "lib/common.circom";

// Zero-payout dummy claim. Testnet only, unaudited.
// Spends one OptionNote and mints a zero-value USDC note so expiry claim
// traffic does not reveal that a note finished in the money.
//
// Public: optionRoot, optionNullifier, payoutCommitment, extDataHash
//
// A single-party development setup is devnet-only. Real funds require an MPC
// ceremony and an independent ZK audit. This file is not that ceremony.

template OptionDummyClaim(depth, valueBits) {
    signal input optionRoot;
    signal input optionNullifier;
    signal input payoutCommitment;
    signal input extDataHash;

    signal input spendingKey;
    signal input pathElements[depth];
    signal input pathIndices[depth];

    signal input assetId;
    signal input isCall;
    signal input strikeLow;
    signal input strikeHigh;
    signal input expiry;
    signal input size;
    signal input sizeBucket;
    signal input blindingOption;
    signal input chainHome;

    signal input blindingPayout;
    signal input ownerPayout;

    signal input marketLo;
    signal input marketHi;
    signal input longStrike;
    signal input shortStrike;
    signal input notional;
    signal input premium;
    signal input fee;
    signal input chainId;
    signal input poolLo;
    signal input poolHi;
    signal input relayerLo;
    signal input relayerHi;
    signal input recipientLo;
    signal input recipientHi;

    component rangePremium = AssertRange(valueBits);
    rangePremium.value <== premium;
    component rangeFee = AssertRange(valueBits);
    rangeFee.value <== fee;
    component rangeChain = AssertRange(64);
    rangeChain.value <== chainId;
    component rangeBucket = AssertRange(64);
    rangeBucket.value <== sizeBucket;
    component rangeSize = AssertRange(64);
    rangeSize.value <== size;
    component rangeLow = AssertRange(64);
    rangeLow.value <== strikeLow;
    component rangeHigh = AssertRange(64);
    rangeHigh.value <== strikeHigh;
    component rangeExpiry = AssertRange(64);
    rangeExpiry.value <== expiry;
    component rangeNotional = AssertRange(64);
    rangeNotional.value <== notional;
    component rangeLong = AssertRange(64);
    rangeLong.value <== longStrike;
    component rangeShort = AssertRange(64);
    rangeShort.value <== shortStrike;

    isCall * (isCall - 1) === 0;
    size === notional;
    signal longFromCall;
    longFromCall <== isCall * (strikeLow - strikeHigh);
    longStrike === longFromCall + strikeHigh;
    signal shortFromCall;
    shortFromCall <== isCall * (strikeHigh - strikeLow);
    shortStrike === shortFromCall + strikeLow;

    component owner = OwnerPub();
    owner.spendingKey <== spendingKey;

    component optionNote = OptionCommitment();
    optionNote.assetId <== assetId;
    optionNote.isCall <== isCall;
    optionNote.strikeLow <== strikeLow;
    optionNote.strikeHigh <== strikeHigh;
    optionNote.expiry <== expiry;
    optionNote.sizeBucket <== sizeBucket;
    optionNote.ownerPub <== owner.out;
    optionNote.blinding <== blindingOption;

    component membership = MerklePath(depth);
    membership.leaf <== optionNote.out;
    for (var i = 0; i < depth; i++) {
        membership.pathElements[i] <== pathElements[i];
        membership.pathIndices[i] <== pathIndices[i];
    }
    membership.root === optionRoot;

    component leafIndex = LeafIndex(depth);
    for (var i = 0; i < depth; i++) {
        leafIndex.pathIndices[i] <== pathIndices[i];
    }

    component nullifier = Nullifier(15);
    nullifier.spendingKey <== spendingKey;
    nullifier.commitment <== optionNote.out;
    nullifier.leafIndex <== leafIndex.out;
    nullifier.out === optionNullifier;

    component rhoPayout = DerivedRho();
    rhoPayout.nullifier <== nullifier.out;
    rhoPayout.outputIndex <== 1;

    component tagPayout = AssetTag();
    tagPayout.assetId <== assetId;
    tagPayout.chainHome <== chainHome;
    component commitPayout = UsdcCommitment();
    commitPayout.value <== 0;
    commitPayout.blinding <== blindingPayout;
    commitPayout.rho <== rhoPayout.out;
    commitPayout.ownerPub <== ownerPayout;
    commitPayout.assetTag <== tagPayout.out;
    commitPayout.out === payoutCommitment;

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

component main {public [optionRoot, optionNullifier, payoutCommitment, extDataHash]} = OptionDummyClaim(20, 64);
