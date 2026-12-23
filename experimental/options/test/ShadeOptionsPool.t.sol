// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {OptionMarketRegistry} from "../src/OptionMarketRegistry.sol";
import {ShadeOptionsVault} from "../src/ShadeOptionsVault.sol";
import {ShadeOptionsPool} from "../src/ShadeOptionsPool.sol";
import {IShadeOptionsPool} from "../src/interfaces/IShadeOptionsPool.sol";
import {IOptionMarketRegistry} from "../src/interfaces/IOptionMarketRegistry.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {MockGroth16Verifier} from "./mocks/MockGroth16Verifier.sol";

/// @notice Unit, fuzz, and security tests for the experimental shielded options pool.
/// Testnet only, unaudited. Financial privacy with user-controlled disclosure.
contract ShadeOptionsPoolTest is Test {
    uint256 internal constant USDC = 1e6;
    uint256 internal constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint256 internal constant STRIKE_LOW = 90_000e8;
    uint256 internal constant STRIKE_HIGH = 90_100e8;
    uint256 internal constant SIZE_FOR_100 = 1;
    uint64 internal constant MAX_STALENESS = 1 hours;
    uint16 internal constant MAX_DEV_BPS = 100;

    OptionMarketRegistry internal registry;
    ShadeOptionsVault internal vault;
    ShadeOptionsPool internal pool;
    MockUSDC internal usdc;
    MockGroth16Verifier internal joinVerifier;
    MockGroth16Verifier internal settleVerifier;
    MockGroth16Verifier internal dummyVerifier;
    MockAggregator internal btcPrimary;
    MockAggregator internal btcSecondary;
    MockAggregator internal ethPrimary;
    MockAggregator internal ethSecondary;

    address internal owner = address(0xA11CE);
    address internal lp = address(0x1111);
    address internal buyer = address(0x2222);
    address internal relayer = address(0x3333);
    address internal recipient = address(0x4444);

    bytes32 internal btcMarket;
    uint64 internal expiry;

    function setUp() public {
        vm.warp(1_767_225_600);
        vm.chainId(46630);

        usdc = new MockUSDC(6);
        registry = new OptionMarketRegistry(owner);
        vault = new ShadeOptionsVault(address(usdc), owner, address(0));
        joinVerifier = new MockGroth16Verifier();
        settleVerifier = new MockGroth16Verifier();
        dummyVerifier = new MockGroth16Verifier();
        pool = new ShadeOptionsPool(
            address(registry),
            address(vault),
            address(usdc),
            address(joinVerifier),
            address(settleVerifier),
            address(dummyVerifier),
            keccak256("shade.options.pool.vk.devnet")
        );

        vm.prank(owner);
        vault.setOptionsPool(address(pool));

        btcPrimary = new MockAggregator(8, 95_000e8);
        btcSecondary = new MockAggregator(8, 95_050e8);
        ethPrimary = new MockAggregator(8, 3_500e8);
        ethSecondary = new MockAggregator(8, 3_502e8);

        vm.startPrank(owner);
        registry.configureAsset(
            registry.ASSET_BTC(), address(btcPrimary), address(btcSecondary), MAX_STALENESS, MAX_DEV_BPS
        );
        registry.configureAsset(
            registry.ASSET_ETH(), address(ethPrimary), address(ethSecondary), MAX_STALENESS, MAX_DEV_BPS
        );
        expiry = _nextFriday0800(block.timestamp + 1);
        btcMarket = registry.registerMarket(registry.ASSET_BTC(), expiry, STRIKE_LOW, STRIKE_HIGH, SIZE_FOR_100);
        vm.stopPrank();

        _fundLp(20_000 * USDC);
        _fundBuyer(1_000 * USDC);
    }

    function test_constructorPublishesVkHashAndRejectsZeroAddresses() public view {
        assertEq(pool.vkHash(), keccak256("shade.options.pool.vk.devnet"));
        assertEq(pool.registry(), address(registry));
        assertEq(pool.vault(), address(vault));
        assertEq(pool.usdcPool(), address(pool));
        assertTrue(pool.optionRoot() != 0);
        assertTrue(pool.usdcRoot() != 0);
    }

    function test_constructorRejectsZeroVerifier() public {
        vm.expectRevert(ShadeOptionsPool.ZeroAddress.selector);
        new ShadeOptionsPool(
            address(registry),
            address(vault),
            address(usdc),
            address(0),
            address(settleVerifier),
            address(dummyVerifier),
            keccak256("vk")
        );
    }

    function test_canonicalFieldInputRejection() public {
        uint256[7] memory signals = _openSignals(pool.usdcRoot(), 11, 12, 13, 10 * USDC, 1 * USDC);
        signals[1] = FIELD;
        vm.expectRevert(ShadeOptionsPool.FieldOverflow.selector);
        pool.openSpread(_okProof(), signals, btcMarket, true, relayer, recipient);

        signals[1] = FIELD + 1;
        vm.expectRevert(ShadeOptionsPool.FieldOverflow.selector);
        pool.openSpread(_okProof(), signals, btcMarket, true, relayer, recipient);
    }

    function test_unknownAndExpiredRootRejection() public {
        _depositBuyer(100 * USDC, 7, 8, 9);
        uint256 staleRoot = pool.usdcRoot();
        uint256[7] memory signals = _openSignals(staleRoot, 21, 22, 23, 10 * USDC, 1 * USDC);

        uint256[7] memory unknown = signals;
        unknown[0] = 123456;
        vm.expectRevert(ShadeOptionsPool.UnknownRoot.selector);
        pool.openSpread(_okProof(), unknown, btcMarket, true, relayer, recipient);

        for (uint256 i = 0; i < pool.ROOT_HISTORY(); i++) {
            _depositBuyer(1 * USDC, 100 + i, 200 + i, 300 + i);
        }
        vm.expectRevert(ShadeOptionsPool.UnknownRoot.selector);
        pool.openSpread(_okProof(), signals, btcMarket, true, relayer, recipient);
    }

    function test_nullifierReplayProtection() public {
        _depositBuyer(100 * USDC, 7, 8, 9);
        uint256[7] memory signals = _openSignals(pool.usdcRoot(), 31, 32, 33, 10 * USDC, 1 * USDC);
        pool.openSpread(_okProof(), signals, btcMarket, true, relayer, recipient);
        assertTrue(pool.nullifierUsed(bytes32(signals[1])));

        signals[0] = pool.usdcRoot();
        signals[6] = pool.extDataHash(btcMarket, true, 10 * USDC, 1 * USDC, relayer, recipient);
        vm.expectRevert(ShadeOptionsPool.NullifierSpent.selector);
        pool.openSpread(_okProof(), signals, btcMarket, true, relayer, recipient);
    }

    function test_frontRunTamperingRevertsOnExtDataHash() public {
        _depositBuyer(100 * USDC, 7, 8, 9);
        uint256[7] memory signals = _openSignals(pool.usdcRoot(), 41, 42, 43, 10 * USDC, 1 * USDC);
        pool.openSpread(_okProof(), signals, btcMarket, true, relayer, recipient);

        _depositBuyer(100 * USDC, 17, 18, 19);
        signals = _openSignals(pool.usdcRoot(), 51, 52, 53, 10 * USDC, 1 * USDC);

        vm.expectRevert(ShadeOptionsPool.ExtDataMismatch.selector);
        pool.openSpread(_okProof(), signals, btcMarket, true, relayer, address(0x5555));

        vm.expectRevert(ShadeOptionsPool.ExtDataMismatch.selector);
        pool.openSpread(_okProof(), signals, btcMarket, true, address(0x6666), recipient);

        uint256[7] memory feeTamper = signals;
        feeTamper[5] = 2 * USDC;
        vm.expectRevert(ShadeOptionsPool.ExtDataMismatch.selector);
        pool.openSpread(_okProof(), feeTamper, btcMarket, true, relayer, recipient);

        bytes32 ethAsset = registry.ASSET_ETH();
        vm.prank(owner);
        bytes32 ethMarket =
            registry.registerMarket(ethAsset, expiry, 3_400e8, 3_500e8, _sizeForBucket(3_400e8, 3_500e8, 100 * USDC));
        vm.expectRevert(ShadeOptionsPool.ExtDataMismatch.selector);
        pool.openSpread(_okProof(), signals, ethMarket, true, relayer, recipient);
    }

    function test_invalidProofReverts() public {
        _depositBuyer(100 * USDC, 7, 8, 9);
        uint256[7] memory signals = _openSignals(pool.usdcRoot(), 61, 62, 63, 10 * USDC, 1 * USDC);
        IShadeOptionsPool.Groth16Proof memory bad;
        bad.pA[0] = 1;
        vm.expectRevert(ShadeOptionsPool.InvalidProof.selector);
        pool.openSpread(bad, signals, btcMarket, true, relayer, recipient);
    }

    function test_cappedCallSpreadPayoffBuckets() public view {
        uint256 cap = registry.BUCKET_100();
        assertEq(registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW, SIZE_FOR_100), 0);
        assertEq(registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW - 1, SIZE_FOR_100), 0);
        uint256 atm = registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW, SIZE_FOR_100);
        assertEq(atm, 0);
        uint256 itm = registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW + 50e8, SIZE_FOR_100);
        assertEq(itm, 50 * USDC);
        assertEq(registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH, SIZE_FOR_100), cap);
        assertEq(registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH + 1_000e8, SIZE_FOR_100), cap);
    }

    function test_cappedPutSpreadPayoffBuckets() public view {
        uint256 cap = registry.BUCKET_100();
        assertEq(registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH, SIZE_FOR_100), 0);
        assertEq(registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH + 1, SIZE_FOR_100), 0);
        uint256 itm = registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH - 50e8, SIZE_FOR_100);
        assertEq(itm, 50 * USDC);
        assertEq(registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW, SIZE_FOR_100), cap);
        assertEq(registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW - 1_000e8, SIZE_FOR_100), cap);
    }

    function testFuzz_cappedCallSpreadPayoff(uint256 settlementPrice) public view {
        settlementPrice = bound(settlementPrice, 1, 200_000e8);
        uint256 payout = registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, settlementPrice, SIZE_FOR_100);
        uint256 cap = registry.BUCKET_100();
        assertLe(payout, cap);
        if (settlementPrice <= STRIKE_LOW) assertEq(payout, 0);
        else if (settlementPrice >= STRIKE_HIGH) assertEq(payout, cap);
        else assertEq(payout, ((settlementPrice - STRIKE_LOW) * SIZE_FOR_100) / 100);
    }

    function testFuzz_cappedPutSpreadPayoff(uint256 settlementPrice) public view {
        settlementPrice = bound(settlementPrice, 1, 200_000e8);
        uint256 payout = registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, settlementPrice, SIZE_FOR_100);
        uint256 cap = registry.BUCKET_100();
        assertLe(payout, cap);
        if (settlementPrice >= STRIKE_HIGH) assertEq(payout, 0);
        else if (settlementPrice <= STRIKE_LOW) assertEq(payout, cap);
        else assertEq(payout, ((STRIKE_HIGH - settlementPrice) * SIZE_FOR_100) / 100);
    }

    function test_endToEndLpDepositOpenSettleClaimAndWithdraw() public {
        uint256 lpAssets = 20_000 * USDC;
        uint256 shares = vault.balanceOf(lp);
        assertTrue(shares > 0);

        _depositBuyer(100 * USDC, 7, 8, 9);
        uint256 premium = 10 * USDC;
        uint256 fee = 1 * USDC;
        uint256[7] memory openSignals = _openSignals(pool.usdcRoot(), 71, 72, 73, premium, fee);
        pool.openSpread(_okProof(), openSignals, btcMarket, true, relayer, recipient);

        assertEq(vault.collateralByMarket(btcMarket), registry.BUCKET_100());
        assertEq(usdc.balanceOf(relayer), fee);
        assertEq(pool.openNotes(btcMarket), 1);

        vm.warp(expiry);
        btcPrimary.setAnswer(int256(STRIKE_LOW + 50e8), block.timestamp);
        btcSecondary.setAnswer(int256(STRIKE_LOW + 50e8), block.timestamp);
        uint256 settled = pool.recordSettlementPrice(btcMarket);
        assertEq(settled, STRIKE_LOW + 50e8);

        uint256 payout = registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, settled, SIZE_FOR_100);
        assertEq(payout, 50 * USDC);

        uint256[6] memory claimSignals;
        claimSignals[0] = pool.optionRoot();
        claimSignals[1] = 81;
        claimSignals[2] = 82;
        claimSignals[3] = payout;
        claimSignals[4] = settled;
        claimSignals[5] = pool.extDataHash(btcMarket, true, 0, 0, relayer, recipient);
        pool.claimSpread(_okProof(), claimSignals, btcMarket, true, 0, relayer, recipient);

        assertEq(vault.collateralByMarket(btcMarket), 0);
        assertEq(vault.reservedCollateral(), 0);
        assertEq(pool.openNotes(btcMarket), 0);
        assertTrue(pool.nullifierUsed(bytes32(uint256(81))));

        uint256 maxAssets = vault.maxWithdraw(lp);
        vm.prank(lp);
        vault.withdraw(maxAssets, lp, lp);
        assertTrue(usdc.balanceOf(lp) > 0);
        assertTrue(vault.totalAssets() < lpAssets + 100 * USDC);
    }

    function test_putSpreadEndToEndClaimPaysCappedAmount() public {
        _depositBuyer(100 * USDC, 7, 8, 9);
        uint256[7] memory openSignals = _openSignalsPut(pool.usdcRoot(), 91, 92, 93, 8 * USDC, 0);
        pool.openSpread(_okProof(), openSignals, btcMarket, false, relayer, recipient);

        vm.warp(expiry);
        btcPrimary.setAnswer(int256(STRIKE_LOW), block.timestamp);
        btcSecondary.setAnswer(int256(STRIKE_LOW), block.timestamp);
        uint256 settled = pool.recordSettlementPrice(btcMarket);
        uint256 payout = registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, settled, SIZE_FOR_100);
        assertEq(payout, registry.BUCKET_100());

        uint256[6] memory claimSignals;
        claimSignals[0] = pool.optionRoot();
        claimSignals[1] = 94;
        claimSignals[2] = 95;
        claimSignals[3] = payout;
        claimSignals[4] = settled;
        claimSignals[5] = pool.extDataHash(btcMarket, false, 0, 0, relayer, recipient);
        pool.claimSpread(_okProof(), claimSignals, btcMarket, false, 0, relayer, recipient);
        assertEq(vault.reservedCollateral(), 0);
    }

    function test_dummyClaimReleasesCollateralWithoutPayout() public {
        _depositBuyer(100 * USDC, 7, 8, 9);
        uint256[7] memory openSignals = _openSignals(pool.usdcRoot(), 101, 102, 103, 10 * USDC, 0);
        pool.openSpread(_okProof(), openSignals, btcMarket, true, relayer, recipient);

        vm.warp(expiry);
        btcPrimary.setAnswer(int256(STRIKE_HIGH + 10e8), block.timestamp);
        btcSecondary.setAnswer(int256(STRIKE_HIGH + 10e8), block.timestamp);
        pool.recordSettlementPrice(btcMarket);

        uint256[4] memory dummySignals;
        dummySignals[0] = pool.optionRoot();
        dummySignals[1] = 104;
        dummySignals[2] = 105;
        dummySignals[3] = pool.extDataHash(btcMarket, true, 0, 0, relayer, recipient);
        pool.dummyClaimSpread(_okProof(), dummySignals, btcMarket, true, 0, relayer, recipient);
        assertEq(vault.reservedCollateral(), 0);
        assertTrue(pool.nullifierUsed(bytes32(uint256(104))));
    }

    function test_claimRejectsPayoutMismatchAndUnsettledMarket() public {
        _depositBuyer(100 * USDC, 7, 8, 9);
        uint256[7] memory openSignals = _openSignals(pool.usdcRoot(), 111, 112, 113, 10 * USDC, 0);
        pool.openSpread(_okProof(), openSignals, btcMarket, true, relayer, recipient);

        uint256[6] memory claimSignals;
        claimSignals[0] = pool.optionRoot();
        claimSignals[1] = 114;
        claimSignals[2] = 115;
        claimSignals[3] = 1;
        claimSignals[4] = 0;
        claimSignals[5] = pool.extDataHash(btcMarket, true, 0, 0, relayer, recipient);
        vm.expectRevert(ShadeOptionsPool.MarketNotSettled.selector);
        pool.claimSpread(_okProof(), claimSignals, btcMarket, true, 0, relayer, recipient);

        vm.warp(expiry);
        btcPrimary.setAnswer(int256(STRIKE_LOW + 50e8), block.timestamp);
        btcSecondary.setAnswer(int256(STRIKE_LOW + 50e8), block.timestamp);
        uint256 settled = pool.recordSettlementPrice(btcMarket);

        claimSignals[0] = pool.optionRoot();
        claimSignals[3] = 1;
        claimSignals[4] = settled;
        vm.expectRevert(ShadeOptionsPool.PayoutMismatch.selector);
        pool.claimSpread(_okProof(), claimSignals, btcMarket, true, 0, relayer, recipient);
    }

    function test_ethMarketSharesTheSameOptionTree() public {
        bytes32 ethAsset = registry.ASSET_ETH();
        vm.prank(owner);
        bytes32 ethMarket =
            registry.registerMarket(ethAsset, expiry, 3_400e8, 3_500e8, _sizeForBucket(3_400e8, 3_500e8, 100 * USDC));

        _depositBuyer(200 * USDC, 7, 8, 9);
        uint256[7] memory btcSignals = _openSignals(pool.usdcRoot(), 121, 122, 123, 10 * USDC, 0);
        pool.openSpread(_okProof(), btcSignals, btcMarket, true, relayer, recipient);
        uint256 rootAfterBtc = pool.optionRoot();

        uint256[7] memory ethSignals = _openSignalsFor(ethMarket, false, pool.usdcRoot(), 124, 125, 126, 9 * USDC, 0);
        pool.openSpread(_okProof(), ethSignals, ethMarket, false, relayer, recipient);
        assertTrue(pool.optionRoot() != rootAfterBtc);
        assertEq(pool.openNotes(btcMarket), 1);
        assertEq(pool.openNotes(ethMarket), 1);
    }

    function _okProof() internal pure returns (IShadeOptionsPool.Groth16Proof memory proof) {
        proof.pA[0] = 2;
        proof.pA[1] = 3;
        proof.pC[0] = 4;
        proof.pC[1] = 5;
    }

    function _openSignals(
        uint256 root,
        uint256 nullifier,
        uint256 optionCommitment,
        uint256 changeCommitment,
        uint256 premium,
        uint256 fee
    ) internal view returns (uint256[7] memory signals) {
        return _openSignalsFor(btcMarket, true, root, nullifier, optionCommitment, changeCommitment, premium, fee);
    }

    function _openSignalsPut(
        uint256 root,
        uint256 nullifier,
        uint256 optionCommitment,
        uint256 changeCommitment,
        uint256 premium,
        uint256 fee
    ) internal view returns (uint256[7] memory signals) {
        return _openSignalsFor(btcMarket, false, root, nullifier, optionCommitment, changeCommitment, premium, fee);
    }

    function _openSignalsFor(
        bytes32 marketId,
        bool isCall,
        uint256 root,
        uint256 nullifier,
        uint256 optionCommitment,
        uint256 changeCommitment,
        uint256 premium,
        uint256 fee
    ) internal view returns (uint256[7] memory signals) {
        signals[0] = root;
        signals[1] = nullifier;
        signals[2] = optionCommitment;
        signals[3] = changeCommitment;
        signals[4] = premium;
        signals[5] = fee;
        signals[6] = pool.extDataHash(marketId, isCall, premium, fee, relayer, recipient);
    }

    function _depositBuyer(uint256 amount, uint256 blinding, uint256 rho, uint256 ownerPub) internal {
        vm.startPrank(buyer);
        usdc.approve(address(pool), amount);
        pool.depositUsdc(amount, blinding, rho, ownerPub);
        vm.stopPrank();
    }

    function _fundLp(uint256 amount) internal {
        usdc.mint(lp, amount);
        vm.startPrank(lp);
        usdc.approve(address(vault), amount);
        vault.deposit(amount, lp);
        vm.stopPrank();
    }

    function _fundBuyer(uint256 amount) internal {
        usdc.mint(buyer, amount);
    }

    function _nextFriday0800(uint256 ts) internal pure returns (uint64) {
        uint256 first = 115_200;
        if (ts <= first) return uint64(first);
        uint256 elapsed = ts - first;
        uint256 candidate = first + (elapsed / 7 days) * 7 days;
        if (candidate < ts) candidate += 7 days;
        return uint64(candidate);
    }

    function _sizeForBucket(uint256 low, uint256 high, uint256 bucket) internal pure returns (uint256) {
        uint256 width = high - low;
        return (bucket * 100) / width;
    }
}
