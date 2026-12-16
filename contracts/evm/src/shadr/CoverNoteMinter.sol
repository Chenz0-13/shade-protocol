// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Governed} from "./Governed.sol";
import {PoseidonTrees} from "./PoseidonTrees.sol";
import {
    ICoverLedger,
    IFeeRouter,
    IShadrToken,
    IERC20Like,
    ICoverProofVerifier,
    IShieldedNoteMint
} from "./interfaces/IShadr.sol";

/// @title CoverNoteMinter
/// @notice CIRCUIT-DEPENDENT. Contract side of cover_accrue and cover_redeem, built now so the circuits
/// can be written against fixed public-signal layouts. Until the circuits and the trusted setup exist,
/// deploy with RejectAllCoverVerifier: every proof fails and nothing can be minted.
///
/// accrue: proves an unspent mature note and adds v * dAcc to a private Cover account (old account
///         nullified, new one committed). One nullifier per note per 4-week block.
/// redeem: spends Cover credit for k notes of one fixed denomination D. The ledger refuses anything
///         beyond what the rail released. Notes are minted in a batch after the week ends, together
///         with everyone else's, and are never merged with the principal.
contract CoverNoteMinter is Governed, PoseidonTrees {
    uint256 public constant KMAX = 8;
    uint256 public constant MAX_BATCH = 256;
    uint256 public constant ACCOUNT_TREE_DEPTH = 20;
    uint256 public constant DOMAIN_NOTES = 13;
    uint8 public constant RAIL_FEE = 0;
    uint8 public constant RAIL_SHADR = 1;

    ICoverLedger public immutable ledger;
    IFeeRouter public immutable router;
    IShadrToken public immutable shadr;
    /// Verifiers are fixed at deployment (checklist: verification key set once).
    ICoverProofVerifier public immutable accrueVerifier;
    ICoverProofVerifier public immutable redeemVerifier;
    /// Shielded SHADR pool that receives SHADR-rail cover notes.
    address public shadrPool;

    mapping(address => mapping(uint8 => mapping(uint256 => bool))) public isDenomination;
    mapping(address => bool) public accountTreeReady;
    mapping(address => mapping(uint256 => bool)) public accountNullifierUsed;
    mapping(address => mapping(uint256 => bool)) public blockNullifierUsed;

    struct Batch {
        uint256[] commitments;
        bool settled;
    }

    mapping(bytes32 => Batch) internal batches;

    event DenominationAdded(address indexed pool, uint8 indexed rail, uint256 denomination);
    event Accrued(address indexed pool, uint256 blockNullifier, uint256 newAccountCommitment, uint256 accountRoot);
    event RedeemQueued(address indexed pool, uint8 indexed rail, uint64 indexed week, uint256 denomination, uint256 k);
    event BatchSettled(
        address indexed pool, uint8 indexed rail, uint64 indexed week, uint256 denomination, uint256 notes
    );

    error UnknownPool();
    error AccrueDisabled();
    error UnknownRoot();
    error NullifierUsed();
    error InvalidProof();
    error BadDenomination();
    error BadCount();
    error BatchFull();
    error BatchNotReady();
    error NoTarget();
    error AlreadySet();
    error NotRouter();
    error TransferFailed();

    constructor(
        address timelock_,
        ICoverLedger ledger_,
        IFeeRouter router_,
        IShadrToken shadr_,
        ICoverProofVerifier accrueVerifier_,
        ICoverProofVerifier redeemVerifier_
    ) Governed(timelock_) {
        if (
            address(ledger_) == address(0) || address(router_) == address(0) || address(shadr_) == address(0)
                || address(accrueVerifier_) == address(0) || address(redeemVerifier_) == address(0)
        ) revert ZeroAddress();
        ledger = ledger_;
        router = router_;
        shadr = shadr_;
        accrueVerifier = accrueVerifier_;
        redeemVerifier = redeemVerifier_;
    }

    receive() external payable {
        if (msg.sender != address(router)) revert NotRouter();
    }

    // ------------------------------------------------------------------ governed config

    function setShadrPool(address pool) external onlyGoverned {
        if (shadrPool != address(0)) revert AlreadySet();
        if (pool == address(0)) revert ZeroAddress();
        shadrPool = pool;
    }

    /// Fixed denominations can be added, never removed, so queued redemptions always settle.
    function addDenomination(address pool, uint8 rail, uint256 denomination) external onlyGoverned {
        if (!ledger.isPool(pool)) revert UnknownPool();
        if (rail > RAIL_SHADR || denomination == 0 || denomination >= FIELD || denomination > type(uint128).max) {
            revert BadDenomination();
        }
        isDenomination[pool][rail][denomination] = true;
        emit DenominationAdded(pool, rail, denomination);
    }

    // ------------------------------------------------------------------ cover_accrue

    /// Public signals (proposal, freeze with the circuit):
    /// [chainId, pool, epochRoot, accountRoot, blockNullifier, oldAccountNullifier, newAccountCommitment]
    /// oldAccountNullifier == 0 opens a new account; the circuit must then force the starting credit to 0.
    function accrue(
        address pool,
        bytes calldata proof,
        uint256 epochRoot,
        uint256 accountRoot,
        uint256 blockNullifier,
        uint256 oldAccountNullifier,
        uint256 newAccountCommitment
    ) external {
        if (!ledger.isPool(pool)) revert UnknownPool();
        if (!ledger.accrueEnabled(pool)) revert AccrueDisabled();
        _ensureTree(pool);
        _field(epochRoot);
        _field(accountRoot);
        _field(blockNullifier);
        _field(oldAccountNullifier);
        _field(newAccountCommitment);
        if (blockNullifier == 0 || newAccountCommitment == 0) revert InvalidProof();
        if (!ledger.isKnownEpochRoot(pool, epochRoot)) revert UnknownRoot();
        if (!knownRoot[_key(pool)][accountRoot]) revert UnknownRoot();
        if (blockNullifierUsed[pool][blockNullifier]) revert NullifierUsed();
        if (oldAccountNullifier != 0 && accountNullifierUsed[pool][oldAccountNullifier]) revert NullifierUsed();

        uint256[] memory pub = new uint256[](7);
        pub[0] = block.chainid;
        pub[1] = uint256(uint160(pool));
        pub[2] = epochRoot;
        pub[3] = accountRoot;
        pub[4] = blockNullifier;
        pub[5] = oldAccountNullifier;
        pub[6] = newAccountCommitment;
        if (!accrueVerifier.verify(proof, pub)) revert InvalidProof();

        blockNullifierUsed[pool][blockNullifier] = true;
        if (oldAccountNullifier != 0) accountNullifierUsed[pool][oldAccountNullifier] = true;
        (, uint256 root) = _insert(_key(pool), ACCOUNT_TREE_DEPTH, newAccountCommitment);
        emit Accrued(pool, blockNullifier, newAccountCommitment, root);
    }

    // ------------------------------------------------------------------ cover_redeem

    /// Public signals (proposal, freeze with the circuit):
    /// [chainId, pool, rail, denomination, k, week, accountRoot, oldAccountNullifier, newAccountCommitment, notesHash]
    /// notesHash = Poseidon chain over the k note commitments, seeded with DOMAIN_NOTES.
    function redeem(
        address pool,
        uint8 rail,
        uint256 denomination,
        bytes calldata proof,
        uint256 accountRoot,
        uint256 oldAccountNullifier,
        uint256 newAccountCommitment,
        uint256[] calldata noteCommitments
    ) external {
        uint256 k = noteCommitments.length;
        if (k == 0 || k > KMAX) revert BadCount();
        if (rail > RAIL_SHADR || !isDenomination[pool][rail][denomination]) revert BadDenomination();
        _ensureTree(pool);
        _field(accountRoot);
        _field(oldAccountNullifier);
        _field(newAccountCommitment);
        if (oldAccountNullifier == 0 || newAccountCommitment == 0) revert InvalidProof();
        if (!knownRoot[_key(pool)][accountRoot]) revert UnknownRoot();
        if (accountNullifierUsed[pool][oldAccountNullifier]) revert NullifierUsed();

        uint64 week = ledger.currentEpoch();
        uint256[] memory pub = new uint256[](10);
        pub[0] = block.chainid;
        pub[1] = uint256(uint160(pool));
        pub[2] = rail;
        pub[3] = denomination;
        pub[4] = k;
        pub[5] = week;
        pub[6] = accountRoot;
        pub[7] = oldAccountNullifier;
        pub[8] = newAccountCommitment;
        pub[9] = notesHash(noteCommitments);
        if (!redeemVerifier.verify(proof, pub)) revert InvalidProof();

        accountNullifierUsed[pool][oldAccountNullifier] = true;
        _insert(_key(pool), ACCOUNT_TREE_DEPTH, newAccountCommitment);
        Batch storage b = batches[batchId(pool, rail, week, denomination)];
        if (b.commitments.length + k > MAX_BATCH) revert BatchFull();
        for (uint256 i = 0; i < k; i++) {
            b.commitments.push(noteCommitments[i]);
        }
        emit RedeemQueued(pool, rail, week, denomination, k);

        // Hard over-mint stop: reverts (undoing everything above) unless the rail released at least k * D.
        ledger.consumeCredit(pool, rail, k * denomination);
    }

    function notesHash(uint256[] calldata commitments) public pure returns (uint256 h) {
        h = DOMAIN_NOTES;
        for (uint256 i = 0; i < commitments.length; i++) {
            if (commitments[i] >= FIELD || commitments[i] == 0) revert FieldOverflow();
            h = _hash(h, commitments[i]);
        }
    }

    /// After the week ends anyone settles the batch: backing moves to the target shielded pool and
    /// ShadePool v2 inserts the fixed-denomination notes in one go.
    function settle(address pool, uint8 rail, uint64 week, uint256 denomination) external {
        if (week >= ledger.currentEpoch()) revert BatchNotReady();
        Batch storage b = batches[batchId(pool, rail, week, denomination)];
        uint256 n = b.commitments.length;
        if (n == 0 || b.settled) revert BatchNotReady();
        b.settled = true;
        uint256 total = n * denomination;
        if (rail == RAIL_FEE) {
            router.releaseCover(pool, address(this), total);
            address asset = ledger.poolAsset(pool);
            if (asset == address(0)) {
                IShieldedNoteMint(pool).mintCoverNotes{value: total}(b.commitments, denomination);
            } else {
                if (!IERC20Like(asset).approve(pool, total)) revert TransferFailed();
                IShieldedNoteMint(pool).mintCoverNotes(b.commitments, denomination);
                if (!IERC20Like(asset).approve(pool, 0)) revert TransferFailed();
            }
        } else {
            address target = shadrPool;
            if (target == address(0)) revert NoTarget();
            ledger.releaseShadr(address(this), total);
            if (!shadr.approve(target, total)) revert TransferFailed();
            IShieldedNoteMint(target).mintCoverNotes(b.commitments, denomination);
            if (!shadr.approve(target, 0)) revert TransferFailed();
        }
        emit BatchSettled(pool, rail, week, denomination, n);
    }

    // ------------------------------------------------------------------ views

    function batchId(address pool, uint8 rail, uint64 week, uint256 denomination) public pure returns (bytes32) {
        return keccak256(abi.encode(pool, rail, week, denomination));
    }

    function batchCommitments(address pool, uint8 rail, uint64 week, uint256 denomination)
        external
        view
        returns (uint256[] memory commitments, bool settled)
    {
        Batch storage b = batches[batchId(pool, rail, week, denomination)];
        return (b.commitments, b.settled);
    }

    /// Root of an empty Cover-account tree; the first accrue of a pool proves against it.
    function emptyAccountRoot() external view returns (uint256) {
        return zeros[ACCOUNT_TREE_DEPTH];
    }

    function accountTreeRoot(address pool) external view returns (uint256) {
        return trees[_key(pool)].root;
    }

    function _ensureTree(address pool) internal {
        if (!ledger.isPool(pool)) revert UnknownPool();
        if (!accountTreeReady[pool]) {
            accountTreeReady[pool] = true;
            _initTree(_key(pool), ACCOUNT_TREE_DEPTH);
        }
    }

    function _key(address pool) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(pool)));
    }

    function _field(uint256 value) internal pure {
        if (value >= FIELD) revert FieldOverflow();
    }
}

/// @notice Placeholder verifier for testnet until cover_accrue / cover_redeem exist. Rejects every proof.
contract RejectAllCoverVerifier is ICoverProofVerifier {
    function verify(bytes calldata, uint256[] calldata) external pure returns (bool) {
        return false;
    }
}
