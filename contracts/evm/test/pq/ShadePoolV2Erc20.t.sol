// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {PoolStarkVerifier} from "../../src/pq/pool/PoolStarkVerifier.sol";
import {PoolRecordHasher} from "../../src/pq/pool/PoolRecordHasher.sol";
import {ShadePoolV2} from "../../src/pq/pool/ShadePoolV2.sol";
import {Governed} from "../../src/shadr/Governed.sol";
import {DataContract} from "./PoolStarkVerifier.t.sol";

/// @notice Configurable ERC-20 for the pool tests. Testnet only, unaudited.
/// retMode: 0 true bool, 1 false bool, 2 empty return, 3 one-byte return, 4 true plus a trailing word.
contract ConfigurableErc20 {
    string public name;
    string public symbol;
    uint8 public immutable decimals;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    uint8 public retMode;
    bool public moveOnFalse = true;
    uint256 public burnFee;
    bool public blockRecipient;
    address public blocked;

    address public reenterPool;
    bytes public reenterData;
    uint256 public reenterValue;
    bool public swallow = true;
    bool public reenterOk;
    bytes public reenterRet;
    bool private busy;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) {
        name = name_;
        symbol = symbol_;
        decimals = decimals_;
    }

    function configure(uint8 retMode_, bool moveOnFalse_, uint256 burnFee_, bool blockRecipient_, address blocked_)
        external
    {
        retMode = retMode_;
        moveOnFalse = moveOnFalse_;
        burnFee = burnFee_;
        blockRecipient = blockRecipient_;
        blocked = blocked_;
    }

    function setReenter(address pool, bytes calldata data, uint256 value) external {
        reenterPool = pool;
        reenterData = data;
        reenterValue = value;
        swallow = true;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function slash(address from, uint256 amount) external {
        balanceOf[from] -= amount;
        totalSupply -= amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return _finish();
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "allow");
            allowance[from][msg.sender] = allowed - amount;
        }
        _move(from, to, amount);
        return _finish();
    }

    function _move(address from, address to, uint256 amount) internal {
        if (blockRecipient && to == blocked) revert("blocked");
        if (reenterData.length != 0 && !busy) {
            busy = true;
            (bool ok, bytes memory ret) = reenterPool.call{value: reenterValue}(reenterData);
            reenterOk = ok;
            reenterRet = ret;
            if (!swallow && !ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
            busy = false;
        }
        if (retMode == 1 && !moveOnFalse) return;
        balanceOf[from] -= amount;
        uint256 fee = burnFee;
        if (fee > 0 && fee < amount) balanceOf[to] += amount - fee;
        else balanceOf[to] += amount;
    }

    function _finish() internal view returns (bool) {
        if (retMode == 2) {
            assembly {
                return(0, 0)
            }
        }
        if (retMode == 3) {
            assembly {
                mstore(0x00, 1)
                return(0x00, 1)
            }
        }
        if (retMode == 4) {
            assembly {
                mstore(0x00, 1)
                mstore(0x20, 0xabc)
                return(0x00, 64)
            }
        }
        return retMode != 1;
    }
}

