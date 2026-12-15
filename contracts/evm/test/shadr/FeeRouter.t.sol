// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadrBase, MockSwapper, MockErc20} from "./ShadrBase.sol";
import {FeeRouter} from "../../src/shadr/FeeRouter.sol";
import {ShadrMath} from "../../src/shadr/ShadrMath.sol";
import {IBuybackSwapper} from "../../src/shadr/interfaces/IShadr.sol";

contract MathHarness {
    function exitFeeRate(uint256 h, uint256 age) external pure returns (uint256) {
        return ShadrMath.exitFeeRate(h, 10, 50, age, 26);
    }

    function cover(uint256 h) external pure returns (uint256) {
        return ShadrMath.coverShareBps(h, 3000, 10_000);
    }
}

contract FeeRouterTest is ShadrBase {
    MathHarness internal math;

    function setUp() public override {
        super.setUp();
        math = new MathHarness();
    }

    /// Design table "Exit fee priced by consumption" (no launch discount).
    function testExitFeeCurveMatchesDesignTable() public view {
        assertEq(math.exitFeeRate(0, 26), 0.005e18);
        assertEq(math.exitFeeRate(0.25e18, 26), 0.00325e18);
        assertEq(math.exitFeeRate(0.5e18, 26), 0.002e18);
        assertEq(math.exitFeeRate(0.75e18, 26), 0.00125e18);
        assertEq(math.exitFeeRate(1e18, 26), 0.001e18);
    }

    /// New pools top out near 0.20% and the discount fades out over 26 weeks or at 50% health.
    function testLaunchDiscount() public view {
        assertEq(math.exitFeeRate(0, 0), 0.002e18);
        assertEq(math.exitFeeRate(0, 13), 0.0035e18);
        assertEq(math.exitFeeRate(0.5e18, 0), 0.002e18);
    }

    function testCoverShareMatchesDesignTable() public view {
        assertEq(math.cover(0), 6000);
        assertEq(math.cover(0.25e18), 5250);
        assertEq(math.cover(0.5e18), 4500);
        assertEq(math.cover(0.75e18), 3750);
        assertEq(math.cover(1e18), 3000);
    }

    function testFreshPoolSplitIsSixtyFifteenTenFifteen() public {
        _collect(1 ether, FeeRouter.FeeKind.Exit);
        (uint256 cover, uint256 work, uint256 burn) = _bucket(address(pool));
        assertEq(cover, 0.6 ether);
        assertEq(work, 0.15 ether);
        assertEq(burn, 0.15 ether);
        assertEq(router.securityOwed(address(0)), 0.1 ether);
        assertEq(router.workFees(address(pool), ledger.currentEpoch()), 0.15 ether);
        assertEq(ledger.coverFeesIn(address(pool), ledger.currentEpoch()), 0.6 ether);
    }

    function testHealthyPoolBurnsFortyFivePercent() public {
        _deposits(100, 1 ether);
        _advance(5);
        assertEq(ledger.health(address(pool)), 1e18);
        _collect(1 ether, FeeRouter.FeeKind.Exit);
        (uint256 cover,, uint256 burn) = _bucket(address(pool));
        assertEq(cover, 0.3 ether);
        assertEq(burn, 0.45 ether);
        // Healthy and past launch window? Only 5 weeks old, but h >= 50% so no discount: 0.10%.
        assertEq(router.quoteExitFee(address(pool), 100 ether), 0.1 ether);
    }

    function testTeleportTollIsFullyBurned() public {
        _collect(1 ether, FeeRouter.FeeKind.Toll);
        (uint256 cover, uint256 work, uint256 burn) = _bucket(address(pool));
        assertEq(cover + work, 0);
        assertEq(burn, 1 ether);
    }

    function testCollectRejectsWrongValueAndUnknownPool() public {
        vm.deal(address(this), 1 ether);
        vm.expectRevert(FeeRouter.BadValue.selector);
        router.collect{value: 1}(address(pool), FeeRouter.FeeKind.Exit, 2);
        vm.expectRevert(FeeRouter.UnknownPool.selector);
        router.collect{value: 1}(address(0xdead), FeeRouter.FeeKind.Exit, 1);
    }

    function testCheckExitFeeAcceptsQuoteOrMore() public view {
        uint256 q = router.quoteExitFee(address(pool), 10 ether);
        assertEq(q, 0.02 ether); // empty, brand-new pool: 0.20%
        assertTrue(router.checkExitFee(address(pool), 10 ether, q));
        assertTrue(router.checkExitFee(address(pool), 10 ether, q + 1));
        assertFalse(router.checkExitFee(address(pool), 10 ether, q - 1));
    }

    function testSweepBurnBuysBackAndBurnsInSlices() public {
        MockSwapper swapper = new MockSwapper(address(token), 1000);
        token.transfer(address(swapper), 1_000_000e18);
        router.setSwapper(IBuybackSwapper(address(swapper)));
        _collect(10 ether, FeeRouter.FeeKind.Toll);

        vm.expectRevert(FeeRouter.OutOfBounds.selector);
        router.sweepBurn(address(pool), 1.5 ether, 0);

        uint256 burnedBefore = token.totalBurned();
        router.sweepBurn(address(pool), 1 ether, 1000 ether);
        assertEq(token.totalBurned() - burnedBefore, 1000 ether);

        vm.expectRevert(FeeRouter.Cooldown.selector);
        router.sweepBurn(address(pool), 0.5 ether, 0);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.expectRevert(FeeRouter.Slippage.selector);
        router.sweepBurn(address(pool), 0.5 ether, 501 ether);
    }

    function testShadrPoolBurnsDirectly() public {
        address shadrPoolAddr = address(0x5AD);
        ledger.registerPool(shadrPoolAddr, address(token), address(this), 1000e18, 10e18, HSTAR, 0);
        token.approve(address(router), 100e18);
        router.collect(shadrPoolAddr, FeeRouter.FeeKind.Toll, 100e18);
        uint256 burnedBefore = token.totalBurned();
        router.sweepBurn(shadrPoolAddr, 100e18, 0);
        assertEq(token.totalBurned() - burnedBefore, 100e18);
    }

    function testErc20PoolFeesAndSecurityFlush() public {
        MockErc20 usdc = new MockErc20();
        address usdcPool = address(0x05DC);
        ledger.registerPool(usdcPool, address(usdc), address(this), 1000e6, 10e6, HSTAR, LAMBDA);
        usdc.mint(address(this), 1000e6);
        usdc.approve(address(router), 1000e6);
        router.collect(usdcPool, FeeRouter.FeeKind.Exit, 1000e6);
        assertEq(router.securityOwed(address(usdc)), 100e6);
        router.flushSecurity(address(usdc));
        assertEq(usdc.balanceOf(security), 100e6);
        assertEq(router.securityOwed(address(usdc)), 0);
    }

    function testBoundsRejectOutOfRangeValues() public {
        vm.expectRevert(FeeRouter.OutOfBounds.selector);
        router.setSplit(3600, 10_000, 1500, 1000); // rho above 0.35
        vm.expectRevert(FeeRouter.OutOfBounds.selector);
        router.setSplit(3500, 10_000, 2000, 1500); // cover + work + security > 100%
        vm.expectRevert(FeeRouter.OutOfBounds.selector);
        router.setFees(16, 10, 50); // shield fee above 0.15%
        vm.expectRevert(FeeRouter.OutOfBounds.selector);
        router.setFees(10, 4, 50); // fmin below 0.05%
        vm.expectRevert(FeeRouter.OutOfBounds.selector);
        router.setFees(10, 10, 51); // fmax above 0.50%
        router.setSplit(3500, 10_000, 2000, 1000); // the extreme allowed corner
    }

    /// Wash bound: for any accepted parameters and any pool health, a fee payer gets back at most
    /// 90% of the fee through Cover plus work pay, so self-paid fees always lose money.
    function testFuzz_washBound(uint256 rho, uint256 kappa, uint256 work, uint256 sec, uint256 h) public {
        rho = bound(rho, 0, 5000);
        kappa = bound(kappa, 0, 12_000);
        work = bound(work, 0, 3000);
        sec = bound(sec, 0, 2000);
        h = bound(h, 0, 1e18);
        try router.setSplit(rho, kappa, work, sec) {
            uint256 coverBps = ShadrMath.coverShareBps(h, router.rho(), router.kappa());
            assertLe(coverBps + router.workShare(), 9000);
            assertLe(coverBps + router.workShare() + router.securityShare(), 10_000);
        } catch {}
    }

    function testFuzz_splitConserves(uint96 amount) public view {
        vm.assume(amount > 0);
        (uint256 c, uint256 w, uint256 s, uint256 b) = router.split(address(pool), amount);
        assertEq(c + w + s + b, amount);
    }
}
