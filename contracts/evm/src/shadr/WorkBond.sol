// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Governed} from "./Governed.sol";
import {ICoverLedger, IFeeRouter, IShadrToken, INullifierView} from "./interfaces/IShadr.sol";

/// @title WorkBond
/// @notice Work-bonded roles: relayers, compliance attestors and association-set curators bond SHADR,
/// get paid per unit of measured work (the pool's 15% work share plus a 15M SHADR/year bootstrap for
/// 4 years), and are slashed only for provable faults. A bond on its own earns nothing: there is no
/// passive staking. Slashed SHADR is burned, minus a bounded challenger reward.
contract WorkBond is Governed {
    uint256 internal constant BPS = 10_000;
    uint8 public constant RELAYER = 0;
    uint8 public constant ATTESTOR = 1;
    uint8 public constant CURATOR = 2;
    uint256 public constant UNBOND_DELAY = 14 days;
    uint256 public constant EXPIRY_EPOCHS = 26;
    uint256 public constant EPOCHS_PER_YEAR = 52;
    uint256 public constant BOOTSTRAP_PER_YEAR = 15_000_000e18;
    uint256 public constant BOOTSTRAP_YEARS = 4;
    uint256 public constant MAX_MIN_BOND = 10_000_000e18;
    uint256 public constant MAX_SLASH_BPS = 5000;
    uint256 public constant MAX_CHALLENGER_BPS = 5000;

    bytes32 public constant RELAY_TYPEHASH =
        keccak256("RelayCommitment(address relayer,address pool,uint256 nullifier,uint256 maxFee,uint64 deadline)");
    bytes32 public constant ATTEST_TYPEHASH =
        keccak256("Attestation(address attestor,uint256 subject,uint64 epoch,bytes32 verdict)");

    IShadrToken public immutable shadr;
    ICoverLedger public immutable ledger;
    IFeeRouter public immutable router;
    bytes32 public immutable DOMAIN_SEPARATOR;

    uint256[3] public minBond = [uint256(100_000e18), 100_000e18, 100_000e18];
    uint256 public relaySlashBps = 1000;
    uint256 public equivocationSlashBps = 5000;
    uint256 public challengerBps = 2000;
    mapping(uint8 => address) public meter;

    struct Bond {
        uint256 amount;
        uint256 unbonding;
        uint64 unlockAt;
    }

    mapping(address => mapping(uint8 => Bond)) public bonds;
    mapping(address => mapping(uint64 => mapping(address => uint256))) public units;
    mapping(address => mapping(uint64 => uint256)) public totalUnits;
    mapping(address => mapping(uint64 => mapping(address => bool))) public claimed;
    mapping(address => mapping(uint64 => uint256)) public claimedTotal;
    mapping(address => mapping(uint64 => bool)) public workExpired;

    uint256 public bootstrapReserve;
    mapping(uint64 => mapping(address => uint256)) public bootUnits;
    mapping(uint64 => uint256) public bootTotal;
    mapping(uint64 => mapping(address => bool)) public bootClaimed;
    mapping(uint64 => uint256) public bootPaid;
    mapping(uint64 => bool) public bootExpired;

    mapping(bytes32 => bool) public faultUsed;
    uint256 public totalSlashed;

    event Bonded(address indexed operator, uint8 indexed role, uint256 amount);
    event UnbondRequested(address indexed operator, uint8 indexed role, uint256 amount, uint64 unlockAt);
    event Withdrawn(address indexed operator, uint8 indexed role, uint256 amount);
    event WorkRecorded(address indexed pool, uint64 indexed epoch, address indexed operator, uint8 role, uint256 units);
    event WorkClaimed(address indexed pool, uint64 indexed epoch, address indexed operator, uint256 amount);
    event BootstrapClaimed(uint64 indexed epoch, address indexed operator, uint256 amount);
    event Slashed(address indexed operator, uint8 indexed role, uint256 amount, address challenger, uint256 reward);
    event ParamsChanged(bytes32 indexed what);

    error BadRole();
    error OutOfBounds();
    error NotMeter();
    error NotActive();
    error UnknownPool();
    error TooEarly();
    error AlreadyDone();
    error NothingToClaim();
    error BadSignature();
    error NotAFault();
    error NotImplemented();
    error TransferFailed();

    constructor(address timelock_, IShadrToken shadr_, ICoverLedger ledger_, IFeeRouter router_) Governed(timelock_) {
        if (address(shadr_) == address(0) || address(ledger_) == address(0) || address(router_) == address(0)) {
            revert ZeroAddress();
        }
        shadr = shadr_;
        ledger = ledger_;
        router = router_;
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("ShaderWorkBond"),
                keccak256("1"),
                block.chainid,
                address(this)
            )
        );
    }

    // ------------------------------------------------------------------ bonding

    function bond(uint8 role, uint256 amount) external {
        _role(role);
        if (amount == 0) revert OutOfBounds();
        if (!shadr.transferFrom(msg.sender, address(this), amount)) revert TransferFailed();
        bonds[msg.sender][role].amount += amount;
        emit Bonded(msg.sender, role, amount);
    }

    /// Unbonding funds stay slashable for UNBOND_DELAY, so a fault cannot be escaped by leaving.
    function requestUnbond(uint8 role, uint256 amount) external {
        Bond storage b = bonds[msg.sender][role];
        if (amount == 0 || amount > b.amount - b.unbonding) revert OutOfBounds();
        b.unbonding += amount;
        b.unlockAt = uint64(block.timestamp + UNBOND_DELAY);
        emit UnbondRequested(msg.sender, role, amount, b.unlockAt);
    }

    function withdraw(uint8 role) external {
        Bond storage b = bonds[msg.sender][role];
        uint256 amount = b.unbonding;
        if (amount == 0) revert NothingToClaim();
        if (block.timestamp < b.unlockAt) revert TooEarly();
        b.unbonding = 0;
        b.amount -= amount;
        if (!shadr.transfer(msg.sender, amount)) revert TransferFailed();
        emit Withdrawn(msg.sender, role, amount);
    }

    function isActive(address operator, uint8 role) public view returns (bool) {
        Bond storage b = bonds[operator][role];
        return b.amount - b.unbonding >= minBond[role];
    }

    // ------------------------------------------------------------------ measured work

    /// Called by the role's work meter. CIRCUIT-DEPENDENT for relayers: ShadePool v2 records one unit
    /// per relayed spend (the v1 pool cannot report the relayer). Attestors and curators are metered by
    /// the compliance layer (CredentialStore / association-set registry) once it lands.
    function recordWork(uint8 role, address operator, address pool, uint256 workUnits) external {
        _role(role);
        if (msg.sender != meter[role]) revert NotMeter();
        if (!ledger.isPool(pool)) revert UnknownPool();
        if (!isActive(operator, role)) revert NotActive();
        uint64 e = ledger.currentEpoch();
        units[pool][e][operator] += workUnits;
        totalUnits[pool][e] += workUnits;
        bootUnits[e][operator] += workUnits;
        bootTotal[e] += workUnits;
        emit WorkRecorded(pool, e, operator, role, workUnits);
    }

    /// Pro-rata share of the pool's work fees for a closed epoch, in the pool's asset.
    function claimWork(address pool, uint64 epoch) external returns (uint256 amount) {
        if (epoch >= ledger.currentEpoch()) revert TooEarly();
        if (workExpired[pool][epoch] || claimed[pool][epoch][msg.sender]) revert AlreadyDone();
        uint256 u = units[pool][epoch][msg.sender];
        if (u == 0) revert NothingToClaim();
        claimed[pool][epoch][msg.sender] = true;
        amount = router.workFees(pool, epoch) * u / totalUnits[pool][epoch];
        claimedTotal[pool][epoch] += amount;
        router.payWork(pool, msg.sender, amount);
        emit WorkClaimed(pool, epoch, msg.sender, amount);
    }

    /// Work fees nobody earned (no work that epoch) or claimed within 26 epochs go to the burn bucket.
    function expireWork(address pool, uint64 epoch) external {
        uint64 cur = ledger.currentEpoch();
        if (epoch >= cur) revert TooEarly();
        if (totalUnits[pool][epoch] != 0 && uint256(epoch) + EXPIRY_EPOCHS >= cur) revert TooEarly();
        if (workExpired[pool][epoch]) revert AlreadyDone();
        workExpired[pool][epoch] = true;
        uint256 remaining = router.workFees(pool, epoch) - claimedTotal[pool][epoch];
        if (remaining > 0) router.expireWork(pool, remaining);
    }

    // ------------------------------------------------------------------ bootstrap work pay (6% of supply)

    function fundBootstrap(uint256 amount) external {
        if (!shadr.transferFrom(msg.sender, address(this), amount)) revert TransferFailed();
        bootstrapReserve += amount;
    }

    function bootstrapForEpoch(uint64 epoch) public pure returns (uint256) {
        return epoch < BOOTSTRAP_YEARS * EPOCHS_PER_YEAR ? BOOTSTRAP_PER_YEAR / EPOCHS_PER_YEAR : 0;
    }

    function claimBootstrap(uint64 epoch) external returns (uint256 amount) {
        if (epoch >= ledger.currentEpoch()) revert TooEarly();
        if (bootExpired[epoch] || bootClaimed[epoch][msg.sender]) revert AlreadyDone();
        uint256 u = bootUnits[epoch][msg.sender];
        if (u == 0) revert NothingToClaim();
        bootClaimed[epoch][msg.sender] = true;
        amount = bootstrapForEpoch(epoch) * u / bootTotal[epoch];
        if (amount > bootstrapReserve) amount = bootstrapReserve;
        bootstrapReserve -= amount;
        bootPaid[epoch] += amount;
        if (!shadr.transfer(msg.sender, amount)) revert TransferFailed();
        emit BootstrapClaimed(epoch, msg.sender, amount);
    }

    /// Bootstrap SHADR for an epoch with no work, or unclaimed after 26 epochs, is burned.
    function expireBootstrap(uint64 epoch) external {
        uint64 cur = ledger.currentEpoch();
        if (epoch >= cur) revert TooEarly();
        if (bootTotal[epoch] != 0 && uint256(epoch) + EXPIRY_EPOCHS >= cur) revert TooEarly();
        if (bootExpired[epoch]) revert AlreadyDone();
        bootExpired[epoch] = true;
        uint256 remaining = bootstrapForEpoch(epoch) - bootPaid[epoch];
        if (remaining > bootstrapReserve) remaining = bootstrapReserve;
        bootstrapReserve -= remaining;
        if (remaining > 0) shadr.burn(remaining);
    }

    // ------------------------------------------------------------------ provable faults

    /// Relayer liveness: the relayer signed "I will submit this nullifier's spend by deadline".
    /// If the deadline passed and the pool shows the nullifier unspent, the bond is slashed.
    function challengeRelayer(
        address relayer,
        address pool,
        uint256 nullifier,
        uint256 maxFee,
        uint64 deadline,
        bytes calldata sig
    ) external {
        if (block.timestamp <= deadline) revert TooEarly();
        if (!ledger.isPool(pool)) revert UnknownPool();
        if (INullifierView(pool).nullifiers(nullifier)) revert NotAFault();
        bytes32 structHash = keccak256(abi.encode(RELAY_TYPEHASH, relayer, pool, nullifier, maxFee, deadline));
        if (_recover(structHash, sig) != relayer) revert BadSignature();
        bytes32 id = keccak256(abi.encode("relay", relayer, pool, nullifier));
        if (faultUsed[id]) revert AlreadyDone();
        faultUsed[id] = true;
        _slash(relayer, RELAYER, relaySlashBps);
    }

    /// Attestor equivocation: two signed, conflicting verdicts for the same subject and epoch.
    function challengeAttestor(
        address attestor,
        uint256 subject,
        uint64 epoch,
        bytes32 verdictA,
        bytes calldata sigA,
        bytes32 verdictB,
        bytes calldata sigB
    ) external {
        if (verdictA == verdictB) revert NotAFault();
        if (_recover(keccak256(abi.encode(ATTEST_TYPEHASH, attestor, subject, epoch, verdictA)), sigA) != attestor) {
            revert BadSignature();
        }
        if (_recover(keccak256(abi.encode(ATTEST_TYPEHASH, attestor, subject, epoch, verdictB)), sigB) != attestor) {
            revert BadSignature();
        }
        bytes32 id = keccak256(abi.encode("attest", attestor, subject, epoch));
        if (faultUsed[id]) revert AlreadyDone();
        faultUsed[id] = true;
        _slash(attestor, ATTESTOR, equivocationSlashBps);
    }

    /// TODO(compliance layer): curator faults (including a deposit on its own committed sanctions
    /// snapshot; missing weekly roots) need the association-set registry. Interface reserved.
    function challengeCurator(address, bytes calldata) external pure {
        revert NotImplemented();
    }

    function _slash(address operator, uint8 role, uint256 bps) internal {
        Bond storage b = bonds[operator][role];
        uint256 amount = b.amount * bps / BPS;
        if (amount == 0) revert NothingToClaim();
        uint256 reward = b.amount * bps * challengerBps / (BPS * BPS);
        b.amount -= amount;
        if (b.unbonding > b.amount) b.unbonding = b.amount;
        totalSlashed += amount;
        if (reward > 0 && !shadr.transfer(msg.sender, reward)) revert TransferFailed();
        shadr.burn(amount - reward);
        emit Slashed(operator, role, amount, msg.sender, reward);
    }

    function _recover(bytes32 structHash, bytes calldata sig) internal view returns (address signer) {
        if (sig.length != 65) revert BadSignature();
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        // Reject malleable signatures (EIP-2).
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) revert BadSignature();
        if (v != 27 && v != 28) revert BadSignature();
        signer = ecrecover(keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash)), v, r, s);
        if (signer == address(0)) revert BadSignature();
    }

    function _role(uint8 role) internal pure {
        if (role > CURATOR) revert BadRole();
    }

    // ------------------------------------------------------------------ bounded parameters

    function setMinBond(uint8 role, uint256 amount) external onlyGoverned {
        _role(role);
        if (amount == 0 || amount > MAX_MIN_BOND) revert OutOfBounds();
        minBond[role] = amount;
        emit ParamsChanged("minBond");
    }

    function setMeter(uint8 role, address value) external onlyGoverned {
        _role(role);
        meter[role] = value;
        emit ParamsChanged("meter");
    }

    function setSlashParams(uint256 relayBps, uint256 equivocationBps, uint256 challengerBps_) external onlyGoverned {
        if (relayBps == 0 || relayBps > MAX_SLASH_BPS || equivocationBps == 0 || equivocationBps > MAX_SLASH_BPS) {
            revert OutOfBounds();
        }
        if (challengerBps_ > MAX_CHALLENGER_BPS) revert OutOfBounds();
        relaySlashBps = relayBps;
        equivocationSlashBps = equivocationBps;
        challengerBps = challengerBps_;
        emit ParamsChanged("slash");
    }
}
