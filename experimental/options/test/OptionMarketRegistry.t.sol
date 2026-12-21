// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {OptionMarketRegistry} from "../src/OptionMarketRegistry.sol";
import {IOptionMarketRegistry} from "../src/interfaces/IOptionMarketRegistry.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";

/// @notice Unit and fuzz tests for the experimental options registry.
/// Testnet only, unaudited.
contract OptionMarketRegistryTest is Test {
    OptionMarketRegistry internal registry;
    MockAggregator internal btcPrimary;
    MockAggregator internal btcSecondary;
    MockAggregator internal ethPrimary;
    MockAggregator internal ethSecondary;

    address internal owner = address(0xA11CE);
    address internal stranger = address(0xB0B);

    bytes32 internal btc;
    bytes32 internal eth;
    bytes32 internal sol;
    bytes32 internal avax;

    uint64 internal constant MAX_STALENESS = 1 hours;
    uint16 internal constant MAX_DEV_BPS = 100; // 1%

    uint256 internal constant STRIKE_LOW = 90_000e8;
    uint256 internal constant STRIKE_HIGH = 90_100e8;
    /// width $100 * size / 100 = $100 USDC when size = 1.
    uint256 internal constant SIZE_FOR_100 = 1;

    function setUp() public {
        vm.warp(1_767_225_600); // 2026-01-01 00:00:00 UTC, a Thursday
        registry = new OptionMarketRegistry(owner);
        btc = registry.ASSET_BTC();
        eth = registry.ASSET_ETH();
        sol = registry.ASSET_SOL();
        avax = registry.ASSET_AVAX();
        btcPrimary = new MockAggregator(8, 95_000e8);
        btcSecondary = new MockAggregator(8, 95_050e8);
        ethPrimary = new MockAggregator(8, 3_500e8);
        ethSecondary = new MockAggregator(8, 3_502e8);

        vm.startPrank(owner);
        registry.configureAsset(btc, address(btcPrimary), address(btcSecondary), MAX_STALENESS, MAX_DEV_BPS);
        registry.configureAsset(eth, address(ethPrimary), address(ethSecondary), MAX_STALENESS, MAX_DEV_BPS);
        vm.stopPrank();
    }

    function test_allowedAssetsAreTheFourCryptoMarkets() public view {
        assertTrue(registry.isAllowedAsset(btc));
        assertTrue(registry.isAllowedAsset(eth));
        assertTrue(registry.isAllowedAsset(sol));
        assertTrue(registry.isAllowedAsset(avax));
        assertFalse(registry.isAllowedAsset(bytes32("DOGE")));
        assertFalse(registry.isAllowedAsset(bytes32(0)));
    }

    function test_configureAssetAndRegisterMarket() public {
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.prank(owner);
        bytes32 id = registry.registerMarket(btc, expiry, STRIKE_LOW, STRIKE_HIGH, SIZE_FOR_100);

        IOptionMarketRegistry.Market memory market = registry.getMarket(id);
        assertEq(market.assetId, btc);
        assertEq(market.expiry, expiry);
        assertEq(market.strikeLow, STRIKE_LOW);
        assertEq(market.strikeHigh, STRIKE_HIGH);
        assertEq(market.size, SIZE_FOR_100);
        assertEq(market.maxPayout, registry.BUCKET_100());
        assertTrue(market.listed);
        assertFalse(market.settled);
    }

    function test_registerRejectsUnknownAsset() public {
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.prank(owner);
        vm.expectRevert(OptionMarketRegistry.UnknownAsset.selector);
        registry.registerMarket(bytes32("DOGE"), expiry, STRIKE_LOW, STRIKE_HIGH, SIZE_FOR_100);
    }

    function test_registerRejectsNonOwner() public {
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.prank(stranger);
        vm.expectRevert(OptionMarketRegistry.NotOwner.selector);
        registry.registerMarket(btc, expiry, STRIKE_LOW, STRIKE_HIGH, SIZE_FOR_100);
    }

    function test_registerRejectsInvalidSpread() public {
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.startPrank(owner);
        vm.expectRevert(OptionMarketRegistry.BadSpread.selector);
        registry.registerMarket(btc, expiry, 0, STRIKE_HIGH, SIZE_FOR_100);
        vm.expectRevert(OptionMarketRegistry.BadSpread.selector);
        registry.registerMarket(btc, expiry, STRIKE_HIGH, STRIKE_LOW, SIZE_FOR_100);
        vm.expectRevert(OptionMarketRegistry.BadSpread.selector);
        registry.registerMarket(btc, expiry, STRIKE_LOW, STRIKE_LOW, SIZE_FOR_100);
        vm.stopPrank();
    }

    function test_registerRejectsNonFridayExpiry() public {
        uint64 thursday = uint64(block.timestamp + 1 days); // Friday 00:00, not 08:00
        vm.prank(owner);
        vm.expectRevert(OptionMarketRegistry.BadExpiry.selector);
        registry.registerMarket(btc, thursday, STRIKE_LOW, STRIKE_HIGH, SIZE_FOR_100);

        uint64 fridayWrongHour = _nextFriday0800(block.timestamp + 1) + 1 hours;
        vm.prank(owner);
        vm.expectRevert(OptionMarketRegistry.BadExpiry.selector);
        registry.registerMarket(btc, fridayWrongHour, STRIKE_LOW, STRIKE_HIGH, SIZE_FOR_100);
    }

    function test_registerRejectsDisallowedBucket() public {
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.prank(owner);
        vm.expectRevert(OptionMarketRegistry.BucketNotAllowed.selector);
        registry.registerMarket(btc, expiry, STRIKE_LOW, STRIKE_HIGH, 7);
    }

    function test_registerRejectsSixthMarketOnSameExpiry() public {
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.startPrank(owner);
        for (uint256 i = 0; i < 5; i++) {
            uint256 low = STRIKE_LOW + i * 200e8;
            uint256 high = low + 100e8;
            registry.registerMarket(btc, expiry, low, high, SIZE_FOR_100);
        }
        uint256 sixthSize = _sizeForBucket(80_000e8, 80_100e8, registry.BUCKET_100());
        vm.expectRevert(OptionMarketRegistry.TooManyMarkets.selector);
        registry.registerMarket(btc, expiry, 80_000e8, 80_100e8, sixthSize);
        vm.stopPrank();
    }

    function test_configureRejectsSameOracleAndBadDecimals() public {
        vm.startPrank(owner);
        vm.expectRevert(OptionMarketRegistry.SameOracle.selector);
        registry.configureAsset(sol, address(btcPrimary), address(btcPrimary), MAX_STALENESS, MAX_DEV_BPS);

        MockAggregator bad = new MockAggregator(18, 100e8);
        vm.expectRevert(OptionMarketRegistry.BadOracle.selector);
        registry.configureAsset(sol, address(btcPrimary), address(bad), MAX_STALENESS, MAX_DEV_BPS);
        vm.stopPrank();
    }

    function test_settlementRevertsBeforeExpiry() public {
        bytes32 id = _listBtc();
        vm.expectRevert(OptionMarketRegistry.ExpiryNotReached.selector);
        registry.recordSettlementPrice(id);
    }

    function test_settlementRevertsOnStalePrimary() public {
        bytes32 id = _listBtc();
        IOptionMarketRegistry.Market memory market = registry.getMarket(id);
        vm.warp(market.expiry);
        btcPrimary.setAnswer(95_000e8, block.timestamp - MAX_STALENESS - 1);
        btcSecondary.setAnswer(95_050e8, block.timestamp);
        vm.expectRevert(OptionMarketRegistry.StaleOracle.selector);
        registry.recordSettlementPrice(id);
    }

    function test_settlementRevertsOnStaleSecondary() public {
        bytes32 id = _listBtc();
        IOptionMarketRegistry.Market memory market = registry.getMarket(id);
        vm.warp(market.expiry);
        btcPrimary.setAnswer(95_000e8, block.timestamp);
        btcSecondary.setAnswer(95_050e8, block.timestamp - MAX_STALENESS - 1);
        vm.expectRevert(OptionMarketRegistry.StaleOracle.selector);
        registry.recordSettlementPrice(id);
    }

    function test_settlementRevertsOnDivergence() public {
        bytes32 id = _listBtc();
        IOptionMarketRegistry.Market memory market = registry.getMarket(id);
        vm.warp(market.expiry);
        btcPrimary.setAnswer(95_000e8, block.timestamp);
        btcSecondary.setAnswer(100_000e8, block.timestamp);
        vm.expectRevert(OptionMarketRegistry.OracleDiverged.selector);
        registry.recordSettlementPrice(id);
        assertFalse(registry.getMarket(id).settled);
    }

    function test_pauseIfOraclesDivergedThenSettlementRevertsPaused() public {
        bytes32 id = _listBtc();
        IOptionMarketRegistry.Market memory market = registry.getMarket(id);
        vm.warp(market.expiry);
        btcPrimary.setAnswer(95_000e8, block.timestamp);
        btcSecondary.setAnswer(100_000e8, block.timestamp);
        registry.pauseIfOraclesDiverged(id);
        assertTrue(registry.getMarket(id).paused);
        vm.expectRevert(OptionMarketRegistry.MarketIsPaused.selector);
        registry.recordSettlementPrice(id);
    }

    function test_cleanMedianSettlement() public {
        bytes32 id = _listBtc();
        IOptionMarketRegistry.Market memory market = registry.getMarket(id);
        vm.warp(market.expiry);
        btcPrimary.setAnswer(96_000e8, block.timestamp);
        btcSecondary.setAnswer(96_100e8, block.timestamp);

        uint256 settled = registry.recordSettlementPrice(id);
        assertEq(settled, 96_050e8);
        IOptionMarketRegistry.Market memory after_ = registry.getMarket(id);
        assertTrue(after_.settled);
        assertEq(after_.settlementPrice, 96_050e8);

        vm.expectRevert(OptionMarketRegistry.AlreadySettled.selector);
        registry.recordSettlementPrice(id);
    }

    function test_ownerEmergencyPauseBlocksSettlementAndListing() public {
        bytes32 id = _listBtc();
        vm.prank(owner);
        registry.setPaused(true);

        uint64 ethExpiry = _nextFriday0800(block.timestamp + 1);
        uint256 ethSize = _sizeForBucket(3_000e8, 3_100e8, registry.BUCKET_100());
        vm.prank(owner);
        vm.expectRevert(OptionMarketRegistry.RegistryIsPaused.selector);
        registry.registerMarket(eth, ethExpiry, 3_000e8, 3_100e8, ethSize);

        IOptionMarketRegistry.Market memory market = registry.getMarket(id);
        vm.warp(market.expiry);
        btcPrimary.setAnswer(96_000e8, block.timestamp);
        btcSecondary.setAnswer(96_000e8, block.timestamp);
        vm.expectRevert(OptionMarketRegistry.RegistryIsPaused.selector);
        registry.recordSettlementPrice(id);
    }

    function test_callAndPutBoundaryPayouts() public view {
        uint256 size = SIZE_FOR_100;
        uint256 cap = registry.BUCKET_100();

        assertEq(registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW, size), 0);
        assertEq(registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW - 1, size), 0);
        assertEq(registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH, size), cap);
        assertEq(registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH + 1, size), cap);

        assertEq(registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH, size), 0);
        assertEq(registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_HIGH + 1, size), 0);
        assertEq(registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW, size), cap);
        assertEq(registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, STRIKE_LOW - 1, size), cap);

        uint256 mid = (STRIKE_LOW + STRIKE_HIGH) / 2;
        uint256 callMid = registry.computeSpreadPayout(true, STRIKE_LOW, STRIKE_HIGH, mid, size);
        uint256 putMid = registry.computeSpreadPayout(false, STRIKE_LOW, STRIKE_HIGH, mid, size);
        assertEq(callMid + putMid, cap);
        assertGt(callMid, 0);
        assertLt(callMid, cap);
    }

    function test_payoutRejectsOverflowingSize() public {
        vm.expectRevert(OptionMarketRegistry.Overflow.selector);
        registry.computeSpreadPayout(true, 1, 3, 3, type(uint256).max);
    }

    function testFuzz_registerRejectsInvalidSpread(uint256 strikeLow, uint256 strikeHigh) public {
        strikeLow = bound(strikeLow, 0, type(uint128).max);
        strikeHigh = bound(strikeHigh, 0, type(uint128).max);
        vm.assume(strikeLow == 0 || strikeLow >= strikeHigh);
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.prank(owner);
        vm.expectRevert(OptionMarketRegistry.BadSpread.selector);
        registry.registerMarket(btc, expiry, strikeLow, strikeHigh, SIZE_FOR_100);
    }

    function testFuzz_registerRejectsNonStandardExpiry(uint64 expiry) public {
        vm.assume(!registry.isStandardExpiry(expiry));
        vm.prank(owner);
        vm.expectRevert(OptionMarketRegistry.BadExpiry.selector);
        registry.registerMarket(btc, expiry, STRIKE_LOW, STRIKE_HIGH, SIZE_FOR_100);
    }

    function testFuzz_callPayoutBoundaries(uint256 settlementPrice, uint256 sizeRaw) public view {
        uint256 size = bound(sizeRaw, 1, 1e12);
        uint256 low = 50_000e8;
        uint256 high = 60_000e8;
        uint256 cap = registry.computeSpreadPayout(true, low, high, high, size);

        uint256 below = bound(settlementPrice, 0, low);
        assertEq(registry.computeSpreadPayout(true, low, high, below, size), 0);

        uint256 above = bound(settlementPrice, high, high + 1_000_000e8);
        assertEq(registry.computeSpreadPayout(true, low, high, above, size), cap);

        uint256 inside = bound(settlementPrice, low + 1, high - 1);
        uint256 payout = registry.computeSpreadPayout(true, low, high, inside, size);
        assertLe(payout, cap);
        assertGe(payout, 0);
        uint256 putPayout = registry.computeSpreadPayout(false, low, high, inside, size);
        assertLe(payout + putPayout, cap + 1); // integer truncation may drop 1 unit
        assertGe(payout + putPayout, cap > 0 ? cap - 1 : 0);
    }

    function testFuzz_putPayoutBoundaries(uint256 settlementPrice, uint256 sizeRaw) public view {
        uint256 size = bound(sizeRaw, 1, 1e12);
        uint256 low = 50_000e8;
        uint256 high = 60_000e8;
        uint256 cap = registry.computeSpreadPayout(false, low, high, low, size);

        uint256 above = bound(settlementPrice, high, high + 1_000_000e8);
        assertEq(registry.computeSpreadPayout(false, low, high, above, size), 0);

        uint256 below = bound(settlementPrice, 0, low);
        assertEq(registry.computeSpreadPayout(false, low, high, below, size), cap);

        uint256 inside = bound(settlementPrice, low + 1, high - 1);
        uint256 payout = registry.computeSpreadPayout(false, low, high, inside, size);
        assertLe(payout, cap);
    }

    function testFuzz_medianSettlement(uint256 primaryRaw, uint256 secondaryRaw) public {
        uint256 primary = bound(primaryRaw, 1e8, 1_000_000e8);
        uint256 secondary = bound(secondaryRaw, 1e8, 1_000_000e8);
        uint256 hi = primary > secondary ? primary : secondary;
        uint256 lo = primary > secondary ? secondary : primary;
        vm.assume(((hi - lo) * 10_000) / hi <= MAX_DEV_BPS);

        bytes32 id = _listBtc();
        uint64 expiry = registry.getMarket(id).expiry;
        vm.warp(expiry);
        btcPrimary.setAnswer(int256(primary), block.timestamp);
        btcSecondary.setAnswer(int256(secondary), block.timestamp);

        uint256 settled = registry.recordSettlementPrice(id);
        assertEq(settled, (primary + secondary) / 2);
        assertTrue(registry.getMarket(id).settled);
    }

    function testFuzz_divergenceReverts(uint256 primaryRaw, uint256 gapRaw) public {
        uint256 primary = bound(primaryRaw, 10_000e8, 200_000e8);
        uint256 minGap = primary / 20 + 1; // at least 5%, well above the 1% band
        uint256 gap = bound(gapRaw, minGap, primary);
        uint256 secondary = primary + gap;

        bytes32 id = _listBtc();
        vm.warp(registry.getMarket(id).expiry);
        btcPrimary.setAnswer(int256(primary), block.timestamp);
        btcSecondary.setAnswer(int256(secondary), block.timestamp);
        vm.expectRevert(OptionMarketRegistry.OracleDiverged.selector);
        registry.recordSettlementPrice(id);
    }

    function _listBtc() internal returns (bytes32 id) {
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.prank(owner);
        id = registry.registerMarket(btc, expiry, STRIKE_LOW, STRIKE_HIGH, SIZE_FOR_100);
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
