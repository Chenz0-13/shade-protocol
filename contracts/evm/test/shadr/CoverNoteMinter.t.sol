// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadrBase, MockShadrPool} from "./ShadrBase.sol";
import {CoverNoteMinter, RejectAllCoverVerifier} from "../../src/shadr/CoverNoteMinter.sol";
import {CoverLedger} from "../../src/shadr/CoverLedger.sol";
import {FeeRouter} from "../../src/shadr/FeeRouter.sol";
import {PoseidonTrees} from "../../src/shadr/PoseidonTrees.sol";
import {ICoverLedger, IFeeRouter, IShadrToken} from "../../src/shadr/interfaces/IShadr.sol";

contract CoverNoteMinterTest is ShadrBase {
    address internal p;
    uint256 internal constant D = 0.1 ether;

    function setUp() public override {
        super.setUp();
        p = address(pool);
        minter.addDenomination(p, 0, D);
        minter.addDenomination(p, 1, 1000e18);
    }

    function _commitments(uint256 k, uint256 seed) internal pure returns (uint256[] memory c) {
        c = new uint256[](k);
        for (uint256 i = 0; i < k; i++) {
            c[i] = seed + i + 1;
        }
    }

    function _healthyPoolWithFees() internal {
        _deposits(60, 1 ether);
        _collect(1 ether, FeeRouter.FeeKind.Exit); // 0.6 ETH to the fee rail
        _advance(6);
        ledger.commitEpochLeaves(p, 64);
    }

    function _accrue(uint256 blockNullifier, uint256 newAccount) internal {
        minter.accrue(p, "", ledger.epochRoot(p), minter.emptyAccountRoot(), blockNullifier, 0, newAccount);
    }

    function testAccrueStaysOffUntilFiftyMatureUnits() public {
        _deposits(40, 1 ether);
        _advance(6);
        uint256 er = ledger.epochRoot(p);
        uint256 ar = minter.emptyAccountRoot();
        vm.expectRevert(CoverNoteMinter.AccrueDisabled.selector);
        minter.accrue(p, "", er, ar, 1, 0, 2);
    }

    function testAccrueChecksRootsAndNullifiers() public {
        _healthyPoolWithFees();
        uint256 root = minter.emptyAccountRoot();
        vm.expectRevert(CoverNoteMinter.UnknownRoot.selector);
        minter.accrue(p, "", 12345, root, 1, 0, 2);
        _accrue(1, 2);
        uint256 er = ledger.epochRoot(p);
        uint256 ar = minter.accountTreeRoot(p);
        vm.expectRevert(CoverNoteMinter.NullifierUsed.selector);
        minter.accrue(p, "", er, ar, 1, 0, 3);
        vm.expectRevert(PoseidonTrees.FieldOverflow.selector);
        minter.accrue(p, "", er, root, type(uint256).max, 0, 3);
    }

    function testRedeemQueuesAndSettlesFixedNotesAfterTheWeek() public {
        _healthyPoolWithFees();
        _accrue(1, 2);
        uint256 accRoot = minter.accountTreeRoot(p);
        minter.redeem(p, 0, D, "", accRoot, 2, 3, _commitments(2, 100));
        assertEq(ledger.availableCredit(p, 0), 0.4 ether);
        uint64 week = ledger.currentEpoch();

        vm.expectRevert(CoverNoteMinter.BatchNotReady.selector);
        minter.settle(p, 0, week, D);
        _advance(1);
        minter.settle(p, 0, week, D);
        assertEq(pool.mintedNotes(), 2);
        assertEq(pool.mintedValue(), 0.2 ether);
        (uint256 cover,,) = _bucket(p);
        assertEq(cover, 0.4 ether);
        vm.expectRevert(CoverNoteMinter.BatchNotReady.selector);
        minter.settle(p, 0, week, D);
    }

    function testRedeemCannotExceedWhatTheRailReleased() public {
        _healthyPoolWithFees();
        _accrue(1, 2);
        uint256 accRoot = minter.accountTreeRoot(p);
        vm.expectRevert(CoverLedger.InsufficientCredit.selector);
        minter.redeem(p, 0, D, "", accRoot, 2, 3, _commitments(7, 100));
    }

    function testRedeemRejectsUnknownDenominationAndTooManyNotes() public {
        _healthyPoolWithFees();
        _accrue(1, 2);
        uint256 accRoot = minter.accountTreeRoot(p);
        vm.expectRevert(CoverNoteMinter.BadDenomination.selector);
        minter.redeem(p, 0, 0.05 ether, "", accRoot, 2, 3, _commitments(1, 100));
        vm.expectRevert(CoverNoteMinter.BadCount.selector);
        minter.redeem(p, 0, D, "", accRoot, 2, 3, _commitments(9, 100));
    }

    function testAccountNullifierCannotBeSpentTwice() public {
        _healthyPoolWithFees();
        _accrue(1, 2);
        uint256 accRoot = minter.accountTreeRoot(p);
        minter.redeem(p, 0, D, "", accRoot, 2, 3, _commitments(1, 100));
        vm.expectRevert(CoverNoteMinter.NullifierUsed.selector);
        minter.redeem(p, 0, D, "", accRoot, 2, 4, _commitments(1, 200));
    }

    function testShadrRailMintsIntoTheShadrPool() public {
        MockShadrPool sp = new MockShadrPool(address(token));
        minter.setShadrPool(address(sp));
        _deposits(60, 1 ether);
        _advance(8); // release at epoch 5, two drips of 5,000 SHADR
        ledger.commitEpochLeaves(p, 64);
        _accrue(1, 2);
        minter.redeem(p, 1, 1000e18, "", minter.accountTreeRoot(p), 2, 3, _commitments(8, 100));
        uint64 week = ledger.currentEpoch();
        _advance(1);
        minter.settle(p, 1, week, 1000e18);
        assertEq(sp.mintedNotes(), 8);
        assertEq(token.balanceOf(address(sp)), 8000e18);
        assertEq(token.allowance(address(minter), address(sp)), 0, "approval is reset and checked");
    }

    function testRejectAllVerifierBlocksEverything() public {
        RejectAllCoverVerifier reject = new RejectAllCoverVerifier();
        CoverNoteMinter locked = new CoverNoteMinter(
            address(tl),
            ICoverLedger(address(ledger)),
            IFeeRouter(address(router)),
            IShadrToken(address(token)),
            reject,
            reject
        );
        _healthyPoolWithFees();
        uint256 root = locked.emptyAccountRoot();
        uint256 er = ledger.epochRoot(p);
        vm.expectRevert(CoverNoteMinter.InvalidProof.selector);
        locked.accrue(p, "", er, root, 1, 0, 2);
    }

    function testRevertWhenProofFails() public {
        _healthyPoolWithFees();
        verifier.set(false);
        uint256 root = minter.emptyAccountRoot();
        uint256 er = ledger.epochRoot(p);
        vm.expectRevert(CoverNoteMinter.InvalidProof.selector);
        minter.accrue(p, "", er, root, 1, 0, 2);
    }
}
