// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Governed} from "../../shadr/Governed.sol";
import {IPoolProofVerifier} from "./PoolStarkVerifier.sol";
import {PoolRecordHasher} from "./PoolRecordHasher.sol";

/// @title ShadePoolV2 (testnet)
/// @notice Hash-only, batched shielded pool verified by a post-quantum STARK (pool-v2 circuit).
/// Testnet only, unaudited.
///
/// Asset scope is this deployment, not a new circuit limb. `asset == address(0)` custodies native ETH.
/// Any other address is the only ERC-20 this pool custodies (testnet USDC, SHADR, or another token).
/// One pool per asset keeps that asset's anonymity set separate and leaves the STARK AIR, the 25 public
/// inputs and PoolRecordHasher unchanged. A withdrawal's record chain commits
/// `keccak(chainid, pool, recipient, relayer, fee)`, so a proof that pays this pool cannot pay another
/// pool's asset. Deposit records carry a zero ext and do not pay; they only open a queue entry this pool
/// already funded in its own asset.
///
/// - One proof per batch: membership, Lamport-signed spends, balance, range checks and the note-tree append are
///   all inside the proof; the contract checks the old root, the leaf position, the record chain, nullifiers,
///   the deposit queue and the ext binding (recipient, relayer, fee) and pays this pool's asset.
/// - Verifier slot: swappable only by the governance timelock (14-day delay) after initialization, so the Stylus
///   verifier can replace the Solidity one once Stylus activations reopen.
/// - Per-pool caps: batch size (proof size stays under the 128 KiB txpool limit), per-epoch withdrawals, TVL.
///   Epoch and TVL caps are in this asset's base units (wei for ETH). `unit` scales a circuit amount
///   (below 2^28) into those units, so 6-decimal USDC and 18-decimal SHADR or ETH do not share a cap.
///   The exit bond is always native ETH, including on a token pool, and is not part of token liability.
/// - Deposit queue: the circuit inserts cm_out = Poseidon2(note), so a commitment with no opening can never be
///   proved. Occupying a slot requires an ETH deposit bond (MIN_DEPOSIT_BOND, governance may raise it). The owner
///   can cancel for the note and that bond. Once a queued deposit is older than DEPOSIT_TTL, a batch refunds the
///   note when the next deposit record does not match, and anyone can refund an expired prefix. The bond is then
///   kept by the pool, and that address cannot queue again until depositNotBefore. A junk prefix cannot be
///   refreshed in place. Later deposits are not stuck behind an expired prefix. The pending queue is capped so
///   one batch can skip a full prefix.
/// - Token rails: pulls and payouts accept a missing bool or a true bool, reject a false bool, and require the
///   pool's balance to change by exactly the declared amount and the recipient's balance to rise by that amount.
///   A shortfall against `tokenLiability` freezes token flows instead of paying one note with another's tokens.
///   The deposit bond is native ETH on a token pool as well, and is not part of tokenLiability.
/// - Solo escape hatch: batch submission is permissionless (a user can prove and submit a batch of one), and a
///   bonded forced-inclusion queue makes aggregators include a requested nullifier or open a solo window. Only
///   one request is live at a time. After an unfulfilled solo window, EXIT_REQUEST_COOLDOWN must elapse before
///   another requestExit. submitBatch is not gated by that cooldown, so a user can still submit their own batch.
///   The nullifier must be one the record encoding can store, and neither bond can be zero.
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
    /// Floor for the ETH bond that occupies one deposit-queue slot. Governance can raise it, not zero it.
    uint256 public constant MIN_DEPOSIT_BOND = 0.00001 ether;
    /// After an unfulfilled exit's solo window, requestExit waits this long. Measured from the end of that window.
    uint256 public constant EXIT_REQUEST_COOLDOWN = 12 hours;
    uint256 internal constant PAY_GAS = 50_000;

    uint256 public immutable unit;
    /// address(0) is native ETH. Any other value is the only ERC-20 this pool custodies.
    address public immutable asset;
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
        /// ETH posted with this deposit. Returned on insert and on owner cancel. Kept on TTL expiry.
        uint256 bond;
        bytes32 commitment;
    }

    QueuedDeposit[] public depositQueue;
    uint256 public depositHead;
    mapping(address => uint256) public owed;
    /// Failed exit-bond refunds on a token pool. Native pools use `owed` for every ETH payout.
    mapping(address => uint256) public owedEth;
    /// ERC-20 base units still owed: queued deposits, notes in the tree, and claimable token payouts.
    /// Native pools leave this at 0. Exit-bond ETH and deposit-bond ETH are not included. A balance below this
    /// freezes token flows.
    uint256 public tokenLiability;
    /// ETH required, on top of the note, to occupy a queue slot. Set to MIN_DEPOSIT_BOND in the constructor.
    uint256 public depositBond;
    /// Earliest time this address may queue another deposit. Set on cancel and on unopened expiry.
    mapping(address => uint64) public depositNotBefore;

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
    /// requestExit reverts while block.timestamp is below this. An unfulfilled expiry sets it. Inclusion clears it.
    uint256 public nextExitAt;

    event VerifierSet(address indexed verifier);
    event CapsSet(uint256 maxBatchItems, uint256 epochWithdrawCap, uint256 tvlCap, uint256 exitBond);
    event DepositBondSet(uint256 depositBond);
    event DepositBondForfeited(uint256 indexed queueIndex, address indexed owner, uint256 bond);
    event Deposited(uint256 indexed queueIndex, address indexed owner, uint256 amount, bytes32 leafHash);
    event DepositCancelled(uint256 indexed queueIndex, address indexed owner, uint256 value);
    event DepositExpired(uint256 indexed queueIndex, address indexed owner, uint256 value);
    event BatchApplied(uint256 indexed leafStart, uint256 items, uint256 oldRoot, uint256 newRoot, bytes32 chainHash);
    event Withdrawn(uint256 indexed nf, address indexed recipient, uint256 value, address relayer, uint256 fee);
    event ExitRequested(uint256 indexed index, uint256 indexed nf, address requester);
    event ExitClosed(uint256 indexed index, bool included);
    event Owed(address indexed to, uint256 value);
    event OwedEth(address indexed to, uint256 value);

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
    error DepositCooldown();
    error ExitPending();
    error ExitCooldown();
    error WrongAsset();
    error EthNotAccepted();
    error FeeOnTransfer();
    error TransferFailed();
    error Insolvent();

    uint256 private entered = 1;

    modifier nonReentrant() {
        if (entered != 1) revert Reentrancy();
        entered = 2;
        _;
        entered = 1;
    }

    constructor(address timelock_, address hasher_, uint256 unit_, uint256 emptyRoot_, address asset_)
        Governed(timelock_)
    {
        if (hasher_ == address(0) || unit_ == 0) revert ZeroAddress();
        // A full tree plus a full pending queue of max notes must fit in one uint256 liability sum.
        if (unit_ > type(uint256).max / MAX_VALUE / (TREE_CAPACITY + MAX_PENDING_DEPOSITS)) revert BadValue();
        if (asset_ != address(0) && asset_.code.length == 0) revert WrongAsset();
        hasher = PoolRecordHasher(hasher_);
        unit = unit_;
        asset = asset_;
        root = emptyRoot_;
        maxBatchItems = MAX_BATCH;
        exitBond = MIN_EXIT_BOND;
        depositBond = MIN_DEPOSIT_BOND;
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

    /// Raise the deposit-queue bond. Already queued deposits keep the bond they posted.
    function setDepositBond(uint256 depositBond_) external onlyGoverned {
        if (depositBond_ < MIN_DEPOSIT_BOND) revert BadCaps();
        depositBond = depositBond_;
        emit DepositBondSet(depositBond_);
    }

    // ------------------------------------------------------------------ deposits

    /// Queue a note commitment funded with native ETH. `msg.value` is the note plus `depositBond`. A later batch
    /// inserts it in queue order. The opening is not published here; the circuit recomputes the commitment from
    /// the note, so this hash is not checked until a proof opens it. Token pools reject this entrypoint.
    function deposit(uint256[8] calldata cm) external payable {
        if (asset != address(0)) revert WrongAsset();
        uint256 bond = depositBond;
        if (msg.value <= bond) revert BadValue();
        uint256 noteValue = msg.value - bond;
        if (noteValue % unit != 0) revert BadValue();
        uint256 amount = noteValue / unit;
        if (amount == 0 || amount > MAX_VALUE) revert BadValue();
        // The bond is not shielded value. Forfeited bonds left from earlier expiries still sit in the balance,
        // the same way an expired exit bond does.
        if (tvlCap != 0 && address(this).balance - bond > tvlCap) revert OverCap();
        _queue(cm, amount, bond);
    }

    /// Queue a note commitment funded with this pool's ERC-20. `amount` is base units and must be an exact
    /// multiple of `unit`. `msg.value` must be exactly `depositBond` (native ETH, not the shielded token).
    /// The token balance must rise by `amount`; fee-on-transfer and rebasing tokens revert.
    // State is written before the pull. A reverting token undoes the queue write. The lock stops the token
    // from opening a second deposit in the callback. Slither does not treat that lock as a guard.
    // slither-disable-next-line reentrancy-benign,reentrancy-no-eth
    function depositToken(uint256[8] calldata cm, uint256 amount) external payable nonReentrant {
        if (asset == address(0)) revert WrongAsset();
        if (msg.value != depositBond) revert EthNotAccepted();
        if (amount % unit != 0) revert BadValue();
        uint256 units = amount / unit;
        if (units == 0 || units > MAX_VALUE) revert BadValue();
        uint256 before = _balanceOf(asset, address(this));
        if (before < tokenLiability) revert Insolvent();
        if (tvlCap != 0 && (amount > tvlCap || before > tvlCap - amount)) revert OverCap();
        tokenLiability += amount;
        _queue(cm, units, msg.value);
        if (!_transferFrom(asset, msg.sender, address(this), amount)) revert TransferFailed();
        uint256 afterBal = _balanceOf(asset, address(this));
        if (afterBal < before || afterBal - before != amount) revert FeeOnTransfer();
    }

    /// `amount` is circuit units (base units divided by `unit`), which is what the record and the queue hash use.
    /// The bound is checked here, next to the uint96 store, so a caller cannot truncate a wider value.
    function _queue(uint256[8] calldata cm, uint256 amount, uint256 bond) internal {
        if (amount == 0 || amount > MAX_VALUE) revert BadValue();
        if (block.timestamp < depositNotBefore[msg.sender]) revert DepositCooldown();
        for (uint256 i = 0; i < 8; i++) {
            if (cm[i] >= P) revert BadValue();
        }
        _setHead(depositHead);
        if (depositQueue.length - depositHead >= MAX_PENDING_DEPOSITS) revert QueueFull();
        bytes32 h = keccak256(abi.encodePacked(cm, amount));
        depositQueue.push(
            QueuedDeposit({
                owner: msg.sender,
                amount: uint96(amount),
                queuedAt: uint64(block.timestamp),
                open: true,
                bond: bond,
                commitment: h
            })
        );
        emit Deposited(depositQueue.length - 1, msg.sender, amount, h);
    }

    /// Owner takes their note and deposit bond back before a batch inserts it. Later deposits stay in place.
    /// The address cannot queue again until this deposit's original TTL, so a cancel cannot refresh the slot.
    // The owed credit in _pay is the same guarded payout as submitBatch.
    // slither-disable-next-line reentrancy-eth
    function cancelDeposit(uint256 index) external nonReentrant {
        if (index < depositHead || index >= depositQueue.length || !depositQueue[index].open) revert DepositClosed();
        if (depositQueue[index].owner != msg.sender) revert NotDepositOwner();
        uint64 until = uint64(uint256(depositQueue[index].queuedAt) + DEPOSIT_TTL);
        (address owner, uint256 value, uint256 bond) = _closeDeposit(index);
        _armDepositCooldown(owner, until);
        _setHead(depositHead);
        emit DepositCancelled(index, owner, value);
        _pay(owner, value);
        _refundBond(owner, bond);
    }

    /// Refund up to maxCount expired notes from the head and stop at the first deposit still inside DEPOSIT_TTL.
    /// The deposit bond is not returned. A deposit a proof can still open is left alone until that age, then either
    /// a batch inserts it or this returns the note to the address that queued it.
    // The owed credit in _pay is the same guarded payout as submitBatch.
    // slither-disable-next-line reentrancy-eth
    function clearExpiredDeposits(uint256 maxCount) external nonReentrant {
        if (maxCount > MAX_PENDING_DEPOSITS) maxCount = MAX_PENDING_DEPOSITS;
        address[] memory to = new address[](maxCount);
        uint256[] memory amt = new uint256[](maxCount);
        uint256 n = 0;
        uint256 head = depositHead;
        uint256 end = depositQueue.length;
        uint64 cooldownUntil = uint64(block.timestamp + DEPOSIT_TTL);
        while (n < maxCount && head < end) {
            QueuedDeposit storage d = depositQueue[head];
            if (!d.open) {
                head++;
                continue;
            }
            if (block.timestamp < uint256(d.queuedAt) + DEPOSIT_TTL) break;
            (address owner, uint256 value, uint256 bond) = _closeDeposit(head);
            _armDepositCooldown(owner, cooldownUntil);
            to[n] = owner;
            amt[n] = value;
            emit DepositExpired(head, owner, value);
            if (bond != 0) emit DepositBondForfeited(head, owner, bond);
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
    /// the same 16 bytes a spend record stores. Anything wider can never be marked used. A second request is
    /// rejected while one is still inside its inclusion or solo window, and for EXIT_REQUEST_COOLDOWN after an
    /// unfulfilled window ends. Submitting a batch does not wait on that cooldown.
    function requestExit(uint256 nf) external payable nonReentrant {
        if (msg.value != exitBond) revert BadValue();
        if (!_canonicalNullifier(nf)) revert BadNullifier();
        _retireExpiredExits();
        if (exitHead < exitRequests.length) revert ExitPending();
        if (block.timestamp < nextExitAt) revert ExitCooldown();
        exitRequests.push(ExitRequest({nf: nf, requester: msg.sender, at: uint64(block.timestamp), bond: msg.value}));
        emit ExitRequested(exitRequests.length - 1, nf, msg.sender);
    }

    /// Drop head requests whose solo window has already ended. The bond stays here. This function does not send
    /// ETH; a batch refunds a bond only when the nullifier was spent.
    function _retireExpiredExits() internal {
        while (exitHead < exitRequests.length) {
            ExitRequest memory r = exitRequests[exitHead];
            if (nullifierUsed[r.nf]) break;
            uint256 soloEnd = uint256(r.at) + INCLUSION_WINDOW + SOLO_WINDOW;
            if (block.timestamp <= soloEnd) break;
            emit ExitClosed(exitHead, false);
            exitHead++;
            _armExitCooldown(soloEnd + EXIT_REQUEST_COOLDOWN);
        }
    }

    function _armExitCooldown(uint256 until) internal {
        if (until > nextExitAt) nextExitAt = until;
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
        address[] memory bondTo = new address[](n);
        uint256[] memory bondAmt = new uint256[](n);
        uint256 bondCount = 0;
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
                        address owner = queued.owner;
                        uint256 locked = queued.bond;
                        queued.open = false;
                        queued.bond = 0;
                        head++;
                        if (locked != 0) {
                            bondTo[bondCount] = owner;
                            bondAmt[bondCount] = locked;
                            bondCount++;
                        }
                        break;
                    }
                    // A fresh deposit that this record does not open still blocks. An old one is refunded
                    // and the record is tried against the next queue entry, so a junk head cannot stall the rest.
                    // The note comes back. The deposit bond stays, and that address cannot refill the slot yet.
                    if (block.timestamp < uint256(queued.queuedAt) + DEPOSIT_TTL) revert DepositMismatch(head);
                    (address expiredOwner, uint256 expiredValue, uint256 expiredBond) = _closeDeposit(head);
                    _armDepositCooldown(expiredOwner, uint64(block.timestamp + DEPOSIT_TTL));
                    emit DepositExpired(head, expiredOwner, expiredValue);
                    if (expiredBond != 0) emit DepositBondForfeited(head, expiredOwner, expiredBond);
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
        for (uint256 i = 0; i < bondCount; i++) {
            _refundBond(bondTo[i], bondAmt[i]);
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
                nextExitAt = 0;
                h++;
                continue;
            }
            uint256 due = uint256(r.at) + INCLUSION_WINDOW;
            if (block.timestamp <= due) break;
            if (block.timestamp <= due + SOLO_WINDOW) revert ExitNotIncluded(r.nf);
            emit ExitClosed(h, false); // expired: bond stays in the pool
            _armExitCooldown(due + SOLO_WINDOW + EXIT_REQUEST_COOLDOWN);
            h++;
        }
        exitHead = h;
        for (uint256 i = 0; i < refundCount; i++) {
            _refundBond(refundTo[i], refundAmt[i]);
        }
    }

    /// Moves the queue head to `head`, then past any already-closed entries. One storage write.
    function _setHead(uint256 head) internal {
        uint256 n = depositQueue.length;
        while (head < n && !depositQueue[head].open) head++;
        depositHead = head;
    }

    /// Clears the slot and returns the note value and the deposit bond. The caller refunds the note after every
    /// queue write in the transaction. The bond is returned only on owner cancel and on insertion.
    function _closeDeposit(uint256 index) internal returns (address owner, uint256 value, uint256 bond) {
        QueuedDeposit storage d = depositQueue[index];
        owner = d.owner;
        value = uint256(d.amount) * unit;
        bond = d.bond;
        d.open = false;
        d.amount = 0;
        d.bond = 0;
    }

    function _armDepositCooldown(address owner, uint64 until) internal {
        if (until > depositNotBefore[owner]) depositNotBefore[owner] = until;
    }

    /// Pays this pool's asset. A failed send credits `owed` and leaves the funds here. Token sends have no
    /// 50k stipend: a normal ERC-20 transfer already costs about that much, and the lock plus the exact-delta
    /// check are what stop a callback from moving someone else's funds.
    function _pay(address to, uint256 value) internal {
        if (value == 0) return;
        if (asset == address(0)) {
            (bool ok,) = to.call{value: value, gas: PAY_GAS}("");
            if (!ok) {
                owed[to] += value;
                emit Owed(to, value);
            }
            return;
        }
        _moveToken(to, value, true);
    }

    /// Exit bonds are native ETH on every pool. Token pools account a failed bond refund in `owedEth`, so it
    /// cannot be claimed as the shielded token.
    function _refundBond(address to, uint256 value) internal {
        if (asset == address(0)) _pay(to, value);
        else _payEth(to, value);
    }

    function _payEth(address to, uint256 value) internal {
        if (value == 0) return;
        (bool ok,) = to.call{value: value, gas: PAY_GAS}("");
        if (!ok) {
            owedEth[to] += value;
            emit OwedEth(to, value);
        }
    }

    function claim() external nonReentrant {
        uint256 v = owed[msg.sender];
        if (v == 0) revert NothingOwed();
        owed[msg.sender] = 0;
        if (asset == address(0)) {
            (bool ok,) = msg.sender.call{value: v}("");
            if (!ok) revert NothingOwed();
            return;
        }
        _moveToken(msg.sender, v, false);
    }

    /// Claim a failed exit-bond refund. Native pools keep bond refunds in `owed` and reject this entrypoint.
    function claimEth() external nonReentrant {
        if (asset == address(0)) revert WrongAsset();
        uint256 v = owedEth[msg.sender];
        if (v == 0) revert NothingOwed();
        owedEth[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: v}("");
        if (!ok) revert NothingOwed();
    }

    /// Moves `value` base units to `to`. A false or reverting call credits `owed` when `creditOnFail` is set
    /// and the balances did not change. Any other delta reverts the batch, so a fee-on-transfer token cannot
    /// leave the pool short. Liability drops only after an exact transfer.
    function _moveToken(address to, uint256 value, bool creditOnFail) internal {
        if (value > tokenLiability) revert Insolvent();
        uint256 poolBefore = _balanceOf(asset, address(this));
        if (poolBefore < tokenLiability) revert Insolvent();
        uint256 recvBefore = _balanceOf(asset, to);
        bool ok = _transfer(asset, to, value);
        uint256 poolAfter = _balanceOf(asset, address(this));
        uint256 recvAfter = _balanceOf(asset, to);
        if (!ok) {
            if (poolAfter != poolBefore || recvAfter != recvBefore) revert FeeOnTransfer();
            if (!creditOnFail) revert TransferFailed();
            owed[to] += value;
            emit Owed(to, value);
            return;
        }
        if (poolBefore < value || poolBefore - value != poolAfter) revert FeeOnTransfer();
        if (recvAfter < recvBefore || recvAfter - recvBefore != value) revert FeeOnTransfer();
        tokenLiability -= value;
    }

    /// True when the call succeeds and the return is empty (non-standard ERC-20) or a canonical `true` bool.
    /// A false bool, a short return, or a revert is failure. At most 32 bytes of returndata are copied.
    function _transfer(address token, address to, uint256 amount) internal returns (bool) {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), to)
            mstore(add(p, 36), amount)
            let out := add(p, 96)
            mstore(0x40, add(out, 32))
            success := call(gas(), token, 0, p, 68, out, 32)
            size := returndatasize()
            word := mload(out)
        }
        return _tokenReturnedTrue(success, size, word);
    }

    function _transferFrom(address token, address from, address to, uint256 amount) internal returns (bool) {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), from)
            mstore(add(p, 36), to)
            mstore(add(p, 68), amount)
            let out := add(p, 128)
            mstore(0x40, add(out, 32))
            success := call(gas(), token, 0, p, 100, out, 32)
            size := returndatasize()
            word := mload(out)
        }
        return _tokenReturnedTrue(success, size, word);
    }

    function _tokenReturnedTrue(bool success, uint256 size, uint256 word) internal pure returns (bool) {
        if (!success) return false;
        if (size == 0) return true;
        return size >= 32 && word == 1;
    }

    function _balanceOf(address token, address who) internal view returns (uint256 bal) {
        bool ok;
        uint256 size;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, 0x70a0823100000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), who)
            let out := add(p, 64)
            mstore(0x40, add(out, 32))
            ok := staticcall(gas(), token, p, 36, out, 32)
            size := returndatasize()
            bal := mload(out)
        }
        if (!ok || size < 32) revert TransferFailed();
    }
}
