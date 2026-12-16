// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Governed} from "../../shadr/Governed.sol";
import {IPoolProofVerifier} from "./PoolStarkVerifier.sol";
import {PoolRecordHasher} from "./PoolRecordHasher.sol";

/// @title ShadePoolV2 (testnet)
/// @notice Hash-only, batched shielded pool for native ETH, verified by a post-quantum STARK (pool-v2 circuit).
/// - One proof per batch: membership, Lamport-signed spends, balance, range checks and the note-tree append are
///   all inside the proof; the contract checks the old root, the leaf position, the record chain, nullifiers,
///   the deposit queue and the ext binding (recipient, relayer, fee) and pays out.
/// - Verifier slot: swappable only by the governance timelock (14-day delay) after initialization, so the Stylus
///   verifier can replace the Solidity one once Stylus activations reopen.
/// - Per-pool caps: batch size (proof size stays under the 128 KiB txpool limit), per-epoch withdrawals, TVL.
/// - Solo escape hatch: batch submission is permissionless (a user can prove and submit a batch of one), and a
///   bonded forced-inclusion queue makes aggregators include a requested nullifier or let the requester's solo
///   batch through.
contract ShadePoolV2 is Governed {
    uint256 internal constant P = 2130706433;
    uint256 public constant MAX_BATCH = 32;
    uint256 public constant MAX_PROOF_BYTES = 120_000;
    uint256 public constant MAX_VALUE = (1 << 28) - 1;
    uint256 public constant TREE_CAPACITY = 1 << 20;
    uint256 public constant RECORD_BYTES = 53;
    uint256 public constant WITHDRAW_BYTES = 56;
    uint256 public constant EPOCH = 1 days;
    uint256 public constant INCLUSION_WINDOW = 1 hours;
    uint256 public constant SOLO_WINDOW = 1 hours;
    uint256 internal constant PAY_GAS = 50_000;

    uint256 public immutable unit;
    PoolRecordHasher public immutable hasher;

    IPoolProofVerifier public verifier;
    /// Tree root: 8 KoalaBear limbs, limb i at bits [32i, 32i+32).
    uint256 public root;
    uint256 public leafCount;
    mapping(uint256 => bool) public nullifierUsed;
    bytes32[] public depositQueue;
    uint256 public depositHead;
    mapping(address => uint256) public owed;

    uint256 public maxBatchItems;
    uint256 public epochWithdrawCap;
    uint256 public tvlCap;
    mapping(uint256 => uint256) public withdrawnInEpoch;

    struct ExitRequest {
        uint256 nf;
        address requester;
        uint64 at;
    }

    ExitRequest[] public exitRequests;
    uint256 public exitHead;
    uint256 public exitBond;

    event VerifierSet(address indexed verifier);
    event CapsSet(uint256 maxBatchItems, uint256 epochWithdrawCap, uint256 tvlCap, uint256 exitBond);
    event Deposited(uint256 indexed queueIndex, uint256 amount, bytes32 leafHash);
    event BatchApplied(uint256 indexed leafStart, uint256 items, uint256 oldRoot, uint256 newRoot, bytes32 chainHash);
    event Withdrawn(uint256 indexed nf, address indexed recipient, uint256 value, address relayer, uint256 fee);
    event ExitRequested(uint256 indexed index, uint256 indexed nf, address requester);
    event ExitClosed(uint256 indexed index, bool included);
    event Owed(address indexed to, uint256 value);

    error BadValue();
    error OverCap();
    error BadBatch();
    error BadProofSize();
    error ProofRejected();
    error NullifierSpent(uint256 nf);
    error DepositMismatch(uint256 index);
    error FeeTooHigh();
    error ExitNotIncluded(uint256 nf);
    error BadCaps();
    error NothingOwed();
    error Reentrancy();

    uint256 private entered = 1;

    modifier nonReentrant() {
        if (entered != 1) revert Reentrancy();
        entered = 2;
        _;
        entered = 1;
    }

    constructor(address timelock_, address hasher_, uint256 unit_, uint256 emptyRoot_) Governed(timelock_) {
        if (hasher_ == address(0) || unit_ == 0) revert ZeroAddress();
        hasher = PoolRecordHasher(hasher_);
        unit = unit_;
        root = emptyRoot_;
        maxBatchItems = MAX_BATCH;
    }

    // ------------------------------------------------------------------ governance

    function setVerifier(address v) external onlyGoverned {
        if (v == address(0)) revert ZeroAddress();
        verifier = IPoolProofVerifier(v);
        emit VerifierSet(v);
    }

    function setCaps(uint256 maxBatchItems_, uint256 epochWithdrawCap_, uint256 tvlCap_, uint256 exitBond_)
        external
        onlyGoverned
    {
        if (maxBatchItems_ == 0 || maxBatchItems_ > MAX_BATCH || maxBatchItems_ & (maxBatchItems_ - 1) != 0) revert BadCaps();
        maxBatchItems = maxBatchItems_;
        epochWithdrawCap = epochWithdrawCap_;
        tvlCap = tvlCap_;
        exitBond = exitBond_;
        emit CapsSet(maxBatchItems_, epochWithdrawCap_, tvlCap_, exitBond_);
    }

    // ------------------------------------------------------------------ deposits

    /// Queue a note commitment; a later batch inserts it (deposit records must follow queue order).
    function deposit(uint256[8] calldata cm) external payable {
        if (msg.value % unit != 0) revert BadValue();
        uint256 amount = msg.value / unit;
        if (amount == 0 || amount > MAX_VALUE) revert BadValue();
        if (tvlCap != 0 && address(this).balance > tvlCap) revert OverCap();
        for (uint256 i = 0; i < 8; i++) {
            if (cm[i] >= P) revert BadValue();
        }
        bytes32 h = keccak256(abi.encodePacked(cm, amount));
        depositQueue.push(h);
        emit Deposited(depositQueue.length - 1, amount, h);
    }

    function pendingDeposits() external view returns (uint256) {
        return depositQueue.length - depositHead;
    }

    // ------------------------------------------------------------------ forced inclusion (escape hatch)

    function requestExit(uint256 nf) external payable {
        if (msg.value != exitBond) revert BadValue();
        exitRequests.push(ExitRequest(nf, msg.sender, uint64(block.timestamp)));
        emit ExitRequested(exitRequests.length - 1, nf, msg.sender);
    }

    // ------------------------------------------------------------------ batches

    function rootLimbs() public view returns (uint256[8] memory r) {
        for (uint256 i = 0; i < 8; i++) {
            r[i] = (root >> (32 * i)) & 0xffffffff;
        }
    }

    /// Permissionless: aggregators submit batches; a user can submit a solo batch (one item) the same way.
    // Slither still reports reentrancy-eth on the failed-payout credit to `owed`.
    // Payouts now run only after pool state is final, and submitBatch and claim
    // share this lock, so that callback cannot re-enter either function.
    // slither-disable-next-line reentrancy-eth
    function submitBatch(bytes calldata proof, uint256[8] calldata newRoot, bytes calldata recs, bytes calldata wds)
        external
        nonReentrant
    {
        if (recs.length % RECORD_BYTES != 0) revert BadBatch();
        uint256 n = recs.length / RECORD_BYTES;
        if (n == 0 || n > maxBatchItems || n & (n - 1) != 0) revert BadBatch();
        if (proof.length > MAX_PROOF_BYTES || proof.length == 0) revert BadProofSize();
        uint256 logN = 10;
        for (uint256 k = n; k > 1; k >>= 1) {
            logN++;
        }
        if (uint8(proof[0]) != logN) revert BadProofSize();
        uint256 leafStart = leafCount;
        if (leafStart + n > TREE_CAPACITY) revert BadBatch();

        uint256[8] memory chain = hasher.recordChain(recs, wds, address(this));
        uint256[25] memory pv;
        uint256 oldRoot = root;
        uint256 packed = 0;
        for (uint256 i = 0; i < 8; i++) {
            pv[i] = (oldRoot >> (32 * i)) & 0xffffffff;
            if (newRoot[i] >= P) revert BadBatch();
            pv[8 + i] = newRoot[i];
            packed |= newRoot[i] << (32 * i);
            pv[17 + i] = chain[i];
        }
        pv[16] = leafStart;
        if (!verifier.verifyBatch(proof, pv)) revert ProofRejected();

        root = packed;
        leafCount = leafStart + n;
        _applyRecords(recs, wds);
        _checkExits();
        emit BatchApplied(leafStart, n, oldRoot, packed, keccak256(abi.encode(chain)));
    }

    function _applyRecords(bytes calldata recs, bytes calldata wds) internal {
        uint256 n = recs.length / RECORD_BYTES;
        uint256 w = 0;
        uint256 head = depositHead;
        uint256 epoch = block.timestamp / EPOCH;
        // Pay only after every record is applied, so a recipient callback cannot
        // re-enter while depositHead, nullifiers, or the epoch total are still stale.
        address[] memory payTo = new address[](MAX_BATCH * 2);
        uint256[] memory payAmt = new uint256[](MAX_BATCH * 2);
        uint256 payCount = 0;
        for (uint256 j = 0; j < n; j++) {
            uint256 o = j * RECORD_BYTES;
            uint256 amount = uint32(bytes4(recs[o + 1:o + 5]));
            if (uint8(recs[o]) == 1) {
                if (amount == 0) continue; // padding
                // slither-disable-next-line uninitialized-local
                uint256[8] memory cm;
                for (uint256 i = 0; i < 8; i++) {
                    cm[i] = uint32(bytes4(recs[o + 21 + 4 * i:o + 25 + 4 * i]));
                }
                if (head >= depositQueue.length || depositQueue[head] != keccak256(abi.encodePacked(cm, amount))) {
                    revert DepositMismatch(head);
                }
                head++;
                depositHead = head;
                continue;
            }
            uint256 nf = uint256(uint128(bytes16(recs[o + 5:o + 21])));
            if (nullifierUsed[nf]) revert NullifierSpent(nf);
            nullifierUsed[nf] = true;
            uint256 q = w * WITHDRAW_BYTES;
            w++;
            address recipient = address(bytes20(wds[q:q + 20]));
            address relayer = address(bytes20(wds[q + 20:q + 40]));
            uint256 fee = uint128(bytes16(wds[q + 40:q + 56]));
            uint256 value = amount * unit;
            if (fee > value) revert FeeTooHigh();
            if (epochWithdrawCap != 0) {
                uint256 used = withdrawnInEpoch[epoch] + value;
                if (used > epochWithdrawCap) revert OverCap();
                withdrawnInEpoch[epoch] = used;
            }
            payTo[payCount] = recipient;
            payAmt[payCount] = value - fee;
            payCount++;
            payTo[payCount] = relayer;
            payAmt[payCount] = fee;
            payCount++;
            emit Withdrawn(nf, recipient, value - fee, relayer, fee);
        }
        depositHead = head;
        for (uint256 i = 0; i < payCount; i++) {
            _pay(payTo[i], payAmt[i]);
        }
    }

    /// Close satisfied or expired exit requests at the head of the queue; while the head request is overdue and
    /// inside its solo window, a batch must include it.
    function _checkExits() internal {
        uint256 h = exitHead;
        uint256 pending = exitRequests.length - h;
        address[] memory refundTo = new address[](pending);
        uint256 refundCount = 0;
        while (h < exitRequests.length) {
            ExitRequest memory r = exitRequests[h];
            if (nullifierUsed[r.nf]) {
                refundTo[refundCount] = r.requester;
                refundCount++;
                emit ExitClosed(h, true);
                h++;
                continue;
            }
            uint256 due = uint256(r.at) + INCLUSION_WINDOW;
            if (block.timestamp <= due) break;
            if (block.timestamp <= due + SOLO_WINDOW) revert ExitNotIncluded(r.nf);
            emit ExitClosed(h, false); // expired: bond stays in the pool
            h++;
        }
        exitHead = h;
        for (uint256 i = 0; i < refundCount; i++) {
            _pay(refundTo[i], exitBond);
        }
    }

    function _pay(address to, uint256 value) internal {
        if (value == 0) return;
        (bool ok,) = to.call{value: value, gas: PAY_GAS}("");
        if (!ok) {
            owed[to] += value;
            emit Owed(to, value);
        }
    }

    function claim() external nonReentrant {
        uint256 v = owed[msg.sender];
        if (v == 0) revert NothingOwed();
        owed[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: v}("");
        if (!ok) revert NothingOwed();
    }
}