/// @notice Real pool-v2 proofs against an ERC-20 pool deployed at the fixture address.
/// Testnet only, unaudited.
contract ShadePoolV2Erc20Test is Test {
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
    ConfigurableErc20 token;
    uint256 emptyRoot;

    struct B {
        bytes proof;
        uint256[8] root;
        bytes recs;
        bytes wds;
    }

    function setUp() public {
        address prog = DataContract.deploy(hexFile(string.concat(FX, "program.hex")));
        address tab = DataContract.deploy(hexFile(string.concat(FX, "tables.hex")));
        verifier = new PoolStarkVerifier(prog, tab);
        address p2 = DataContract.deploy(hexFile(string.concat(FX, "p2code.hex")));
        hasher = new PoolRecordHasher(p2);
        emptyRoot = vm.parseUint(vm.readFile(string.concat(FX, "pool2/empty_root.txt")));
        token = new ConfigurableErc20("USD Coin", "USDC", 6);
        deployCodeTo(
            "ShadePoolV2.sol:ShadePoolV2", abi.encode(TIMELOCK, address(hasher), UNIT, emptyRoot, address(token)), POOL
        );
        pool = ShadePoolV2(payable(POOL));
        pool.setVerifier(address(verifier));
        pool.lockInit();
    }

    function hexFile(string memory p) internal view returns (bytes memory) {
        string memory s = vm.readFile(p);
        if (bytes(s).length == 0) return "";
        return vm.parseBytes(string.concat("0x", s));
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
        uint256 n;
        for (uint256 l = 0; l < lines.length; l++) {
            if (bytes(lines[l]).length != 0) n++;
        }
        uint256[] memory values = new uint256[](n);
        uint256[8][] memory cms = new uint256[8][](n);
        uint256 k;
        for (uint256 l = 0; l < lines.length; l++) {
            if (bytes(lines[l]).length == 0) continue;
            string[] memory p = vm.split(lines[l], ",");
            for (uint256 i = 0; i < 8; i++) {
                cms[k][i] = vm.parseUint(p[i]);
            }
            values[k] = vm.parseUint(p[8]) * UNIT;
            total += values[k];
            k++;
        }
        token.mint(address(this), total);
        token.approve(POOL, total);
        for (uint256 i = 0; i < n; i++) {
            pool.depositToken{value: pool.depositBond()}(cms[i], values[i]);
        }
    }

    function mirrorEth(string memory dir, ShadePoolV2 ethPool) internal returns (uint256 total) {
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
            ethPool.deposit{value: v + ethPool.depositBond()}(cm);
        }
    }

    function submit(B memory b) internal {
        pool.submitBatch(b.proof, b.root, b.recs, b.wds);
    }

    function slice(bytes calldata b, uint256 s, uint256 e) external pure returns (bytes memory) {
        return b[s:e];
    }

    function _ethPool() internal returns (ShadePoolV2 ethPool) {
        ethPool = new ShadePoolV2(TIMELOCK, address(hasher), UNIT, emptyRoot, address(0));
        ethPool.setVerifier(address(verifier));
        ethPool.lockInit();
    }

    function test_e2e_usdc_deposit_then_withdraw() public {
        assertEq(pool.asset(), address(token));
        assertEq(token.decimals(), 6);
        uint256 total = depositAll("pool2");
        assertEq(pool.tokenLiability(), total);
        assertEq(token.balanceOf(POOL), total);
        assertEq(address(pool).balance, 2 * pool.depositBond());
        submit(batch("pool2", 1));
        assertEq(pool.leafCount(), 2);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(pool.tokenLiability(), total);
        uint256 g = gasleft();
        submit(batch("pool2", 2));
        g = g - gasleft();
        assertEq(token.balanceOf(ALICE), 50000 * UNIT - FEE2);
        assertEq(token.balanceOf(BOB), 60000 * UNIT - FEE2);
        assertEq(token.balanceOf(RELAYER), 2 * FEE2);
        assertEq(token.balanceOf(POOL), 0);
        assertEq(pool.tokenLiability(), 0);
        assertEq(ALICE.balance, 0);
        assertEq(BOB.balance, 0);
        assertEq(address(pool).balance, 0);
        console2.log("erc20 submitBatch gas, 2 withdrawals (execution)", g);
    }

    function test_withdraw_proof_cannot_pay_a_different_asset() public {
        uint256 total = depositAll("pool2");
        B memory b1 = batch("pool2", 1);
        ShadePoolV2 ethPool = _ethPool();
        vm.deal(address(ethPool), 10 ether);
        uint256 parked = address(ethPool).balance;
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.DepositMismatch.selector, 0));
        ethPool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        assertEq(address(ethPool).balance, parked);
        assertEq(ethPool.leafCount(), 0);

        uint256 mirrored = mirrorEth("pool2", ethPool);
        assertEq(mirrored, total);
        ethPool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        submit(b1);
        assertEq(ethPool.leafCount(), 2);
        assertEq(pool.leafCount(), 2);
        assertEq(address(ethPool).balance, parked + total);

        B memory b2 = batch("pool2", 2);
        submit(b2);
        assertEq(token.balanceOf(ALICE), 50000 * UNIT - FEE2);
        assertEq(ALICE.balance, 0);
        uint256 nf = uint256(uint128(bytes16(this.slice(b2.recs, 5, 21))));
        assertTrue(pool.nullifierUsed(nf));
        vm.expectRevert();
        ethPool.submitBatch(b2.proof, b2.root, b2.recs, b2.wds);
        assertEq(address(ethPool).balance, parked + total);
        assertFalse(ethPool.nullifierUsed(nf));
        assertEq(token.balanceOf(address(ethPool)), 0);
    }

    function test_solo_batch_pays_the_token() public {
        depositAll("pool1");
        // pool1's empty root differs from pool2. The fixture pool was deployed with pool2's empty root.
        // Rebuild is unnecessary: pool1 batches start from pool2's empty root only if the fixture says so.
        // The native tests deploy with pool2's empty root and still run pool1, so the roots match.
        submit(batch("pool1", 1));
        submit(batch("pool1", 2));
        assertEq(token.balanceOf(address(0xca7)), 70000 * UNIT);
        assertEq(address(0xca7).balance, 0);
        assertEq(token.balanceOf(POOL), 0);
        assertEq(pool.tokenLiability(), 0);
    }

    function test_owner_cancel_refunds_token_and_unblocks_batch() public {
        address att = address(0xbad);
        token.mint(att, UNIT);
        uint256 bond = pool.depositBond();
        vm.deal(att, bond);
        vm.startPrank(att);
        token.approve(POOL, UNIT);
        uint256[8] memory junk;
        junk[0] = 12345;
        pool.depositToken{value: bond}(junk, UNIT);
        vm.stopPrank();
        uint256 mid = token.balanceOf(att);
        depositAll("pool2");
        B memory b1 = batch("pool2", 1);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.DepositMismatch.selector, 0));
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        vm.expectRevert(ShadePoolV2.NotDepositOwner.selector);
        pool.cancelDeposit(0);
        vm.prank(att);
        pool.cancelDeposit(0);
        assertEq(token.balanceOf(att), mid + UNIT);
        assertEq(att.balance, bond);
        assertEq(pool.pendingDeposits(), 2);
        submit(b1);
        submit(batch("pool2", 2));
        assertEq(token.balanceOf(ALICE), 50000 * UNIT - FEE2);
        assertEq(token.balanceOf(POOL), 0);
        assertEq(pool.tokenLiability(), 0);
    }

    function test_expired_token_deposit_is_refunded_and_notes_insert() public {
        address att = address(0xbad);
        token.mint(att, UNIT);
        uint256 bond = pool.depositBond();
        vm.deal(att, bond);
        vm.startPrank(att);
        token.approve(POOL, UNIT);
        uint256[8] memory junk;
        junk[0] = 12345;
        pool.depositToken{value: bond}(junk, UNIT);
        vm.stopPrank();
        uint256 mid = token.balanceOf(att);
        uint256 total = depositAll("pool2");
        B memory b1 = batch("pool2", 1);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.DepositMismatch.selector, 0));
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        vm.warp(block.timestamp + pool.DEPOSIT_TTL());
        submit(b1);
        assertEq(token.balanceOf(att), mid + UNIT);
        assertEq(pool.leafCount(), 2);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(token.balanceOf(POOL), total);
        assertEq(pool.tokenLiability(), total);
        submit(batch("pool2", 2));
        assertEq(token.balanceOf(POOL), 0);
        assertEq(address(pool).balance, bond);
    }

    function test_epoch_cap_is_token_base_units() public {
        uint256 bond = pool.MIN_EXIT_BOND();
        vm.prank(TIMELOCK);
        pool.setCaps(32, 100000 * UNIT, 0, bond);
        depositAll("pool2");
        submit(batch("pool2", 1));
        B memory b2 = batch("pool2", 2);
        vm.expectRevert(ShadePoolV2.OverCap.selector);
        pool.submitBatch(b2.proof, b2.root, b2.recs, b2.wds);
        assertEq(token.balanceOf(ALICE), 0);
        vm.prank(TIMELOCK);
        pool.setCaps(32, 110000 * UNIT, 0, bond);
        submit(b2);
        assertEq(token.balanceOf(ALICE), 50000 * UNIT - FEE2);
        assertEq(address(pool).balance, 0);
    }

    function test_tvl_cap_ignores_eth_and_counts_token_balance() public {
        uint256 exitBond = pool.MIN_EXIT_BOND();
        vm.prank(TIMELOCK);
        pool.setCaps(32, 0, 60000 * UNIT, exitBond);
        token.mint(address(this), 60000 * UNIT + UNIT);
        token.approve(POOL, 60000 * UNIT + UNIT);
        uint256[8] memory cm;
        cm[0] = 4;
        uint256 bond = pool.depositBond();
        pool.depositToken{value: bond}(cm, 60000 * UNIT);
        vm.expectRevert(ShadePoolV2.OverCap.selector);
        pool.depositToken{value: bond}(cm, UNIT);
        vm.deal(address(this), 1 ether);
        vm.expectRevert(ShadePoolV2.WrongAsset.selector);
        pool.deposit{value: 1 ether}(cm);
        vm.expectRevert(ShadePoolV2.EthNotAccepted.selector);
        pool.depositToken{value: 1}(cm, UNIT);
        assertEq(address(pool).balance, bond);
        assertEq(token.balanceOf(POOL), 60000 * UNIT);
    }

    function test_failed_token_payout_is_claimable() public {
        depositAll("pool2");
        submit(batch("pool2", 1));
        token.configure(0, true, 0, true, ALICE);
        submit(batch("pool2", 2));
        uint256 owedAlice = 50000 * UNIT - FEE2;
        assertEq(pool.owed(ALICE), owedAlice);
        assertEq(pool.owedEth(ALICE), 0);
        assertEq(token.balanceOf(ALICE), 0);
        assertEq(token.balanceOf(BOB), 60000 * UNIT - FEE2);
        assertEq(token.balanceOf(POOL), owedAlice);
        assertEq(pool.tokenLiability(), owedAlice);
        token.configure(0, true, 0, false, ALICE);
        vm.prank(ALICE);
        pool.claim();
        assertEq(token.balanceOf(ALICE), owedAlice);
        assertEq(pool.owed(ALICE), 0);
        assertEq(pool.tokenLiability(), 0);
        vm.prank(ALICE);
        vm.expectRevert(ShadePoolV2.NothingOwed.selector);
        pool.claim();
    }

    function test_fee_on_transfer_withdraw_reverts_the_batch() public {
        depositAll("pool2");
        submit(batch("pool2", 1));
        token.configure(0, true, 1, false, address(0));
        B memory b2 = batch("pool2", 2);
        vm.expectRevert(ShadePoolV2.FeeOnTransfer.selector);
        pool.submitBatch(b2.proof, b2.root, b2.recs, b2.wds);
        assertEq(pool.leafCount(), 2);
        assertEq(token.balanceOf(POOL), 110000 * UNIT);
        assertEq(pool.tokenLiability(), 110000 * UNIT);
        assertFalse(pool.nullifierUsed(uint256(uint128(bytes16(this.slice(b2.recs, 5, 21))))));
        token.configure(0, true, 0, false, address(0));
        submit(b2);
        assertEq(token.balanceOf(POOL), 0);
    }

    function test_solo_escape_hatch_bond_stays_eth() public {
        vm.prank(TIMELOCK);
        pool.setCaps(32, 0, 0, 0.001 ether);
        depositAll("pool2");
        address requester = address(0xf00);
        vm.deal(requester, 1 ether);
        vm.prank(requester);
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        pool.requestExit(123);
        vm.prank(requester);
        pool.requestExit{value: 0.001 ether}(123);
        vm.prank(requester);
        vm.expectRevert(ShadePoolV2.ExitPending.selector);
        pool.requestExit{value: 0.001 ether}(123);
        vm.warp(block.timestamp + 1 hours + 1);
        B memory b1 = batch("pool2", 1);
        vm.expectRevert(abi.encodeWithSelector(ShadePoolV2.ExitNotIncluded.selector, 123));
        pool.submitBatch(b1.proof, b1.root, b1.recs, b1.wds);
        vm.warp(block.timestamp + 1 hours);
        submit(b1);
        B memory b2 = batch("pool2", 2);
        uint256 nf = uint256(uint128(bytes16(this.slice(b2.recs, 5, 21))));
        vm.prank(requester);
        vm.expectRevert(ShadePoolV2.ExitCooldown.selector);
        pool.requestExit{value: 0.001 ether}(nf);
        vm.warp(pool.nextExitAt());
        vm.prank(requester);
        pool.requestExit{value: 0.001 ether}(nf);
        vm.etch(requester, hex"60006000fd");
        vm.warp(block.timestamp + 1 hours + 1);
        submit(b2);
        assertEq(pool.owedEth(requester), 0.001 ether);
        assertEq(pool.owed(requester), 0);
        assertEq(token.balanceOf(ALICE), 50000 * UNIT - FEE2);
        assertEq(address(pool).balance, 0.002 ether);
        vm.etch(requester, "");
        vm.prank(requester);
        pool.claimEth();
        assertEq(requester.balance, 1 ether - 0.001 ether);
        assertEq(pool.owedEth(requester), 0);
        // The first request expired inside its solo window and the bond stayed.
        assertEq(address(pool).balance, 0.001 ether);
        vm.prank(requester);
        vm.expectRevert(ShadePoolV2.NothingOwed.selector);
        pool.claim();
    }

    receive() external payable {}
}

