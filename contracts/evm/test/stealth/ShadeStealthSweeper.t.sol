// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PoolRecordHasher} from "../../src/pq/pool/PoolRecordHasher.sol";
import {ShadePoolV2} from "../../src/pq/pool/ShadePoolV2.sol";
import {IPoolProofVerifier} from "../../src/pq/pool/PoolStarkVerifier.sol";
import {DataContract} from "../pq/PoolStarkVerifier.t.sol";
import {ShadeStealthSweeper} from "../../src/stealth/ShadeStealthSweeper.sol";

contract MockPermitToken {
    string public name = "USD Coin";
    string public symbol = "USDC";
    uint8 public constant decimals = 6;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public nonces;
    bytes32 public immutable DOMAIN_SEPARATOR;

    constructor() {
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                block.chainid,
                address(this)
            )
        );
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

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
    {
        require(block.timestamp <= deadline, "expired");
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                owner,
                spender,
                value,
                nonces[owner]++,
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash));
        require(ecrecover(digest, v, r, s) == owner, "sig");
        allowance[owner][spender] = value;
    }
}

contract MockSweepVerifier is IPoolProofVerifier {
    function verifyBatch(bytes calldata, uint256[25] calldata) external pure returns (bool) {
        return true;
    }
}

/// @notice Gasless stealth ERC-20 sweep tests. Testnet only, unaudited.
contract ShadeStealthSweeperTest is Test {
    ShadeStealthSweeper sweeper;
    MockPermitToken usdc;
    MockPermitToken shadr;

    uint256 constant STEALTH_PK = 0x51EA71;
    address stealth;
    address relayer = address(0xBEEF);
    address dest = address(0xD35);
    uint256 constant AMOUNT = 1_000_000;
    uint256 constant FEE = 1_000;
    uint256 constant MAX_FEE = 5_000;

    function setUp() public {
        sweeper = new ShadeStealthSweeper();
        usdc = new MockPermitToken();
        shadr = new MockPermitToken();
        stealth = vm.addr(STEALTH_PK);
        usdc.mint(stealth, AMOUNT);
        shadr.mint(stealth, AMOUNT);
        vm.deal(relayer, 1 ether);
    }

    function auth(address token, uint256 fee, uint256 nonce, uint256 deadline, bool reshield, address destination)
        internal
        view
        returns (ShadeStealthSweeper.SweepAuth memory a)
    {
        a.stealth = stealth;
        a.token = token;
        a.destination = destination;
        a.amount = AMOUNT;
        a.fee = fee;
        a.maxFee = MAX_FEE;
        a.relayer = relayer;
        a.nonce = nonce;
        a.deadline = deadline;
        a.reshield = reshield;
    }

    function sign(ShadeStealthSweeper.SweepAuth memory a, uint256 pk) internal view returns (bytes memory) {
        bytes32 digest = sweeper.hashSweep(a);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function permitSig(MockPermitToken token, uint256 value, uint256 deadline)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                stealth,
                address(sweeper),
                value,
                token.nonces(stealth),
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (v, r, s) = vm.sign(STEALTH_PK, digest);
    }

    function test_validPermitSweepPaysRelayerFee() public {
        uint256 deadline = block.timestamp + 1 hours;
        ShadeStealthSweeper.SweepAuth memory a = auth(address(usdc), FEE, 1, deadline, false, dest);
        (uint8 v, bytes32 r, bytes32 s) = permitSig(usdc, AMOUNT, deadline);
        bytes memory sig = sign(a, STEALTH_PK);
        vm.prank(relayer);
        sweeper.sweepWithPermit(a, sig, deadline, v, r, s);
        assertEq(usdc.balanceOf(stealth), 0);
        assertEq(usdc.balanceOf(relayer), FEE);
        assertEq(usdc.balanceOf(dest), AMOUNT - FEE);
        assertEq(stealth.balance, 0);
    }

    function test_shadrSweepWithPriorAllowance() public {
        vm.prank(stealth);
        shadr.approve(address(sweeper), AMOUNT);
        ShadeStealthSweeper.SweepAuth memory a = auth(address(shadr), FEE, 2, block.timestamp + 1 hours, false, dest);
        bytes memory sig = sign(a, STEALTH_PK);
        vm.prank(relayer);
        sweeper.sweep(a, sig);
        assertEq(shadr.balanceOf(dest), AMOUNT - FEE);
        assertEq(shadr.balanceOf(relayer), FEE);
    }

    function test_expiredDeadlineReverts() public {
        ShadeStealthSweeper.SweepAuth memory a = auth(address(usdc), FEE, 3, block.timestamp + 10, false, dest);
        bytes memory sig = sign(a, STEALTH_PK);
        vm.warp(block.timestamp + 11);
        vm.prank(relayer);
        vm.expectRevert(ShadeStealthSweeper.Expired.selector);
        sweeper.sweep(a, sig);
    }

    function test_replayedNonceReverts() public {
        vm.prank(stealth);
        usdc.approve(address(sweeper), AMOUNT * 2);
        usdc.mint(stealth, AMOUNT);
        ShadeStealthSweeper.SweepAuth memory a = auth(address(usdc), FEE, 4, block.timestamp + 1 hours, false, dest);
        bytes memory sig = sign(a, STEALTH_PK);
        vm.prank(relayer);
        sweeper.sweep(a, sig);
        vm.prank(relayer);
        vm.expectRevert(ShadeStealthSweeper.NonceUsed.selector);
        sweeper.sweep(a, sig);
    }

    function test_wrongSignerReverts() public {
        vm.prank(stealth);
        usdc.approve(address(sweeper), AMOUNT);
        ShadeStealthSweeper.SweepAuth memory a = auth(address(usdc), FEE, 5, block.timestamp + 1 hours, false, dest);
        bytes memory sig = sign(a, 0xBAD);
        vm.prank(relayer);
        vm.expectRevert(ShadeStealthSweeper.WrongSigner.selector);
        sweeper.sweep(a, sig);
    }

    function test_feeGreaterThanAmountReverts() public {
        ShadeStealthSweeper.SweepAuth memory a = auth(address(usdc), AMOUNT + 1, 6, block.timestamp + 1 hours, false, dest);
        a.maxFee = AMOUNT + 1;
        bytes memory sig = sign(a, STEALTH_PK);
        vm.prank(relayer);
        vm.expectRevert(ShadeStealthSweeper.FeeExceedsAmount.selector);
        sweeper.sweep(a, sig);
    }

    function test_feeAboveCapReverts() public {
        ShadeStealthSweeper.SweepAuth memory a = auth(address(usdc), MAX_FEE + 1, 7, block.timestamp + 1 hours, false, dest);
        bytes memory sig = sign(a, STEALTH_PK);
        vm.prank(relayer);
        vm.expectRevert(ShadeStealthSweeper.FeeTooHigh.selector);
        sweeper.sweep(a, sig);
    }

    function test_reshieldIntoPool() public {
        address p2 = DataContract.deploy(_hex(vm.readFile("test/fixtures/pq-pool/p2code.hex")));
        PoolRecordHasher hasher = new PoolRecordHasher(p2);
        uint256 empty = vm.parseUint(vm.readFile("test/fixtures/pq-pool/pool2/empty_root.txt"));
        ShadePoolV2 pool = new ShadePoolV2(address(0x7111), address(hasher), 1, empty, address(usdc));
        pool.setVerifier(address(new MockSweepVerifier()));
        pool.lockInit();

        vm.prank(stealth);
        usdc.approve(address(sweeper), AMOUNT);
        ShadeStealthSweeper.SweepAuth memory a =
            auth(address(usdc), FEE, 8, block.timestamp + 1 hours, true, address(pool));
        a.commitment[0] = 42;
        bytes memory sig = sign(a, STEALTH_PK);
        uint256 bond = pool.depositBond();
        vm.prank(relayer);
        sweeper.sweep{value: bond}(a, sig);
        assertEq(usdc.balanceOf(address(pool)), AMOUNT - FEE);
        assertEq(pool.pendingDeposits(), 1);
        assertEq(usdc.balanceOf(relayer), FEE);
    }

    function _hex(string memory s) internal pure returns (bytes memory) {
        if (bytes(s).length == 0) return "";
        return vm.parseBytes(string.concat("0x", s));
    }

    receive() external payable {}
}
