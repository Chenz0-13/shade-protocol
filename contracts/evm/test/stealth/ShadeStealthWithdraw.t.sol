// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PoolRecordHasher} from "../../src/pq/pool/PoolRecordHasher.sol";
import {ShadePoolV2} from "../../src/pq/pool/ShadePoolV2.sol";
import {IPoolProofVerifier} from "../../src/pq/pool/PoolStarkVerifier.sol";
import {DataContract} from "../pq/PoolStarkVerifier.t.sol";
import {ShadeStealthAnnouncer} from "../../src/stealth/ShadeStealthAnnouncer.sol";
import {ShadeStealthWithdraw} from "../../src/stealth/ShadeStealthWithdraw.sol";
import {ShadeStealthLib} from "../../src/stealth/ShadeStealthLib.sol";

contract MockPoolVerifier is IPoolProofVerifier {
    function verifyBatch(bytes calldata, uint256[25] calldata) external pure returns (bool) {
        return true;
    }
}

contract MockErc20 {
    string public name;
    string public symbol;
    uint8 public immutable decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) {
        name = name_;
        symbol = symbol_;
        decimals = decimals_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @notice Stealth withdrawals against ShadePoolV2. Testnet only, unaudited.
contract ShadeStealthWithdrawTest is Test {
    string constant FX = "test/fixtures/pq-pool/";
    address constant TIMELOCK = address(0x7111);
    address constant RELAYER = address(0xbeef);
    uint256 constant UNIT = 1 gwei;
    uint256 constant FEE = 10 gwei;
    uint256 constant AMOUNT_UNITS = 1000;

    PoolRecordHasher hasher;
    MockPoolVerifier verifier;
    ShadeStealthAnnouncer announcer;
    ShadeStealthWithdraw withdrawer;
    ShadePoolV2 ethPool;
    ShadePoolV2 usdcPool;
    ShadePoolV2 shadrPool;
    MockErc20 usdc;
    MockErc20 shadr;
    address stealth = address(0x51ea71);

    event Announcement(
        uint256 indexed schemeId,
        address indexed stealthAddress,
        address indexed caller,
        bytes ephemeralPubKey,
        bytes metadata
    );

    function setUp() public {
        address p2 = DataContract.deploy(hexFile(string.concat(FX, "p2code.hex")));
        hasher = new PoolRecordHasher(p2);
        verifier = new MockPoolVerifier();
        announcer = new ShadeStealthAnnouncer();
        withdrawer = new ShadeStealthWithdraw(address(announcer));
        uint256 empty = vm.parseUint(vm.readFile(string.concat(FX, "pool2/empty_root.txt")));

        ethPool = new ShadePoolV2(TIMELOCK, address(hasher), UNIT, empty, address(0));
        ethPool.setVerifier(address(verifier));
        ethPool.lockInit();

        usdc = new MockErc20("USD Coin", "USDC", 6);
        usdcPool = new ShadePoolV2(TIMELOCK, address(hasher), 1, empty, address(usdc));
        usdcPool.setVerifier(address(verifier));
        usdcPool.lockInit();

        shadr = new MockErc20("Shader Protocol", "SHADR", 18);
        shadrPool = new ShadePoolV2(TIMELOCK, address(hasher), 1, empty, address(shadr));
        shadrPool.setVerifier(address(verifier));
        shadrPool.lockInit();
    }

    function hexFile(string memory p) internal view returns (bytes memory) {
        string memory s = vm.readFile(p);
        if (bytes(s).length == 0) return "";
        return vm.parseBytes(string.concat("0x", s));
    }

    function cmOf(uint256 tag) internal pure returns (uint256[8] memory cm) {
        cm[0] = tag;
    }

    function packRecord(uint8 flag, uint32 amount, uint128 nf, uint256[8] memory cm) internal pure returns (bytes memory rec) {
        rec = new bytes(53);
        rec[0] = bytes1(flag);
        rec[1] = bytes1(uint8(amount >> 24));
        rec[2] = bytes1(uint8(amount >> 16));
        rec[3] = bytes1(uint8(amount >> 8));
        rec[4] = bytes1(uint8(amount));
        for (uint256 i = 0; i < 16; i++) {
            rec[5 + i] = bytes1(uint8(nf >> (8 * (15 - i))));
        }
        for (uint256 i = 0; i < 8; i++) {
            uint32 limb = uint32(cm[i]);
            rec[21 + 4 * i] = bytes1(uint8(limb >> 24));
            rec[22 + 4 * i] = bytes1(uint8(limb >> 16));
            rec[23 + 4 * i] = bytes1(uint8(limb >> 8));
            rec[24 + 4 * i] = bytes1(uint8(limb));
        }
    }

    function packWds(address recipient, address relayer, uint128 fee) internal pure returns (bytes memory w) {
        w = abi.encodePacked(recipient, relayer, fee);
    }

    function proof1() internal pure returns (bytes memory p) {
        p = hex"0a";
    }

    function root0() internal pure returns (uint256[8] memory r) {}

    function eph1() internal pure returns (bytes memory e) {
        e = new bytes(33);
        e[0] = 0x02;
        e[2] = 0x99;
    }

    function eph3() internal pure returns (bytes memory e) {
        e = new bytes(1121);
        e[0] = 0x02;
        e[40] = 0x77;
    }

    function metadata(bytes1 tag) internal pure returns (bytes memory m) {
        m = abi.encodePacked(tag, bytes4(0xeeeeeeee), bytes20(uint160(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE)), uint256(1));
    }

    function insertEthNote(uint256 tag) internal {
        uint256[8] memory cm = cmOf(tag);
        ethPool.deposit{value: AMOUNT_UNITS * UNIT + ethPool.depositBond()}(cm);
        bytes memory recs = packRecord(1, uint32(AMOUNT_UNITS), 0, cm);
        ethPool.submitBatch(proof1(), root0(), recs, "");
    }

    function insertTokenNote(ShadePoolV2 pool, MockErc20 token, uint256 tag) internal {
        uint256[8] memory cm = cmOf(tag);
        token.mint(address(this), AMOUNT_UNITS);
        token.approve(address(pool), AMOUNT_UNITS);
        pool.depositToken{value: pool.depositBond()}(cm, AMOUNT_UNITS);
        bytes memory recs = packRecord(1, uint32(AMOUNT_UNITS), 0, cm);
        pool.submitBatch(proof1(), root0(), recs, "");
    }

    function payout(uint256 schemeId, bytes memory eph, bytes memory meta)
        internal
        view
        returns (ShadeStealthWithdraw.StealthPayout[] memory payouts)
    {
        payouts = new ShadeStealthWithdraw.StealthPayout[](1);
        payouts[0] = ShadeStealthWithdraw.StealthPayout({
            schemeId: schemeId,
            stealthAddress: stealth,
            ephemeralPubKey: eph,
            metadata: meta
        });
    }

    function withdrawEth(uint256 schemeId, uint128 nf, bytes memory eph, bytes memory meta) internal {
        uint256[8] memory cmOut = cmOf(9);
        bytes memory recs = packRecord(0, uint32(AMOUNT_UNITS), nf, cmOut);
        address vault = withdrawer.predictVault(address(ethPool), stealth, RELAYER, uint128(FEE), schemeId, eph, meta, nf);
        bytes memory wds = packWds(vault, RELAYER, uint128(FEE));
        withdrawer.withdrawStealth(ethPool, proof1(), root0(), recs, wds, payout(schemeId, eph, meta));
    }

    function test_scheme1EthStealthWithdrawalAnnounces() public {
        insertEthNote(1);
        bytes memory eph = eph1();
        bytes memory meta = metadata(0xab);
        uint256 before = stealth.balance;
        vm.expectEmit(true, true, true, true);
        emit Announcement(1, stealth, address(withdrawer), eph, meta);
        withdrawEth(1, 0x1111, eph, meta);
        assertEq(stealth.balance, before + AMOUNT_UNITS * UNIT - FEE);
        assertEq(RELAYER.balance, FEE);
    }

    function test_scheme3EthStealthWithdrawalAnnounces() public {
        insertEthNote(2);
        bytes memory eph = eph3();
        bytes memory meta = metadata(0xcd);
        vm.expectEmit(true, true, true, true);
        emit Announcement(3, stealth, address(withdrawer), eph, meta);
        withdrawEth(3, 0x2222, eph, meta);
        assertEq(stealth.balance, AMOUNT_UNITS * UNIT - FEE);
    }

    function test_scheme1UsdcStealthWithdrawal() public {
        insertTokenNote(usdcPool, usdc, 3);
        _tokenWithdraw(usdcPool, usdc, 1, 0x3333, eph1(), metadata(0x11));
        assertEq(usdc.balanceOf(stealth), AMOUNT_UNITS - 10);
        assertEq(usdc.balanceOf(RELAYER), 10);
    }

    function test_scheme3UsdcStealthWithdrawal() public {
        insertTokenNote(usdcPool, usdc, 4);
        _tokenWithdraw(usdcPool, usdc, 3, 0x4444, eph3(), metadata(0x22));
        assertEq(usdc.balanceOf(stealth), AMOUNT_UNITS - 10);
    }

    function test_scheme1ShadrStealthWithdrawal() public {
        insertTokenNote(shadrPool, shadr, 5);
        _tokenWithdraw(shadrPool, shadr, 1, 0x5555, eph1(), metadata(0x33));
        assertEq(shadr.balanceOf(stealth), AMOUNT_UNITS - 10);
    }

    function test_scheme3ShadrStealthWithdrawal() public {
        insertTokenNote(shadrPool, shadr, 6);
        _tokenWithdraw(shadrPool, shadr, 3, 0x6666, eph3(), metadata(0x44));
        assertEq(shadr.balanceOf(stealth), AMOUNT_UNITS - 10);
    }

    function _tokenWithdraw(
        ShadePoolV2 pool,
        MockErc20,
        uint256 schemeId,
        uint128 nf,
        bytes memory eph,
        bytes memory meta
    ) internal {
        bytes memory recs = packRecord(0, uint32(AMOUNT_UNITS), nf, cmOf(8));
        uint128 fee = 10;
        address vault = withdrawer.predictVault(address(pool), stealth, RELAYER, fee, schemeId, eph, meta, nf);
        withdrawer.withdrawStealth(pool, proof1(), root0(), recs, packWds(vault, RELAYER, fee), payout(schemeId, eph, meta));
    }

    function test_tamperedStealthAddressFailsBinding() public {
        insertEthNote(7);
        bytes memory eph = eph1();
        bytes memory meta = metadata(0xab);
        uint128 nf = 0x7777;
        bytes memory recs = packRecord(0, uint32(AMOUNT_UNITS), nf, cmOf(9));
        address vault = withdrawer.predictVault(address(ethPool), stealth, RELAYER, uint128(FEE), 1, eph, meta, nf);
        ShadeStealthWithdraw.StealthPayout[] memory p = payout(1, eph, meta);
        p[0].stealthAddress = address(0xbad);
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthWithdraw.StealthBindingMismatch.selector, 0));
        withdrawer.withdrawStealth(ethPool, proof1(), root0(), recs, packWds(vault, RELAYER, uint128(FEE)), p);
    }

    function test_tamperedEphemeralPubKeyFailsBinding() public {
        insertEthNote(8);
        bytes memory eph = eph1();
        bytes memory meta = metadata(0xab);
        uint128 nf = 0x8888;
        bytes memory recs = packRecord(0, uint32(AMOUNT_UNITS), nf, cmOf(9));
        address vault = withdrawer.predictVault(address(ethPool), stealth, RELAYER, uint128(FEE), 1, eph, meta, nf);
        bytes memory tampered = eph1();
        tampered[2] = 0x01;
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthWithdraw.StealthBindingMismatch.selector, 0));
        withdrawer.withdrawStealth(
            ethPool, proof1(), root0(), recs, packWds(vault, RELAYER, uint128(FEE)), payout(1, tampered, meta)
        );
    }

    function test_tamperedMetadataFailsBinding() public {
        insertEthNote(9);
        bytes memory eph = eph1();
        bytes memory meta = metadata(0xab);
        uint128 nf = 0x9999;
        bytes memory recs = packRecord(0, uint32(AMOUNT_UNITS), nf, cmOf(9));
        address vault = withdrawer.predictVault(address(ethPool), stealth, RELAYER, uint128(FEE), 1, eph, meta, nf);
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthWithdraw.StealthBindingMismatch.selector, 0));
        withdrawer.withdrawStealth(
            ethPool, proof1(), root0(), recs, packWds(vault, RELAYER, uint128(FEE)), payout(1, eph, metadata(0xac))
        );
    }

    function test_invalidSchemeReverts() public {
        insertEthNote(10);
        bytes memory recs = packRecord(0, uint32(AMOUNT_UNITS), 0xaaaa, cmOf(9));
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthLib.UnsupportedScheme.selector, 2));
        withdrawer.withdrawStealth(
            ethPool, proof1(), root0(), recs, packWds(address(1), RELAYER, uint128(FEE)), payout(2, eph1(), metadata(0x01))
        );
    }

    function test_malformedEphemeralLengthReverts() public {
        insertEthNote(11);
        bytes memory recs = packRecord(0, uint32(AMOUNT_UNITS), 0xbbbb, cmOf(9));
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthLib.BadEphemeralLength.selector, 1, 32));
        withdrawer.withdrawStealth(
            ethPool,
            proof1(),
            root0(),
            recs,
            packWds(address(1), RELAYER, uint128(FEE)),
            payout(1, new bytes(32), metadata(0x01))
        );
    }

    function test_coreExtStillBindsVaultRecipient() public view {
        bytes32 a = withdrawer.stealthExtDataHash(address(ethPool), stealth, RELAYER, uint128(FEE), 1, keccak256(eph1()), keccak256(metadata(0xab)), 1);
        bytes32 b = withdrawer.stealthExtDataHash(address(ethPool), address(0xbad), RELAYER, uint128(FEE), 1, keccak256(eph1()), keccak256(metadata(0xab)), 1);
        assertTrue(a != b);
        address v1 = withdrawer.predictVault(address(ethPool), stealth, RELAYER, uint128(FEE), 1, eph1(), metadata(0xab), 1);
        address v2 = withdrawer.predictVault(address(ethPool), address(0xbad), RELAYER, uint128(FEE), 1, eph1(), metadata(0xab), 1);
        assertTrue(v1 != v2);
    }

    receive() external payable {}
}