/// @notice Deposits, refunds, caps and adversarial tokens. No STARK proof. Testnet only, unaudited.
contract ShadePoolV2Erc20AttackTest is Test {
    address constant TIMELOCK = address(0x7111);
    uint256 constant USDC_UNIT = 10_000; // 0.01 USDC at 6 decimals
    uint256 constant SHADR_UNIT = 1e15; // 0.001 SHADR at 18 decimals

    uint256 private nextLeaf = 1;

    function _cm() internal returns (uint256[8] memory cm) {
        cm[0] = nextLeaf++;
    }

    function _pool(address asset, uint256 unit) internal returns (ShadePoolV2 pool) {
        pool = new ShadePoolV2(TIMELOCK, address(1), unit, 0, asset);
        pool.lockInit();
    }

    function _fund(ShadePoolV2 pool, ConfigurableErc20 token, address who, uint256 base) internal {
        token.mint(who, base);
        uint256 bond = pool.depositBond();
        if (who.balance < bond) vm.deal(who, bond);
        vm.startPrank(who);
        token.approve(address(pool), type(uint256).max);
        uint256 before = pool.pendingDeposits();
        pool.depositToken{value: bond}(_cm(), base);
        vm.stopPrank();
        assertEq(pool.pendingDeposits(), before + 1);
    }

    function test_constructor_rejects_eoa_token_and_overflowing_unit() public {
        vm.expectRevert(ShadePoolV2.WrongAsset.selector);
        new ShadePoolV2(TIMELOCK, address(1), 1, 0, address(0xBEEF));
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        new ShadePoolV2(TIMELOCK, address(1), type(uint256).max / 2, 0, address(0));
        vm.expectRevert(Governed.ZeroAddress.selector);
        new ShadePoolV2(TIMELOCK, address(1), 0, 0, address(0));
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        ShadePoolV2 pool = new ShadePoolV2(TIMELOCK, address(1), USDC_UNIT, 0, address(token));
        assertEq(pool.asset(), address(token));
    }

    function test_fee_on_transfer_deposit_is_rejected() public {
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        token.configure(0, true, 1, false, address(0));
        ShadePoolV2 pool = _pool(address(token), USDC_UNIT);
        token.mint(address(this), 100 * USDC_UNIT);
        token.approve(address(pool), type(uint256).max);
        uint256 before = token.balanceOf(address(this));
        uint256 bond = pool.depositBond();
        vm.expectRevert(ShadePoolV2.FeeOnTransfer.selector);
        pool.depositToken{value: bond}(_cm(), 100 * USDC_UNIT);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(pool.tokenLiability(), 0);
        assertEq(token.balanceOf(address(pool)), 0);
        assertEq(token.balanceOf(address(this)), before);
    }

    function test_missing_and_trailing_return_data_round_trip() public {
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        ShadePoolV2 pool = _pool(address(token), USDC_UNIT);
        token.configure(2, true, 0, false, address(0));
        uint256 amount = 25 * USDC_UNIT;
        uint256 bond = pool.depositBond();
        token.mint(address(this), amount);
        token.approve(address(pool), amount);
        pool.depositToken{value: bond}(_cm(), amount);
        assertEq(pool.tokenLiability(), amount);
        pool.cancelDeposit(0);
        assertEq(token.balanceOf(address(this)), amount);
        assertEq(pool.tokenLiability(), 0);

        token.configure(4, true, 0, false, address(0));
        token.mint(address(this), amount);
        token.approve(address(pool), amount);
        vm.warp(pool.depositNotBefore(address(this)));
        pool.depositToken{value: bond}(_cm(), amount);
        pool.cancelDeposit(1);
        assertEq(token.balanceOf(address(this)), amount * 2);
        assertEq(pool.pendingDeposits(), 0);
    }

    function test_short_return_and_false_return_do_not_queue() public {
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        ShadePoolV2 pool = _pool(address(token), USDC_UNIT);
        token.mint(address(this), 2 * USDC_UNIT);
        token.approve(address(pool), type(uint256).max);
        uint256 bond = pool.depositBond();
        token.configure(3, true, 0, false, address(0));
        vm.expectRevert(ShadePoolV2.TransferFailed.selector);
        pool.depositToken{value: bond}(_cm(), USDC_UNIT);
        token.configure(1, false, 0, false, address(0));
        vm.expectRevert(ShadePoolV2.TransferFailed.selector);
        pool.depositToken{value: bond}(_cm(), USDC_UNIT);
        token.configure(1, true, 0, false, address(0));
        vm.expectRevert(ShadePoolV2.TransferFailed.selector);
        pool.depositToken{value: bond}(_cm(), USDC_UNIT);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(token.balanceOf(address(pool)), 0);
        assertEq(token.balanceOf(address(this)), 2 * USDC_UNIT);
    }

    function test_false_return_on_refund_credits_owed_only_if_tokens_stay() public {
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        ShadePoolV2 pool = _pool(address(token), USDC_UNIT);
        uint256 amount = 40 * USDC_UNIT;
        _fund(pool, token, address(this), amount);
        token.configure(1, true, 0, false, address(0));
        vm.expectRevert(ShadePoolV2.FeeOnTransfer.selector);
        pool.cancelDeposit(0);
        assertEq(pool.pendingDeposits(), 1);
        assertEq(pool.owed(address(this)), 0);
        assertEq(token.balanceOf(address(pool)), amount);

        token.configure(1, false, 0, false, address(0));
        pool.cancelDeposit(0);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(pool.owed(address(this)), amount);
        assertEq(pool.tokenLiability(), amount);
        assertEq(token.balanceOf(address(pool)), amount);
        assertEq(token.balanceOf(address(this)), 0);
        token.configure(0, true, 0, false, address(0));
        pool.claim();
        assertEq(token.balanceOf(address(this)), amount);
        assertEq(pool.tokenLiability(), 0);
        assertEq(pool.owed(address(this)), 0);
    }

    function test_reverting_recipient_refund_is_claimable_token() public {
        ConfigurableErc20 token = new ConfigurableErc20("Shader", "SHADR", 18);
        ShadePoolV2 pool = _pool(address(token), SHADR_UNIT);
        uint256 amount = 7 * SHADR_UNIT;
        _fund(pool, token, address(this), amount);
        token.configure(0, true, 0, true, address(this));
        pool.cancelDeposit(0);
        assertEq(pool.owed(address(this)), amount);
        assertEq(pool.owedEth(address(this)), 0);
        assertEq(address(pool).balance, 0);
        token.configure(0, true, 0, false, address(this));
        pool.claim();
        assertEq(token.balanceOf(address(this)), amount);
        assertEq(token.decimals(), 18);
    }

    function test_reentrancy_cannot_open_a_second_deposit_or_exit() public {
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        ShadePoolV2 pool = _pool(address(token), USDC_UNIT);
        uint256 amount = 5 * USDC_UNIT;
        token.mint(address(this), amount);
        token.approve(address(pool), type(uint256).max);
        uint256[8] memory again;
        again[0] = 99;
        token.setReenter(address(pool), abi.encodeCall(ShadePoolV2.depositToken, (again, amount)), 0);
        pool.depositToken{value: pool.depositBond()}(_cm(), amount);
        assertFalse(token.reenterOk());
        assertEq(bytes4(token.reenterRet()), ShadePoolV2.Reentrancy.selector);
        assertEq(pool.pendingDeposits(), 1);
        assertEq(token.balanceOf(address(pool)), amount);
        assertEq(pool.tokenLiability(), amount);

        ShadePoolV2 pool2 = _pool(address(token), USDC_UNIT);
        vm.deal(address(token), 1 ether);
        token.setReenter(
            address(pool2),
            abi.encodeCall(ShadePoolV2.requestExit, ((uint256(2130706433) - 1) << 96)),
            pool2.MIN_EXIT_BOND()
        );
        token.mint(address(this), amount);
        token.approve(address(pool2), type(uint256).max);
        pool2.depositToken{value: pool2.depositBond()}(_cm(), amount);
        assertFalse(token.reenterOk());
        assertEq(bytes4(token.reenterRet()), ShadePoolV2.Reentrancy.selector);
        assertEq(pool2.pendingDeposits(), 1);
        assertEq(address(pool2).balance, pool2.depositBond());
    }

    function test_usdc_and_shadr_caps_do_not_cross() public {
        ConfigurableErc20 usdc = new ConfigurableErc20("USD Coin", "USDC", 6);
        ConfigurableErc20 shadr = new ConfigurableErc20("Shader", "SHADR", 18);
        ShadePoolV2 usdcPool = _pool(address(usdc), USDC_UNIT);
        ShadePoolV2 shadrPool = _pool(address(shadr), SHADR_UNIT);
        uint256 usdcBond = usdcPool.MIN_EXIT_BOND();
        vm.prank(TIMELOCK);
        usdcPool.setCaps(32, 500e6, 1_000e6, usdcBond);
        uint256 shadrBond = shadrPool.MIN_EXIT_BOND();
        vm.prank(TIMELOCK);
        shadrPool.setCaps(32, 50_000e18, 1_000_000e18, shadrBond);

        address alice = address(0xa11ce);
        vm.deal(alice, 5 ether);
        uint256 ethBefore = alice.balance;
        _fund(usdcPool, usdc, alice, 1_000e6);
        usdc.mint(alice, USDC_UNIT);
        uint256 again = usdcPool.depositBond();
        vm.startPrank(alice);
        usdc.approve(address(usdcPool), type(uint256).max);
        uint256[8] memory extra;
        extra[0] = 500;
        vm.expectRevert(ShadePoolV2.OverCap.selector);
        usdcPool.depositToken{value: again}(extra, USDC_UNIT);
        vm.stopPrank();

        _fund(shadrPool, shadr, alice, 2_000e18);
        assertEq(usdcPool.tokenLiability(), 1_000e6);
        assertEq(shadrPool.tokenLiability(), 2_000e18);
        assertEq(usdc.balanceOf(address(shadrPool)), 0);
        assertEq(shadr.balanceOf(address(usdcPool)), 0);

        vm.prank(alice);
        usdcPool.cancelDeposit(0);
        // The USDC bond came back. The SHADR deposit is still queued, so its bond is still in that pool.
        assertEq(alice.balance, ethBefore - shadrPool.depositBond());
        assertEq(usdc.balanceOf(alice), 1_000e6 + USDC_UNIT);
        assertEq(shadr.balanceOf(alice), 0);
        assertEq(usdcPool.tokenLiability(), 0);
        assertEq(shadrPool.tokenLiability(), 2_000e18);

        // A SHADR balance cannot fund the USDC pool. The pool pulls only its own token.
        address bob = address(0xb0b);
        shadr.mint(bob, 10e18);
        vm.deal(bob, again);
        vm.startPrank(bob);
        shadr.approve(address(usdcPool), type(uint256).max);
        vm.expectRevert(ShadePoolV2.TransferFailed.selector);
        usdcPool.depositToken{value: again}(extra, USDC_UNIT);
        vm.stopPrank();
        assertEq(shadr.balanceOf(bob), 10e18);
        assertEq(shadr.balanceOf(address(usdcPool)), 0);
        assertEq(usdc.balanceOf(address(usdcPool)), 0);
        assertEq(usdcPool.pendingDeposits(), 0);

        vm.prank(address(0xbad));
        vm.expectRevert(Governed.NotGoverned.selector);
        usdcPool.setCaps(1, 0, 0, usdcBond);
    }

    function test_queue_cap_clear_expired_and_exit_bond_floor() public {
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        ShadePoolV2 pool = _pool(address(token), 1);
        token.mint(address(this), 70);
        token.approve(address(pool), type(uint256).max);
        uint256 bond = pool.depositBond();
        for (uint256 i = 0; i < pool.MAX_PENDING_DEPOSITS(); i++) {
            pool.depositToken{value: bond}(_cm(), 1);
        }
        vm.expectRevert(ShadePoolV2.QueueFull.selector);
        pool.depositToken{value: bond}(_cm(), 1);
        assertEq(pool.pendingDeposits(), 64);
        vm.warp(block.timestamp + pool.DEPOSIT_TTL());
        pool.clearExpiredDeposits(100);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(pool.tokenLiability(), 0);

        vm.warp(pool.depositNotBefore(address(this)));
        pool.depositToken{value: bond}(_cm(), 1);
        vm.warp(block.timestamp + pool.DEPOSIT_TTL());
        uint256 freshBefore = token.balanceOf(address(this));
        pool.depositToken{value: bond}(_cm(), 1);
        uint256 held = token.balanceOf(address(this));
        pool.clearExpiredDeposits(10);
        assertEq(pool.pendingDeposits(), 1);
        assertEq(pool.tokenLiability(), 1);
        assertEq(token.balanceOf(address(pool)), 1);
        assertEq(token.balanceOf(address(this)), held + 1);
        assertEq(held + 1, freshBefore);
        pool.clearExpiredDeposits(10);
        assertEq(pool.pendingDeposits(), 1);
        pool.cancelDeposit(65);
        assertEq(pool.pendingDeposits(), 0);
        assertEq(pool.tokenLiability(), 0);

        uint256 exitBond = pool.MIN_EXIT_BOND();
        uint256 p = 2130706433;
        vm.expectRevert(ShadePoolV2.BadNullifier.selector);
        pool.requestExit{value: exitBond}(1 << 128);
        vm.expectRevert(ShadePoolV2.BadValue.selector);
        pool.requestExit{value: exitBond - 1}((p - 1) << 96);
        pool.requestExit{value: exitBond}((p - 1) << 96);
        // 64 expired slots plus the one cleared after the cooldown, and the exit bond just posted.
        // The fresh deposit's bond was returned by cancelDeposit.
        assertEq(address(pool).balance, 65 * bond + exitBond);
        assertEq(pool.tokenLiability(), 0);
        vm.prank(TIMELOCK);
        vm.expectRevert(ShadePoolV2.BadCaps.selector);
        pool.setCaps(32, 0, 0, exitBond - 1);
    }

    function test_donation_counts_toward_tvl_not_liability_and_rebase_freezes() public {
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        ShadePoolV2 pool = _pool(address(token), USDC_UNIT);
        uint256 bond = pool.MIN_EXIT_BOND();
        vm.prank(TIMELOCK);
        pool.setCaps(32, 0, 2 * USDC_UNIT, bond);
        _fund(pool, token, address(this), USDC_UNIT);
        token.mint(address(pool), USDC_UNIT);
        assertEq(pool.tokenLiability(), USDC_UNIT);
        assertEq(token.balanceOf(address(pool)), 2 * USDC_UNIT);
        token.mint(address(this), USDC_UNIT);
        uint256 noteBond = pool.depositBond();
        vm.expectRevert(ShadePoolV2.OverCap.selector);
        pool.depositToken{value: noteBond}(_cm(), USDC_UNIT);

        // Slash the donation and one extra base unit so the real balance drops below liability.
        token.slash(address(pool), USDC_UNIT + 1);
        vm.expectRevert(ShadePoolV2.Insolvent.selector);
        pool.cancelDeposit(0);
        assertEq(pool.pendingDeposits(), 1);
        token.mint(address(pool), USDC_UNIT + 1);
        pool.cancelDeposit(0);
        assertEq(token.balanceOf(address(this)), USDC_UNIT + USDC_UNIT);
        assertEq(pool.tokenLiability(), 0);
        // The donated unit is still in the pool. It is not a note and is not paid out.
        assertEq(token.balanceOf(address(pool)), USDC_UNIT);
    }

    function test_native_pool_and_token_pool_reject_each_others_funding() public {
        ConfigurableErc20 token = new ConfigurableErc20("USD Coin", "USDC", 6);
        ShadePoolV2 tokenPool = _pool(address(token), USDC_UNIT);
        ShadePoolV2 ethPool = _pool(address(0), 1 gwei);
        uint256[8] memory cm = _cm();
        vm.expectRevert(ShadePoolV2.WrongAsset.selector);
        tokenPool.deposit{value: 1 gwei}(cm);
        assertEq(address(tokenPool).balance, 0);
        vm.expectRevert(ShadePoolV2.WrongAsset.selector);
        ethPool.depositToken(cm, 1 gwei);
        ethPool.deposit{value: 1 gwei + ethPool.depositBond()}(cm);
        assertEq(address(ethPool).balance, 1 gwei + ethPool.depositBond());
        assertEq(ethPool.tokenLiability(), 0);
        ethPool.cancelDeposit(0);
        assertEq(address(ethPool).balance, 0);
    }

    receive() external payable {}
}
