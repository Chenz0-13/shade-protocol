// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadrBase} from "./ShadrBase.sol";
import {WorkBond} from "../../src/shadr/WorkBond.sol";
import {FeeRouter} from "../../src/shadr/FeeRouter.sol";

contract WorkBondTest is ShadrBase {
    uint256 internal relayerKey = 0xA11CE5;
    address internal relayer;
    address internal passive = address(0x9A551);
    address internal p;

    function setUp() public override {
        super.setUp();
        p = address(pool);
        relayer = vm.addr(relayerKey);
        bond.setMeter(0, address(this));
        bond.setMeter(1, address(this));
        token.transfer(relayer, 1_000_000e18);
        token.transfer(passive, 1_000_000e18);
        vm.startPrank(relayer);
        token.approve(address(bond), type(uint256).max);
        bond.bond(0, 100_000e18);
        vm.stopPrank();
        vm.startPrank(passive);
        token.approve(address(bond), type(uint256).max);
        bond.bond(0, 500_000e18);
        vm.stopPrank();
    }

    function testWorkIsPaidProRataInThePoolAsset() public {
        bond.recordWork(0, relayer, p, 3);
        _collect(1 ether, FeeRouter.FeeKind.Exit);
        uint64 e = ledger.currentEpoch();
        vm.expectRevert(WorkBond.TooEarly.selector);
        vm.prank(relayer);
        bond.claimWork(p, e);
        _advance(1);
        vm.prank(relayer);
        uint256 paid = bond.claimWork(p, e);
        assertEq(paid, 0.15 ether);
        assertEq(relayer.balance, 0.15 ether);
        vm.prank(relayer);
        vm.expectRevert(WorkBond.AlreadyDone.selector);
        bond.claimWork(p, e);
    }

    /// No passive staking: a bigger bond with no work earns nothing.
    function testBondAloneEarnsNothing() public {
        bond.recordWork(0, relayer, p, 1);
        _collect(1 ether, FeeRouter.FeeKind.Exit);
        uint64 e = ledger.currentEpoch();
        _advance(1);
        vm.startPrank(passive);
        vm.expectRevert(WorkBond.NothingToClaim.selector);
        bond.claimWork(p, e);
        vm.expectRevert(WorkBond.NothingToClaim.selector);
        bond.claimBootstrap(e);
        vm.stopPrank();
    }

    function testOnlyMeterRecordsAndOnlyForActiveBonds() public {
        vm.prank(relayer);
        vm.expectRevert(WorkBond.NotMeter.selector);
        bond.recordWork(0, relayer, p, 1);
        vm.expectRevert(WorkBond.NotActive.selector);
        bond.recordWork(0, address(0xD00D), p, 1);
        vm.expectRevert(WorkBond.UnknownPool.selector);
        bond.recordWork(0, relayer, address(0xD00D), 1);
    }

    function testUnclaimedOrUnearnedWorkFeesGoToTheBurn() public {
        _collect(1 ether, FeeRouter.FeeKind.Exit);
        uint64 e = ledger.currentEpoch();
        _advance(1);
        bond.expireWork(p, e); // nobody worked: expires right away
        (, uint256 work, uint256 burn) = _bucket(p);
        assertEq(work, 0);
        assertEq(burn, 0.15 ether + 0.15 ether);
    }

    function testBootstrapPaysWorkersAndBurnsIdleEpochs() public {
        bond.recordWork(0, relayer, p, 1);
        uint64 e = ledger.currentEpoch();
        _advance(2);
        vm.prank(relayer);
        uint256 paid = bond.claimBootstrap(e);
        assertEq(paid, uint256(15_000_000e18) / 52);
        uint256 burnedBefore = token.totalBurned();
        bond.expireBootstrap(e + 1);
        assertEq(token.totalBurned() - burnedBefore, uint256(15_000_000e18) / 52);
        assertEq(bond.bootstrapForEpoch(4 * 52), 0);
    }

    function testUnbondWaitsFourteenDays() public {
        vm.startPrank(relayer);
        bond.requestUnbond(0, 50_000e18);
        vm.expectRevert(WorkBond.TooEarly.selector);
        bond.withdraw(0);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        bond.withdraw(0);
        vm.stopPrank();
        (uint256 amount,,) = bond.bonds(relayer, 0);
        assertEq(amount, 50_000e18);
        assertFalse(bond.isActive(relayer, 0));
    }

    function _sign(uint256 key, bytes32 structHash) internal view returns (bytes memory) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", bond.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function testRelayerMissingItsSignedDeadlineIsSlashedAndBurned() public {
        uint64 deadline = uint64(vm.getBlockTimestamp() + 1 hours);
        bytes memory sig = _sign(
            relayerKey, keccak256(abi.encode(bond.RELAY_TYPEHASH(), relayer, p, uint256(77), uint256(1e15), deadline))
        );
        vm.expectRevert(WorkBond.TooEarly.selector);
        bond.challengeRelayer(relayer, p, 77, 1e15, deadline, sig);
        vm.warp(deadline + 1);
        address user = address(0x05E5);
        uint256 burnedBefore = token.totalBurned();
        vm.prank(user);
        bond.challengeRelayer(relayer, p, 77, 1e15, deadline, sig);
        (uint256 amount,,) = bond.bonds(relayer, 0);
        assertEq(amount, 90_000e18);
        assertEq(token.balanceOf(user), 2_000e18);
        assertEq(token.totalBurned() - burnedBefore, 8_000e18);
        vm.expectRevert(WorkBond.AlreadyDone.selector);
        bond.challengeRelayer(relayer, p, 77, 1e15, deadline, sig);
    }

    function testRelayerThatSubmittedCannotBeSlashed() public {
        uint64 deadline = uint64(vm.getBlockTimestamp() + 1 hours);
        bytes memory sig = _sign(
            relayerKey, keccak256(abi.encode(bond.RELAY_TYPEHASH(), relayer, p, uint256(78), uint256(0), deadline))
        );
        pool.setSpent(78);
        vm.warp(deadline + 1);
        vm.expectRevert(WorkBond.NotAFault.selector);
        bond.challengeRelayer(relayer, p, 78, 0, deadline, sig);
    }

    function testForgedSignatureRejected() public {
        uint64 deadline = uint64(vm.getBlockTimestamp() + 1 hours);
        bytes memory sig = _sign(
            0xBADBAD, keccak256(abi.encode(bond.RELAY_TYPEHASH(), relayer, p, uint256(79), uint256(0), deadline))
        );
        vm.warp(deadline + 1);
        vm.expectRevert(WorkBond.BadSignature.selector);
        bond.challengeRelayer(relayer, p, 79, 0, deadline, sig);
    }

    function testAttestorEquivocationIsSlashed() public {
        uint256 attKey = 0xA77E57;
        address attestor = vm.addr(attKey);
        token.transfer(attestor, 200_000e18);
        vm.startPrank(attestor);
        token.approve(address(bond), type(uint256).max);
        bond.bond(1, 200_000e18);
        vm.stopPrank();
        bytes32 a = keccak256("clean");
        bytes32 b2 = keccak256("sanctioned");
        bytes memory sigA =
            _sign(attKey, keccak256(abi.encode(bond.ATTEST_TYPEHASH(), attestor, uint256(5), uint64(3), a)));
        bytes memory sigB =
            _sign(attKey, keccak256(abi.encode(bond.ATTEST_TYPEHASH(), attestor, uint256(5), uint64(3), b2)));
        vm.expectRevert(WorkBond.NotAFault.selector);
        bond.challengeAttestor(attestor, 5, 3, a, sigA, a, sigA);
        bond.challengeAttestor(attestor, 5, 3, a, sigA, b2, sigB);
        (uint256 amount,,) = bond.bonds(attestor, 1);
        assertEq(amount, 100_000e18);
    }

    function testSlashingReachesUnbondingFunds() public {
        vm.prank(relayer);
        bond.requestUnbond(0, 100_000e18);
        uint64 deadline = uint64(vm.getBlockTimestamp() + 1 hours);
        bytes memory sig = _sign(
            relayerKey, keccak256(abi.encode(bond.RELAY_TYPEHASH(), relayer, p, uint256(80), uint256(0), deadline))
        );
        vm.warp(deadline + 1);
        bond.challengeRelayer(relayer, p, 80, 0, deadline, sig);
        (uint256 amount, uint256 unbonding,) = bond.bonds(relayer, 0);
        assertEq(amount, 90_000e18);
        assertEq(unbonding, 90_000e18);
    }

    function testCuratorFaultsAreReservedForTheComplianceLayer() public {
        vm.expectRevert(WorkBond.NotImplemented.selector);
        bond.challengeCurator(address(1), "");
    }

    function testSlashBoundsAreHardCoded() public {
        vm.expectRevert(WorkBond.OutOfBounds.selector);
        bond.setSlashParams(5001, 1000, 1000);
        vm.expectRevert(WorkBond.OutOfBounds.selector);
        bond.setMinBond(0, 10_000_001e18);
    }
}
