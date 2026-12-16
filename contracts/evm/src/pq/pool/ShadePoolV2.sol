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
/// - Deposit queue: the circuit inserts cm_out = Poseidon2(note), so a commitment with no opening can never be
///   proved. The owner can cancel for a full refund. Once a queued deposit is older than DEPOSIT_TTL, a batch
///   refunds it when the next deposit record does not match, and anyone can refund an expired prefix. Later
///   deposits are not stuck behind it. The pending queue is capped so one batch can skip a full prefix.
/// - Solo escape hatch: batch submission is permissionless (a user can prove and submit a batch of one), and a
///   bonded forced-inclusion queue makes aggregators include a requested nullifier or let the requester's solo
///   batch through. The nullifier must be one the record encoding can store, and the bond cannot be zero. A
///   canonical nullifier that is never spent can still pause batches for one hour; the bond is the price.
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
    /// Age after which an unopened queued deposit can be refunded instead of blocking the queue.
    uint256 public constant DEPOSIT_TTL = 1 days;
    /// Pending deposits (queue length minus head). A batch has to be able to skip a junk prefix in one tx.
    uint256 public constant MAX_PENDING_DEPOSITS = 64;
    /// Floor for requestExit. The testnet deploy uses this value. Governance can raise it, not zero it.
    uint256 public constant MIN_EXIT_BOND = 0.00001 ether;
    uint256 internal constant PAY_GAS = 50_000;

    uint256 public immutable unit;
    PoolRecordHasher public immutable hasher;

    IPoolProofVerifier public verifier;
    /// Tree root: 8 KoalaBear limbs, limb i at bits [32i, 32i+32).
    uint256 public root;
    uint256 public leafCount;
    mapping(uint256 => bool) public nullifierUsed;

    struct QueuedDeposit {
        address owner;
        uint96 amount;
        uint64 queuedAt;
        bool open;
        bytes32 commitment;
    }

    QueuedDeposit[] public depositQueue;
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
        uint256 bond;
    }

    ExitRequest[] public exitRequests;
    uint256 public exitHead;
    uint256 public exitBond;

    event VerifierSet(address indexed verifier);
    event CapsSet(uint256 maxBatchItems, uint256 epochWithdrawCap, uint256 tvlCap, uint256 exitBond);
    event Deposited(uint256 indexed queueIndex, address indexed owner, uint256 amount, bytes32 leafHash);
    event DepositCancelled(uint256 indexed queueIndex, address indexed owner, uint256 value);
    event DepositExpired(uint256 indexed queueIndex, address indexed owner, uint256 value);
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
    error BadNullifier();
    error DepositClosed();
    error NotDepositOwner();
    error QueueFull();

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
        exitBond = MIN_EXIT_BOND;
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
        if (maxBatchItems_ == 0 || maxBatchItems_ > MAX_BATCH || maxBatchItems_ & (maxBatchItems_ - 1) != 0) {
            revert BadCaps();
        }
        if (exitBond_ < MIN_EXIT_BOND) revert BadCaps();
        maxBatchItems = maxBatchItems_;
        epochWithdrawCap = epochWithdrawCap_;
        tvlCap = tvlCap_;
        exitBond = exitBond_;
        emit CapsSet(maxBatchItems_, epochWithdrawCap_, tvlCap_, exitBond_);
    }

    // ------------------------------------------------------------------ deposits

    /// Queue a note commitment. A later batch inserts it in queue order. The opening is not published here;
    /// the circuit recomputes the commitment from the note, so this hash is not checked until a proof opens it.
    function deposit(uint256[8] calldata cm) external payable {
        if (msg.value % unit != 0) revert BadValue();
        uint256 amount = msg.value / unit;
        if (amount == 0 || amount > MAX_VALUE) revert BadValue();
        if (tvlCap != 0 && address(this).balance > tvlCap) revert OverCap();
        for (uint256 i = 0; i < 8; i++) {
            if (cm[i] >= P) revert BadValue();
        }
        _setHead(depositHead);
        if (depositQueue.length - depositHead >= MAX_PENDING_DEPOSITS) revert QueueFull();
        bytes32 h = keccak256(abi.encodePacked(cm, amount));
        depositQueue.push(
            QueuedDeposit({
                owner: msg.sender, amount: uint96(amount), queuedAt: uint64(block.timestamp), open: true, commitment: h
            })
        );
        emit Deposited(depositQueue.length - 1, msg.sender, amount, h);
    }

    /// Owner takes their deposit back before a batch inserts it. Later deposits stay in place.
    // The owed credit in _pay is the same guarded payout as submitBatch.
    // slither-disable-next-line reentrancy-eth
    function cancelDeposit(uint256 index) external nonReentrant {
        if (index < depositHead || index >= depositQueue.length || !depositQueue[index].open) revert DepositClosed();
        if (depositQueue[index].owner != msg.sender) revert NotDepositOwner();
        (address owner, uint256 value) = _closeDeposit(index);
        _setHead(depositHead);
        emit DepositCancelled(index, owner, value);
        _pay(owner, value);
    }

    /// Refund up to maxCount expired deposits from the head and stop at the first deposit still inside DEPOSIT_TTL.
    /// A deposit a proof can still open is left alone until that age, then either a batch inserts it or this returns
    /// the wei to the address that queued it.
    // The owed credit in _pay is the same guarded payout as submitBatch.
    // slither-disable-next-line reentrancy-eth
    function clearExpiredDeposits(uint256 maxCount) external nonReentrant {
        if (maxCount > MAX_PENDING_DEPOSITS) maxCount = MAX_PENDING_DEPOSITS;
        address[] memory to = new address[](maxCount);
        uint256[] memory amt = new uint256[](maxCount);
        uint256 n = 0;
        uint256 head = depositHead;
        uint256 end = depositQueue.length;
        while (n < maxCount && head < end) {
            QueuedDeposit storage d = depositQueue[head];
            if (!d.open) {
                head++;
                continue;
            }
            if (block.timestamp < uint256(d.queuedAt) + DEPOSIT_TTL) break;
            (address owner, uint256 value) = _closeDeposit(head);
            to[n] = owner;
            amt[n] = value;
            emit DepositExpired(head, owner, value);
            n++;
            head++;
        }
        _setHead(head);
        for (uint256 i = 0; i < n; i++) {
            _pay(to[i], amt[i]);
        }
    }

    function pendingDeposits() external view returns (uint256) {
        return depositQueue.length - depositHead;
    }

    // ------------------------------------------------------------------ forced inclusion (escape hatch)

    /// Bond a nullifier for forced inclusion. nf must be the uint256 form of four canonical KoalaBear limbs,
    /// the same 16 bytes a spend record stores. Anything wider can never be marked used.
    function requestExit(uint256 nf) external payable {
        if (msg.value != exitBond) revert BadValue();
        if (!_canonicalNullifier(nf)) revert BadNullifier();
        exitRequests.push(ExitRequest({nf: nf, requester: msg.sender, at: uint64(block.timestamp), bond: msg.value}));
        emit ExitRequested(exitRequests.length - 1, nf, msg.sender);
    }

    /// Record nullifiers are the 16 bytes after the flag: four big-endian u32 limbs, each < P.
    function _canonicalNullifier(uint256 nf) internal pure returns (bool) {
        if (nf >= 1 << 128) return false;
        for (uint256 i = 0; i < 4; i++) {
            if (((nf >> (96 - 32 * i)) & 0xffffffff) >= P) return false;
        }
        return true;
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

    // Pay only after every record is applied. Slither still reports reentrancy-eth on the
    // owed credit inside _pay; submitBatch holds the lock and the queue writes finish first.
    // slither-disable-next-line reentrancy-eth
    function _applyRecords(bytes calldata recs, bytes calldata wds) internal {
        uint256 n = recs.length / RECORD_BYTES;
        uint256 w = 0;
        uint256 head = depositHead;
        uint256 epoch = block.timestamp / EPOCH;
        address[] memory payTo = new address[](MAX_BATCH * 2 + MAX_PENDING_DEPOSITS);
        uint256[] memory payAmt = new uint256[](MAX_BATCH * 2 + MAX_PENDING_DEPOSITS);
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
                bytes32 expect = keccak256(abi.encodePacked(cm, amount));
                while (true) {
                    if (head >= depositQueue.length) revert DepositMismatch(head);
                    QueuedDeposit storage queued = depositQueue[head];
                    if (!queued.open) {
                        head++;
                        continue;
                    }
                    if (queued.commitment == expect) {
                        queued.open = false;
                        head++;
                        break;
                    }
                    // A fresh deposit that this record does not open still blocks. An old one is refunded
                    // and the record is tried against the next queue entry, so a junk head cannot stall the rest.
                    if (block.timestamp < uint256(queued.queuedAt) + DEPOSIT_TTL) revert DepositMismatch(head);
                    (address expiredOwner, uint256 expiredValue) = _closeDeposit(head);
                    emit DepositExpired(head, expiredOwner, expiredValue);
                    payTo[payCount] = expiredOwner;
                    payAmt[payCount] = expiredValue;
                    payCount++;
                    head++;
                }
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
        _setHead(head);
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
        uint256[] memory refundAmt = new uint256[](pending);
        uint256 refundCount = 0;
        while (h < exitRequests.length) {
            ExitRequest memory r = exitRequests[h];
            if (nullifierUsed[r.nf]) {
                refundTo[refundCount] = r.requester;
                refundAmt[refundCount] = r.bond;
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
            _pay(refundTo[i], refundAmt[i]);
        }
    }

    /// Moves the queue head to `head`, then past any already-closed entries. One storage write.
    function _setHead(uint256 head) internal {
        uint256 n = depositQueue.length;
        while (head < n && !depositQueue[head].open) head++;
        depositHead = head;
    }

    /// Clears the slot. The caller refunds `value` after every queue write in the transaction.
    function _closeDeposit(uint256 index) internal returns (address owner, uint256 value) {
        QueuedDeposit storage d = depositQueue[index];
        owner = d.owner;
        value = uint256(d.amount) * unit;
        d.open = false;
        d.amount = 0;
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
