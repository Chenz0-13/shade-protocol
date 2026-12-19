// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {PoolStarkVerifier} from "../../src/pq/pool/PoolStarkVerifier.sol";
import {PoolRecordHasher} from "../../src/pq/pool/PoolRecordHasher.sol";
import {ShadePoolV2} from "../../src/pq/pool/ShadePoolV2.sol";
import {Governed} from "../../src/shadr/Governed.sol";
import {DataContract} from "./PoolStarkVerifier.t.sol";

contract ShadePoolV2Test is Test {
    string constant FX = "test/fixtures/pq-pool/";
    address constant POOL = 0x5aDe000000000000000000000000000000000001;
    address constant TIMELOCK = address(0x7111);
    address constant RELAYER = address(0xbeef);
    address constant ALICE = address(0xa11ce);
    address constant BOB = address(0xb0b);
    uint256 constant UNIT = 1 gwei;
    uint256 constant FEE2 = 1000 gwei;

    PoolStarkVerifier verifier;
    PoolRecordHasher hasher;
    ShadePoolV2 pool;

    struct B {
        bytes proof;
        uint256[8] root;
        bytes recs;
        bytes wds;
    }

    function hexFile(string memory p) internal view returns (bytes memory) {
        string memory s = vm.readFile(p);
        if (bytes(s).length == 0) return "";
        return vm.parseBytes(string.concat("0x", s));
    }

    function setUp() public {
        address prog = DataContract.deploy(hexFile(string.concat(FX, "program.hex")));
        address tab = DataContract.deploy(hexFile(string.concat(FX, "tables.hex")));
        verifier = new PoolStarkVerifier(prog, tab);
        address p2 = DataContract.deploy(hexFile(string.concat(FX, "p2code.hex")));
        hasher = new PoolRecordHasher(p2);
        uint256 empty = vm.parseUint(vm.readFile(string.concat(FX, "pool2/empty_root.txt")));
        deployCodeTo(
            "ShadePoolV2.sol:ShadePoolV2", abi.encode(TIMELOCK, address(hasher), UNIT, empty, address(0)), POOL
        );
        pool = ShadePoolV2(payable(POOL));
        pool.setVerifier(address(verifier));
        pool.lockInit();
        assertEq(pool.asset(), address(0));
    }

    function batch(string memory dir, uint256 k) internal view returns (B memory b) {
        string memory pre = string.concat(FX, dir, "/batch", vm.toString(k));
        b.proof = hexFile(string.concat(pre, ".proof.hex"));
        b.recs = hexFile(string.concat(pre, ".recs.hex"));
        b.wds = hexFile(string.concat(pre, ".wds.hex"));
        string[] memory r = vm.split(vm.readFile(string.concat(pre, ".root")), ",");
        for (uint256 i = 0; i < 8; i++) {
            b.root[i] = vm.parseUint(r[i]);
        }
    }

    function depositAll(string memory dir) internal returns (uint256 total) {
        string[] memory lines = vm.split(vm.readFile(string.concat(FX, dir, "/deposits.txt")), "\n");
        for (uint256 l = 0; l < lines.length; l++) {
            if (bytes(lines[l]).length == 0) continue;
            string[] memory p = vm.split(lines[l], ",");
            uint256[8] memory cm;
            for (uint256 i = 0; i < 8; i++) {
                cm[i] = vm.parseUint(p[i]);
            }
            uint256 v = vm.parseUint(p[8]) * UNIT;
            total += v;
            pool.deposit{value: v + pool.depositBond()}(cm);
        }
    }

    function submit(B memory b) internal returns (uint256 gasUsed) {
        uint256 g = gasleft();
        pool.submitBatch(b.proof, b.root, b.recs, b.wds);
        gasUsed = g - gasleft();
    }

    function test_e2e_deposit_then_withdraw_two() public {
        uint256 total = depositAll("pool2");
        assertEq(pool.pendingDeposits(), 2);
        B memory b1 = batch("pool2", 1);
        uint256 g1 = submit(b1);
        assertEq(pool.leafCount(), 2);
        assertEq(pool.pendingDeposits(), 0);
        uint256[8] memory r = pool.rootLimbs();
        for (uint256 i = 0; i < 8; i++) {
            assertEq(r[i], b1.root[i]);
        }
        B memory b2 = batch("pool2", 2);
        uint256 hg = gasleft();
        hasher.recordChain(b2.recs, b2.wds, POOL);
        hg = hg - gasleft();
        uint256 g2 = submit(b2);
        assertEq(pool.leafCount(), 4);
        assertEq(ALICE.balance, 50000 * UNIT - FEE2);
        assertEq(BOB.balance, 60000 * UNIT - FEE2);
        assertEq(RELAYER.balance, 2 * FEE2);
        assertEq(address(pool).balance, 0);
        assertEq(pool.tokenLiability(), 0);
        assertEq(total, 110000 * UNIT);
        console2.log("submitBatch gas, 2 deposits (execution)", g1);
        console2.log("submitBatch gas, 2 withdrawals (execution)", g2);
        console2.log("record chain gas, 2 records (hasher call)", hg);
        console2.log("proof bytes batch1/batch2", b1.proof.length, b2.proof.length);
    }

    function test_solo_batch_of_one() public {
        depositAll("pool1");
        submit(batch("pool1", 1));
        uint256 g = submit(batch("pool1", 2));
        assertEq(address(0xca7).balance, 70000 * UNIT);
        console2.log("solo withdraw submitBatch gas", g);
    }

    function test_double_spend_rejected_by_nullifier() public {
        depositAll("pool2");
        submit(batch("pool2", 1));
        submit(batch("pool2", 2));
        B memory b3 = batch("pool2", 3);
        uint256 nf = uint256(uint128(bytes16(this.slice(b3.recs, 5, 21))));
        assertTrue(pool.nullifierUsed(nf));
        vm.deal(POOL, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.NullifierSpent.selector, nf));
        pool.submitBatch(b3.proof, b3.root, b3.recs, b3.wds);
    }

    function slice(bytes calldata b, uint256 s, uint256 e) external pure returns (bytes memory) {
        return b[s:e];
    }

    function test_replayed_batch_rejected() public {
        depositAll("pool2");
        B memory b1 = batch("pool2", 1);
        submit(b1);
        vm.expectRevert();
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
    }

    function test_deposit_queue_must_match() public {
        // only the first deposit queued: the batch's second deposit record has no queue entry
        string[] memory lines = vm.split(vm.readFile(string.concat(FX, "pool2/deposits.txt")), "\n");
        string[] memory p = vm.split(lines[0], ",");
        uint256[8] memory cm;
        for (uint256 i = 0; i < 8; i++) {
            cm[i] = vm.parseUint(p[i]);
        }
        pool.deposit{value: vm.parseUint(p[8]) * UNIT + pool.depositBond()}(cm);
        B memory b1 = batch("pool2", 1);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.DepositMismatch.selector, 1));
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        // wrong amount for the same commitment
        pool.deposit{value: 1 gwei + pool.depositBond()}(cm);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.DepositMismatch.selector, 1));
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
    }

    function test_withdraw_binding_recipient_relayer_fee() public {
        depositAll("pool2");
        submit(batch("pool2", 1));
        B memory b2 = batch("pool2", 2);
        bytes memory w = bytes.concat(b2.wds);
        w[19] = 0x01; // recipient changed
        vm.expectRevert();
        pool.submitBatch(b2.proof, b2.root, b2.recs, w);
        w = bytes.concat(b2.wds);
        w[55] = bytes1(uint8(w[55]) ^ 1); // fee changed
        vm.expectRevert();
        pool.submitBatch(b2.proof, b2.root, b2.recs, w);
        vm.expectRevert(PoolRecordHasher.BadWithdrawData.selector);
        pool.submitBatch(b2.proof, b2.root, b2.recs, bytes.concat(b2.wds, hex"00"));
        submit(b2);
    }

    function test_shape_checks() public {
        depositAll("pool2");
        B memory b1 = batch("pool2", 1);
        bytes memory p = bytes.concat(b1.proof);
        p[0] = 0x0a;
        vm.expectRevert(ShadePoolV2.BadProofSize.selector);
        pool.submitBatch(p, b1.root, b1.recs, b1.wds);
        vm.expectRevert(ShadePoolV2.BadBatch.selector);
        pool.submitBatch(b1.proof, b1.root, bytes.concat(b1.recs, hex"00"), b1.wds);
        vm.expectRevert(ShadePoolV2.BadProofSize.selector);
        pool.submitBatch(new bytes(120_001), b1.root, b1.recs, b1.wds);
        uint256[8] memory badRoot;
        for (uint256 i = 0; i < 8; i++) {
            badRoot[i] = b1.root[i];
        }
        badRoot[2] = 2130706433;
        vm.expectRevert(ShadePoolV2.BadBatch.selector);
        pool.submitBatch(b1.proof, badRoot, b1.recs, b1.wds);
        badRoot[2] = (b1.root[2] + 1) % 2130706433;
        vm.expectRevert();
        pool.submitBatch(b1.proof, badRoot, b1.recs, b1.wds);
        submit(b1);
    }

    function test_deposit_value_checks() public {
        uint256 bond = pool.depositBond();
        uint256[8] memory cm;
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        pool.deposit{value: 0}(cm);
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        pool.deposit{value: 1 gwei + 1}(cm);
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        pool.deposit{value: (1 << 28) * UNIT + bond}(cm);
        cm[7] = 2130706433;
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        pool.deposit{value: bond + 1 gwei}(cm);
        vm.expectRevert(ShadePoolV2.WrongAsset.selector);
        pool.depositToken(cm, UNIT);
        vm.expectRevert(ShadePoolV2.WrongAsset.selector);
        pool.claimEth();
    }

    function test_verifier_slot_timelock_only() public {
        vm.expectRevert(Governed.NotGoverned.selector);
        pool.setVerifier(address(1));
        vm.prank(address(0xdead));
        vm.expectRevert(Governed.NotGoverned.selector);
        pool.setVerifier(address(1));
        vm.prank(TIMELOCK);
        pool.setVerifier(address(1));
        assertEq(address(pool.verifier()), address(1));
        vm.prank(TIMELOCK);
        vm.expectRevert(Governed.ZeroAddress.selector);
        pool.setVerifier(address(0));
        // the swapped slot is what batches use: a non-verifier makes batches fail
        depositAll("pool2");
        B memory b1 = batch("pool2", 1);
        vm.expectRevert();
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        vm.prank(TIMELOCK);
        pool.setVerifier(address(verifier));
        submit(b1);
    }

    function test_caps() public {
        vm.expectRevert(Governed.NotGoverned.selector);
        pool.setCaps(1, 0, 0, 0);
        vm.startPrank(TIMELOCK);
        vm.expectRevert(ShadePoolV2.BadCaps.selector);
        pool.setCaps(0, 0, 0, 0);
        vm.expectRevert(ShadePoolV2.BadCaps.selector);
        pool.setCaps(64, 0, 0, 0);
        vm.expectRevert(ShadePoolV2.BadCaps.selector);
        pool.setCaps(3, 0, 0, 0);
        pool.setCaps(1, 0, 60000 * UNIT, pool.MIN_EXIT_BOND());
        vm.stopPrank();
        // TVL cap. The bond is read first so expectRevert applies to deposit, not to the getter.
        uint256 bond = pool.depositBond();
        uint256[8] memory cm;
        pool.deposit{value: 60000 * UNIT + bond}(cm);
        vm.expectRevert(ShadePoolV2.OverCap.selector);
        pool.deposit{value: 1 gwei + bond}(cm);
        // batch-size cap
        B memory b1 = batch("pool2", 1);
        vm.expectRevert(ShadePoolV2.BadBatch.selector);
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
    }

    function test_epoch_withdraw_cap() public {
        uint256 bond = pool.MIN_EXIT_BOND();
        vm.prank(TIMELOCK);
        pool.setCaps(32, 100000 * UNIT, 0, bond);
        depositAll("pool2");
        submit(batch("pool2", 1));
        B memory b2 = batch("pool2", 2);
        vm.expectRevert(ShadePoolV2.OverCap.selector);
        pool.submitBatch(b2.proof, b2.root, b2.recs, b2.wds);
        vm.prank(TIMELOCK);
        pool.setCaps(32, 110000 * UNIT, 0, bond);
        submit(b2);
    }

    function test_failed_payout_becomes_claimable() public {
        depositAll("pool2");
        submit(batch("pool2", 1));
        vm.etch(ALICE, hex"60006000fd"); // reverts on receive
        submit(batch("pool2", 2));
        assertEq(pool.owed(ALICE), 50000 * UNIT - FEE2);
        assertEq(ALICE.balance, 0);
        vm.etch(ALICE, "");
        vm.prank(ALICE);
        pool.claim();
        assertEq(ALICE.balance, 50000 * UNIT - FEE2);
        vm.prank(ALICE);
        vm.expectRevert(ShadePoolV2.NothingOwed.selector);
        pool.claim();
    }

    function test_forced_inclusion_escape_hatch() public {
        vm.prank(TIMELOCK);
        pool.setCaps(32, 0, 0, 0.001 ether);
        depositAll("pool2");
        vm.deal(address(0xf00), 1 ether);
        vm.prank(address(0xf00));
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        pool.requestExit(123);
        // a request nobody can satisfy blocks other batches only during its solo window, then expires
        vm.prank(address(0xf00));
        pool.requestExit{value: 0.001 ether}(123);
        // a second request during the inclusion window cannot schedule the next solo window
        vm.prank(address(0xf00));
        vm.expectRevert(ShadePoolV2.ExitPending.selector);
        pool.requestExit{value: 0.001 ether}(123);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(address(0xf00));
        vm.expectRevert(ShadePoolV2.ExitPending.selector);
        pool.requestExit{value: 0.001 ether}((uint256(2130706433) - 1) << 96);
        B memory b1 = batch("pool2", 1);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.ExitNotIncluded.selector, 123));
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        vm.warp(block.timestamp + 1 hours);
        submit(b1);
        assertEq(pool.exitHead(), 1);
        // the unfulfilled window starts EXIT_REQUEST_COOLDOWN. submitBatch is not inside that gate:
        // b1 landed above. A new requestExit does not.
        B memory b2 = batch("pool2", 2);
        uint256 nf = uint256(uint128(bytes16(this.slice(b2.recs, 5, 21))));
        vm.prank(address(0xf00));
        vm.expectRevert(ShadePoolV2.ExitCooldown.selector);
        pool.requestExit{value: 0.001 ether}(nf);
        vm.warp(pool.nextExitAt());
        // a real request: the withdraw batch includes the nullifier, the bond posted at request time is refunded
        vm.prank(address(0xf00));
        pool.requestExit{value: 0.001 ether}(nf);
        vm.prank(TIMELOCK);
        pool.setCaps(32, 0, 0, 0.002 ether);
        uint256 before = address(0xf00).balance;
        vm.warp(block.timestamp + 1 hours + 1);
        submit(b2);
        assertEq(address(0xf00).balance, before + 0.001 ether);
        assertEq(pool.exitHead(), 2);
        assertEq(pool.nextExitAt(), 0);
        // the expired bogus request's bond stays in the pool; the raised cap did not overpay the refund
        assertEq(address(pool).balance, 0.001 ether);
    }

    function _junk() internal pure returns (uint256[8] memory cm) {
        cm[0] = 12345;
    }

    function test_owner_cancel_unblocks_later_deposits() public {
        address att = address(0xbad);
        uint256 bond = pool.depositBond();
        vm.deal(att, 1 ether);
        vm.prank(att);
        pool.deposit{value: 1 gwei + bond}(_junk());
        uint256 mid = att.balance;
        depositAll("pool2");
        B memory b1 = batch("pool2", 1);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.DepositMismatch.selector, 0));
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        vm.expectRevert(ShadePoolV2.NotDepositOwner.selector);
        pool.cancelDeposit(0);
        vm.prank(att);
        pool.cancelDeposit(0);
        assertEq(att.balance, mid + 1 gwei + bond);
        assertEq(pool.pendingDeposits(), 2);
        vm.prank(att);
        vm.expectRevert(ShadePoolV2.DepositClosed.selector);
        pool.cancelDeposit(0);
        submit(b1);
        assertEq(pool.leafCount(), 2);
        assertEq(pool.pendingDeposits(), 0);
        vm.expectRevert(ShadePoolV2.DepositClosed.selector);
        pool.cancelDeposit(1);
        submit(batch("pool2", 2));
        assertEq(ALICE.balance, 50000 * UNIT - FEE2);
        assertEq(BOB.balance, 60000 * UNIT - FEE2);
        assertEq(RELAYER.balance, 2 * FEE2);
        assertEq(address(pool).balance, 0);
    }

    function test_expired_poison_is_refunded_and_honest_deposits_insert() public {
        address att = address(0xbad);
        uint256 bond = pool.depositBond();
        vm.deal(att, 1 ether);
        vm.prank(att);
        pool.deposit{value: 1 gwei + bond}(_junk());
        uint256 mid = att.balance;
        depositAll("pool2");
        B memory b1 = batch("pool2", 1);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.DepositMismatch.selector, 0));
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        vm.warp(block.timestamp + pool.DEPOSIT_TTL());
        // the same proof still opens the honest notes; only the junk head's note is refunded
        submit(b1);
        assertEq(att.balance, mid + 1 gwei);
        assertEq(pool.leafCount(), 2);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(address(pool).balance, 110000 * UNIT + bond);
        submit(batch("pool2", 2));
        assertEq(ALICE.balance, 50000 * UNIT - FEE2);
        assertEq(BOB.balance, 60000 * UNIT - FEE2);
        assertEq(RELAYER.balance, 2 * FEE2);
        assertEq(address(pool).balance, bond);
    }

    function test_old_matching_deposit_still_inserts() public {
        depositAll("pool2");
        vm.warp(block.timestamp + pool.DEPOSIT_TTL() + 1 days);
        submit(batch("pool2", 1));
        assertEq(pool.leafCount(), 2);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(address(pool).balance, 110000 * UNIT);
    }

    function test_clear_expired_refunds_prefix_and_stops_at_fresh() public {
        address att = address(0xbad);
        address hon = address(0x600d);
        uint256 bond = pool.depositBond();
        vm.deal(att, 1 ether);
        vm.deal(hon, 1 ether);
        vm.prank(att);
        pool.deposit{value: 2 gwei + bond}(_junk());
        pool.clearExpiredDeposits(10);
        assertEq(att.balance, 1 ether - 2 gwei - bond);
        assertEq(pool.pendingDeposits(), 1);
        vm.warp(block.timestamp + pool.DEPOSIT_TTL());
        uint256[8] memory cm;
        cm[0] = 7;
        vm.prank(hon);
        pool.deposit{value: 3 gwei + bond}(cm);
        pool.clearExpiredDeposits(10);
        assertEq(att.balance, 1 ether - bond);
        assertEq(hon.balance, 1 ether - 3 gwei - bond);
        assertEq(pool.pendingDeposits(), 1);
        pool.clearExpiredDeposits(10);
        assertEq(hon.balance, 1 ether - 3 gwei - bond);
        assertEq(address(pool).balance, 3 gwei + 2 * bond);
    }

    function test_cancel_to_reverting_owner_stays_claimable() public {
        address att = address(0xbad);
        uint256 bond = pool.depositBond();
        vm.deal(att, 1 ether);
        vm.etch(att, hex"60006000fd");
        vm.prank(att);
        pool.deposit{value: 1 gwei + bond}(_junk());
        vm.prank(att);
        pool.cancelDeposit(0);
        assertEq(pool.owed(att), 1 gwei + bond);
        assertEq(address(pool).balance, 1 gwei + bond);
        vm.etch(att, "");
        vm.prank(att);
        pool.claim();
        assertEq(att.balance, 1 ether);
        assertEq(pool.owed(att), 0);
        assertEq(address(pool).balance, 0);
    }

    function test_deposit_queue_cap() public {
        uint256 bond = pool.depositBond();
        uint256[8] memory cm;
        cm[0] = 1;
        for (uint256 i = 0; i < pool.MAX_PENDING_DEPOSITS(); i++) {
            cm[1] = i;
            pool.deposit{value: 1 gwei + bond}(cm);
        }
        vm.expectRevert(ShadePoolV2.QueueFull.selector);
        pool.deposit{value: 1 gwei + bond}(cm);
        assertEq(pool.pendingDeposits(), pool.MAX_PENDING_DEPOSITS());
    }

    function test_exit_bond_floor_and_impossible_nullifiers() public {
        assertEq(pool.exitBond(), pool.MIN_EXIT_BOND());
        uint256 bond = pool.MIN_EXIT_BOND();
        uint256 p = 2130706433;
        vm.expectRevert(ShadePoolV2.BadNullifier.selector);
        pool.requestExit{value: bond}(type(uint256).max);
        vm.expectRevert(ShadePoolV2.BadNullifier.selector);
        pool.requestExit{value: bond}(1 << 128);
        vm.expectRevert(ShadePoolV2.BadNullifier.selector);
        pool.requestExit{value: bond}(p);
        vm.expectRevert(ShadePoolV2.BadNullifier.selector);
        pool.requestExit{value: bond}(p << 96);
        // P-1 is a canonical limb, so the request is accepted. It can still delay a later batch.
        pool.requestExit{value: bond}((p - 1) << 96);
        assertEq(pool.exitHead(), 0);
        vm.startPrank(TIMELOCK);
        vm.expectRevert(ShadePoolV2.BadCaps.selector);
        pool.setCaps(32, 0, 0, 0);
        vm.expectRevert(ShadePoolV2.BadCaps.selector);
        pool.setCaps(32, 0, 0, bond - 1);
        pool.setCaps(32, 0, 0, bond);
        vm.stopPrank();
        assertEq(pool.exitBond(), bond);
    }

    function test_hasher_pins_permutation_code() public {
        vm.expectRevert(PoolRecordHasher.BadPermutation.selector);
        new PoolRecordHasher(address(verifier));
    }

    function test_record_chain_matches_circuit() public view {
        B memory b2 = batch("pool2", 2);
        string[] memory pv = vm.split(vm.readFile(string.concat(FX, "pool2/batch2.pv")), ",");
        uint256[8] memory c = hasher.recordChain(b2.recs, b2.wds, POOL);
        for (uint256 i = 0; i < 8; i++) {
            assertEq(c[i], vm.parseUint(pv[17 + i]));
        }
    }

    /// Dust cannot take a slot. Cancel returns the note and the bond but does not let the same address
    /// refill before the original TTL. An expired junk deposit keeps the bond, so the refunded note cannot
    /// buy the next wave.
    function test_junk_deposit_cannot_refresh_the_queue() public {
        uint256 bond = pool.depositBond();
        assertEq(bond, pool.MIN_DEPOSIT_BOND());
        address att = address(0xbad);
        address hon = address(0x600d);
        vm.deal(att, 1 ether);
        vm.deal(hon, 1 ether);
        uint256[8] memory cm;
        cm[0] = 1;
        vm.prank(att);
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        pool.deposit{value: 1 gwei}(cm);
        vm.prank(att);
        pool.deposit{value: 1 gwei + bond}(cm);
        vm.prank(att);
        pool.cancelDeposit(0);
        assertEq(att.balance, 1 ether);
        vm.prank(att);
        vm.expectRevert(ShadePoolV2.DepositCooldown.selector);
        pool.deposit{value: 1 gwei + bond}(cm);
        vm.prank(hon);
        pool.deposit{value: 1 gwei + bond}(cm);
        assertEq(pool.pendingDeposits(), 1);
        vm.prank(hon);
        pool.cancelDeposit(1);
        assertEq(hon.balance, 1 ether);
        assertEq(address(pool).balance, 0);
        vm.warp(pool.depositNotBefore(att));
        uint256 before = att.balance;
        vm.prank(att);
        pool.deposit{value: 1 gwei + bond}(cm);
        vm.warp(block.timestamp + pool.DEPOSIT_TTL());
        pool.clearExpiredDeposits(1);
        assertEq(att.balance, before - bond);
        assertEq(address(pool).balance, bond);
        assertEq(pool.pendingDeposits(), 0);
        vm.prank(att);
        vm.expectRevert(ShadePoolV2.DepositCooldown.selector);
        pool.deposit{value: 1 gwei + bond}(cm);
        vm.prank(TIMELOCK);
        vm.expectRevert(ShadePoolV2.BadCaps.selector);
        pool.setDepositBond(bond - 1);
        vm.expectRevert(Governed.NotGoverned.selector);
        pool.setDepositBond(bond * 2);
        vm.prank(TIMELOCK);
        pool.setDepositBond(bond * 2);
        assertEq(pool.depositBond(), bond * 2);
    }

    receive() external payable {}
}
