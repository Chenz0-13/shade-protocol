// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadrBase} from "./ShadrBase.sol";
import {ShadrTimelock} from "../../src/shadr/ShadrTimelock.sol";
import {FeeRouter} from "../../src/shadr/FeeRouter.sol";
import {Governed} from "../../src/shadr/Governed.sol";

contract ShadrTimelockTest is ShadrBase {
    bytes internal setFees = abi.encodeCall(FeeRouter.setFees, (5, 8, 40));

    function testChangeAppliesOnlyAfterFourteenDays() public {
        vm.prank(proposer);
        tl.queue(address(router), setFees, bytes32(0));
        vm.warp(vm.getBlockTimestamp() + 14 days - 1);
        vm.expectRevert(ShadrTimelock.NotReady.selector);
        tl.execute(address(router), setFees, bytes32(0));
        vm.warp(vm.getBlockTimestamp() + 1);
        tl.execute(address(router), setFees, bytes32(0));
        assertEq(router.exitFeeMaxBps(), 40);
        assertEq(router.shieldFeeBps(), 5);
    }

    function testTimelockStillEnforcesHardBounds() public {
        bytes memory bad = abi.encodeCall(FeeRouter.setFees, (5, 10, 51));
        vm.prank(proposer);
        tl.queue(address(router), bad, bytes32(0));
        vm.warp(vm.getBlockTimestamp() + 14 days);
        vm.expectRevert();
        tl.execute(address(router), bad, bytes32(0));
    }

    function testOnlyProposerQueuesAndCancels() public {
        vm.expectRevert(ShadrTimelock.NotProposer.selector);
        tl.queue(address(router), setFees, bytes32(0));
        vm.prank(proposer);
        bytes32 id = tl.queue(address(router), setFees, bytes32(0));
        vm.prank(proposer);
        tl.cancel(id);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        vm.expectRevert(ShadrTimelock.NotQueued.selector);
        tl.execute(address(router), setFees, bytes32(0));
    }

    function testStaleOperationsCannotRun() public {
        vm.prank(proposer);
        tl.queue(address(router), setFees, bytes32(0));
        vm.warp(vm.getBlockTimestamp() + 28 days + 1);
        vm.expectRevert(ShadrTimelock.Stale.selector);
        tl.execute(address(router), setFees, bytes32(0));
    }

    function testNothingCanBeQueuedPastOssification() public {
        vm.warp(tl.ossifyAt() - 14 days + 1);
        vm.prank(proposer);
        vm.expectRevert(ShadrTimelock.Ossified.selector);
        tl.queue(address(router), setFees, bytes32(0));
    }

    function testRenounceOssifiesEarly() public {
        vm.prank(proposer);
        tl.renounce();
        assertTrue(tl.isOssified());
        vm.prank(proposer);
        vm.expectRevert(ShadrTimelock.NotProposer.selector);
        tl.queue(address(router), setFees, bytes32(0));
    }

    function testProposerHandoverGoesThroughTheDelay() public {
        vm.expectRevert(ShadrTimelock.NotSelf.selector);
        tl.setProposer(address(0xBEEF));
        bytes memory call = abi.encodeCall(ShadrTimelock.setProposer, (address(0xBEEF)));
        vm.prank(proposer);
        tl.queue(address(tl), call, bytes32(0));
        vm.warp(vm.getBlockTimestamp() + 14 days);
        tl.execute(address(tl), call, bytes32(0));
        assertEq(tl.proposer(), address(0xBEEF));
    }

    function testConstructorRejectsZeroProposer() public {
        vm.expectRevert(ShadrTimelock.BadProposer.selector);
        new ShadrTimelock(address(0), block.timestamp + 730 days);
    }

    function testOssifyTimeIsBounded() public {
        vm.expectRevert(ShadrTimelock.BadOssifyTime.selector);
        new ShadrTimelock(proposer, block.timestamp + 4 * 365 days);
        vm.expectRevert(ShadrTimelock.BadOssifyTime.selector);
        new ShadrTimelock(proposer, block.timestamp + 1 days);
    }

    function testInitializerLosesAllPowerAfterLock() public {
        router.setFees(10, 10, 50);
        router.lockInit();
        vm.expectRevert(Governed.NotGoverned.selector);
        router.setFees(10, 10, 50);
        vm.expectRevert(Governed.NotInitializer.selector);
        router.lockInit();
    }

    function testStrangersCannotSetParameters() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(Governed.NotGoverned.selector);
        router.setFees(10, 10, 50);
    }
}
