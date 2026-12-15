// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShadrToken} from "../../src/shadr/ShadrToken.sol";
import {ShadrTimelock} from "../../src/shadr/ShadrTimelock.sol";
import {CoverLedger} from "../../src/shadr/CoverLedger.sol";
import {FeeRouter} from "../../src/shadr/FeeRouter.sol";
import {WorkBond} from "../../src/shadr/WorkBond.sol";
import {CoverNoteMinter} from "../../src/shadr/CoverNoteMinter.sol";
import {
    ICoverLedger,
    IFeeRouter,
    IShadrToken,
    ICoverProofVerifier,
    IBuybackSwapper
} from "../../src/shadr/interfaces/IShadr.sol";

/// Stands in for ShadePool v2: reports deposits/withdrawals, exposes nullifiers, accepts cover notes.
contract MockPoolV2 {
    CoverLedger internal ledger;
    mapping(uint256 => bool) public nullifiers;
    uint256 public mintedNotes;
    uint256 public mintedValue;
    uint256 public lastDenomination;

    constructor(CoverLedger ledger_) {
        ledger = ledger_;
    }

    function deposit(uint256 value) external {
        ledger.onDeposit(address(this), value);
    }

    function withdraw(uint256 value) external {
        ledger.onWithdraw(address(this), value);
    }

    function setSpent(uint256 nullifier) external {
        nullifiers[nullifier] = true;
    }

    function mintCoverNotes(uint256[] calldata commitments, uint256 denomination) external payable {
        require(msg.value == commitments.length * denomination, "backing");
        mintedNotes += commitments.length;
        mintedValue += msg.value;
        lastDenomination = denomination;
    }
}

contract MockShadrPool {
    IShadrToken internal token;
    uint256 public mintedNotes;

    constructor(address token_) {
        token = IShadrToken(token_);
    }

    function mintCoverNotes(uint256[] calldata commitments, uint256 denomination) external payable {
        require(token.transferFrom(msg.sender, address(this), commitments.length * denomination), "pull");
        mintedNotes += commitments.length;
    }
}

contract MockVerifier is ICoverProofVerifier {
    bool public ok = true;
    uint256 public lastLength;

    function set(bool value) external {
        ok = value;
    }

    function verify(bytes calldata, uint256[] calldata pubSignals) external view returns (bool) {
        pubSignals;
        return ok;
    }
}

contract MockErc20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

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
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// Fixed-rate swapper funded with SHADR. Rate is SHADR wei per asset wei.
contract MockSwapper is IBuybackSwapper {
    IShadrToken internal token;
    uint256 public rate;

    constructor(address token_, uint256 rate_) {
        token = IShadrToken(token_);
        rate = rate_;
    }

    function swapToShadr(address asset, uint256 amountIn, uint256, address recipient)
        external
        payable
        returns (uint256 out)
    {
        if (asset == address(0)) require(msg.value == amountIn, "value");
        else require(MockErc20(asset).transferFrom(msg.sender, address(this), amountIn), "pull");
        out = amountIn * rate;
        require(token.transfer(recipient, out), "pay");
    }
}

abstract contract ShadrBase is Test {
    uint256 internal constant VCAP = 1 ether;
    uint256 internal constant MIN_NOTE = 0.01 ether;
    uint256 internal constant HSTAR = 100e18;
    uint256 internal constant LAMBDA = 1000e18;
    uint256 internal constant RESERVE = 220_000_000e18;
    uint256 internal constant BOOTSTRAP = 60_000_000e18;

    ShadrToken internal token;
    ShadrTimelock internal tl;
    CoverLedger internal ledger;
    FeeRouter internal router;
    WorkBond internal bond;
    CoverNoteMinter internal minter;
    MockVerifier internal verifier;
    MockPoolV2 internal pool;
    address internal proposer = address(0xA11CE);
    address internal security = address(0x5EC);

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        token = new ShadrToken(address(this));
        tl = new ShadrTimelock(proposer, block.timestamp + 730 days);
        ledger = new CoverLedger(address(tl), IShadrToken(address(token)), 4, 4, 12);
        router = new FeeRouter(address(tl), ICoverLedger(address(ledger)), IShadrToken(address(token)), security);
        bond = new WorkBond(
            address(tl), IShadrToken(address(token)), ICoverLedger(address(ledger)), IFeeRouter(address(router))
        );
        verifier = new MockVerifier();
        minter = new CoverNoteMinter(
            address(tl),
            ICoverLedger(address(ledger)),
            IFeeRouter(address(router)),
            IShadrToken(address(token)),
            verifier,
            verifier
        );
        ledger.wire(address(router), address(minter));
        router.wire(address(bond), address(minter));
        pool = new MockPoolV2(ledger);
        ledger.registerPool(address(pool), address(0), address(pool), VCAP, MIN_NOTE, HSTAR, LAMBDA);
        token.approve(address(ledger), RESERVE);
        ledger.fundReserve(RESERVE);
        token.approve(address(bond), BOOTSTRAP);
        bond.fundBootstrap(BOOTSTRAP);
    }

    function _deposits(uint256 count, uint256 value) internal {
        for (uint256 i = 0; i < count; i++) {
            pool.deposit(value);
        }
    }

    function _advance(uint256 epochs) internal {
        vm.warp(vm.getBlockTimestamp() + epochs * 1 weeks);
        ledger.sync(address(pool));
    }

    function _collect(uint256 amount, FeeRouter.FeeKind kind) internal {
        vm.deal(address(this), amount);
        router.collect{value: amount}(address(pool), kind, amount);
    }

    function _bucket(address p) internal view returns (uint256 cover, uint256 work, uint256 burn) {
        (cover, work, burn,,) = router.buckets(p);
    }

    receive() external payable {}
}
