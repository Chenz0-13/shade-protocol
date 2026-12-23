pragma circom 2.0.0;

include "lib/common.circom";

// OptionNote settlement claim. Testnet only, unaudited.
// Spends one OptionNote and mints one shielded USDC payout note.
// Payout is bound in-circuit to the capped European spread formula.
//
// Public: optionRoot, optionNullifier, payoutCommitment, payout, settlementPrice, extDataHash
//
// A single-party development setup is devnet-only. Real funds require an MPC
// ceremony and an independent ZK audit. This file is not that ceremony.

template OptionSettle(depth, valueBits) {
    signal input optionRoot;
    signal input optionNullifier;
    signal input payoutCommitment;
    signal input payout;
    signal input settlementPrice;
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

    component rangePayout = AssertRange(valueBits);
    rangePayout.value <== payout;
    component rangeSettle = AssertRange(64);
    rangeSettle.value <== settlementPrice;
    component rangePremium = AssertRange(valueBits);
    rangePremium.value <== premium;
    component rangeFee = AssertRange(valueBits);
    rangeFee.value <== fee;
    component rangeChain = AssertRange(64);
    rangeChain.value <== chainId;
    component rangeBucket = AssertRange(64);
    rangeBucket.value <== sizeBucket;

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

    component payoff = SpreadPayout();
    payoff.isCall <== isCall;
    payoff.strikeLow <== strikeLow;
    payoff.strikeHigh <== strikeHigh;
    payoff.settlementPrice <== settlementPrice;
    payoff.size <== size;
    payoff.payout <== payout;

    component rhoPayout = DerivedRho();
    rhoPayout.nullifier <== nullifier.out;
    rhoPayout.outputIndex <== 1;

    component tagPayout = AssetTag();
    tagPayout.assetId <== assetId;
    tagPayout.chainHome <== chainHome;
    component commitPayout = UsdcCommitment();
    commitPayout.value <== payout;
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

component main {public [optionRoot, optionNullifier, payoutCommitment, payout, settlementPrice, extDataHash]} = OptionSettle(20, 64);
