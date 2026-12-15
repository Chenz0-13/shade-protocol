// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadrBase} from "./ShadrBase.sol";
import {CoverLedger} from "../../src/shadr/CoverLedger.sol";
import {FeeRouter} from "../../src/shadr/FeeRouter.sol";
import {Governed} from "../../src/shadr/Governed.sol";

contract CoverLedgerTest is ShadrBase {
    address internal p;

    function setUp() public override {
        super.setUp();
        p = address(pool);
    }

    function _units() internal view returns (int256) {
        return ledger.poolInfo(p).units;
    }

    function testWhaleCountsOneUnitAndDustCountsNone() public {
        pool.deposit(100 ether);
        assertEq(_units(), 1e18);
        pool.deposit(0.001 ether);
        assertEq(_units(), 1e18);
        pool.deposit(0.5 ether);
        assertEq(_units(), 1.5e18);
        assertEq(ledger.poolInfo(p).tvl, 100.501 ether);
    }

    function testWithdrawalsSubtractFullSize() public {
        pool.deposit(100 ether);
        pool.withdraw(50 ether);
        assertEq(_units(), 1e18 - 50e18);
        assertEq(ledger.matureCover(p), 0);
    }

    function testOnlyReporterCanReport() public {
        vm.expectRevert(CoverLedger.NotReporter.selector);
        ledger.onDeposit(p, 1 ether);
    }

    /// Mature cover is the minimum over W epochs: rises slowly, falls fast.
    function testMatureCoverRisesSlowlyFallsFast() public {
        _deposits(10, 1 ether);
        _advance(4);
        assertEq(ledger.matureCover(p), 0);
        _advance(1);
        assertEq(ledger.matureCover(p), 10e18);
        pool.withdraw(1 ether);
        assertEq(ledger.matureCover(p), 9e18);
        // Redepositing in the same epoch does not erase the dip.
        pool.deposit(1 ether);
        assertEq(ledger.matureCover(p), 9e18);
        _advance(4);
        assertEq(ledger.matureCover(p), 9e18);
        _advance(1);
        assertEq(ledger.matureCover(p), 10e18);
    }

    function testEmissionsReleaseOnlyOnNewHighWaterMark() public {
        _deposits(60, 1 ether);
        _advance(6); // closes epoch 5, the first where H reaches 60
        assertEq(ledger.poolInfo(p).hwm, 60e18);
        assertEq(ledger.reserveRemaining(), RESERVE - 60_000e18);

        // Cycling money out and back in never pays twice.
        for (uint256 i = 0; i < 30; i++) {
            pool.withdraw(1 ether);
        }
        _advance(1);
        _deposits(30, 1 ether);
        _advance(6);
        assertEq(ledger.poolInfo(p).hwm, 60e18);
        assertEq(ledger.reserveRemaining(), RESERVE - 60_000e18);

        // Growth past H* is capped: lambda * H* per pool, ever.
        _deposits(80, 1 ether);
        _advance(6);
        assertEq(ledger.poolInfo(p).hwm, HSTAR);
        assertEq(ledger.reserveRemaining(), RESERVE - 100_000e18);
    }

    function testEmissionsIgnoreFees() public {
        for (uint256 i = 0; i < 5; i++) {
            _collect(10 ether, FeeRouter.FeeKind.Exit);
            _advance(1);
        }
        assertEq(ledger.reserveRemaining(), RESERVE);
        assertEq(ledger.availableCredit(p, 1), 0);
    }

    function testEmissionStreamsOverVestEpochs() public {
        _deposits(60, 1 ether);
        _advance(6);
        assertEq(ledger.availableCredit(p, 1), 0);
        _advance(1); // epoch 6 closed: first drip
        assertEq(ledger.availableCredit(p, 1), 5000e18);
        _advance(11);
        assertEq(ledger.availableCredit(p, 1), 60_000e18);
        _advance(3);
        assertEq(ledger.availableCredit(p, 1), 60_000e18);
    }

    function testFeeRailAccumulatorIsFeesOverTvl() public {
        _deposits(10, 1 ether);
        _collect(1 ether, FeeRouter.FeeKind.Exit); // empty pool: 60% cover
        _advance(1);
        (uint256 accF,,,) = ledger.epochRecord(p, 0);
        assertEq(accF, 0.06e18);
        assertEq(ledger.availableCredit(p, 0), 0.6 ether);
    }

    function testUnredeemedCreditExpiresToTheBurn() public {
        _deposits(10, 1 ether);
        _collect(1 ether, FeeRouter.FeeKind.Exit);
        _advance(26);
        ledger.expireCredit(p, 0, 64);
        assertEq(ledger.availableCredit(p, 0), 0.6 ether);
        _advance(1);
        ledger.expireCredit(p, 0, 64);
        assertEq(ledger.availableCredit(p, 0), 0);
        (uint256 cover,, uint256 burn) = _bucket(p);
        assertEq(cover, 0);
        assertEq(burn, 0.15 ether + 0.6 ether);
    }

    function testExpiredShadrCreditIsBurned() public {
        _deposits(60, 1 ether);
        _advance(6 + 12 + 27);
        uint256 burnedBefore = token.totalBurned();
        ledger.expireCredit(p, 1, 64);
        assertEq(token.totalBurned() - burnedBefore, 60_000e18);
    }

    function testYearlyCapClipsAndUnusedCapIsBurned() public {
        address big = address(0xB16);
        ledger.registerPool(big, address(0), address(this), 1 ether, 0.01 ether, 1000e18, 1_000_000e18);
        for (uint256 i = 0; i < 200; i++) {
            ledger.onDeposit(big, 1 ether);
        }
        vm.warp(vm.getBlockTimestamp() + 6 weeks);
        ledger.sync(big);
        ledger.sync(p);
        assertEq(ledger.yearReleased(0), 30_000_000e18);
        assertEq(ledger.poolInfo(big).hwm, 30e18);

        vm.expectRevert(CoverLedger.TooEarly.selector);
        ledger.burnUnusedYearCap(0);

        vm.warp(vm.getBlockTimestamp() + 48 weeks);
        ledger.sync(big);
        ledger.sync(p);
        assertEq(ledger.yearReleased(1), 30_000_000e18);
        uint256 burnedBefore = token.totalBurned();
        ledger.burnUnusedYearCap(0);
        assertEq(token.totalBurned(), burnedBefore);
    }

    function testUnusedCapBurnedAtYearEnd() public {
        _deposits(60, 1 ether);
        vm.warp(vm.getBlockTimestamp() + 52 weeks);
        ledger.sync(p);
        uint256 burnedBefore = token.totalBurned();
        ledger.burnUnusedYearCap(0);
        assertEq(token.totalBurned() - burnedBefore, 30_000_000e18 - 60_000e18);
        vm.expectRevert(CoverLedger.OutOfBounds.selector);
        ledger.burnUnusedYearCap(0);
    }

    function testEpochLeavesBuildAKnownRoot() public {
        _deposits(10, 1 ether);
        uint256 empty = ledger.epochRoot(p);
        assertTrue(ledger.isKnownEpochRoot(p, empty));
        _advance(3);
        uint256 root = ledger.commitEpochLeaves(p, 10);
        assertEq(ledger.poolInfo(p).leafEpochs, 3);
        assertTrue(root != empty);
        assertTrue(ledger.isKnownEpochRoot(p, root));
        assertFalse(ledger.isKnownEpochRoot(p, root + 1));
    }

    function testLargeBacklogNeedsPoke() public {
        vm.warp(vm.getBlockTimestamp() + 70 weeks);
        vm.expectRevert(CoverLedger.EpochBacklog.selector);
        pool.deposit(1 ether);
        assertFalse(ledger.poke(p, 10));
        pool.deposit(1 ether);
    }

    function testPoolParamsMoveWithinBoundsAndCooldown() public {
        vm.startPrank(address(tl));
        vm.expectRevert(CoverLedger.OutOfBounds.selector);
        ledger.setHStar(p, HSTAR * 2);
        ledger.setHStar(p, HSTAR * 3 / 2);
        vm.expectRevert(CoverLedger.Cooldown.selector);
        ledger.setHStar(p, HSTAR);
        vm.expectRevert(CoverLedger.OutOfBounds.selector);
        ledger.lowerLambda(p, LAMBDA + 1);
        ledger.lowerLambda(p, LAMBDA / 2);
        vm.expectRevert(CoverLedger.OutOfBounds.selector);
        ledger.lowerYearCap(0, 31_000_000e18);
        ledger.lowerYearCap(0, 20_000_000e18);
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 90 days);
        vm.prank(address(tl));
        ledger.setHStar(p, HSTAR);
    }

    function testPoolParamsAreTimelockOnly() public {
        vm.expectRevert(Governed.NotGoverned.selector);
        ledger.setHStar(p, HSTAR);
    }

    function testConsumeCreditIsMinterOnly() public {
        vm.expectRevert(CoverLedger.NotMinter.selector);
        ledger.consumeCredit(p, 0, 1);
    }
}
