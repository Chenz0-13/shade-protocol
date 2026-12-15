// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoseidonT7} from "../PoseidonT7.sol";
import {Governed} from "./Governed.sol";
import {PoseidonTrees} from "./PoseidonTrees.sol";
import {ShadrMath} from "./ShadrMath.sol";
import {IShadrToken, IFeeRouter} from "./interfaces/IShadr.sol";

/// @title CoverLedger
/// @notice Proof of Cover v2 epoch accounting, per pool, with no price oracle.
///
/// Cover units  U = sum(min(v_dep, vcap) / vcap) - sum(w / vcap)      (WAD units)
/// Mature cover H(e) = min{ U(k) : e - W <= k <= e }, need = max(0, 1 - H / H*)
///              U(k) is the lowest value U reached during epoch k, so a deposit counts from the next
///              epoch and an in-epoch withdraw-and-redeposit still lowers H.
/// Fee rail     AccF(e) = sum_k B(k) / TVL(k), where B is the cover share the FeeRouter booked
/// Emission rail E(e) = lambda * max(0, min(H(e), H*) - HWM(e-1)), streamed over V epochs,
///               capped per year and paid from the funded growth reserve
/// Credit for a note of value v that matured at s+M: v * (Acc(b) - Acc(max(a, s+M)))  (proved in cover_accrue)
///
/// The ledger holds the SHADR growth reserve, closes weekly epochs, appends (epoch, AccF, AccE) leaves
/// to a per-pool Poseidon epoch tree for the circuits, and enforces that fixed-denomination redemptions
/// never exceed what each rail released. Unredeemed credit expires after 26 epochs and is burned.
contract CoverLedger is Governed, PoseidonTrees {
    uint256 internal constant WAD = 1e18;
    uint256 public constant EPOCH = 1 weeks;
    uint256 public constant EPOCHS_PER_YEAR = 52;
    uint256 public constant EXPIRY_EPOCHS = 26;
    uint256 public constant MAX_SYNC = 64;
    uint256 public constant EPOCH_TREE_DEPTH = 16;
    uint256 public constant DOMAIN_EPOCH_LEAF = 11;
    /// Accrual stays off until a pool has 50 mature units (leakage table).
    uint256 public constant ACCRUE_MIN_UNITS = 50e18;
    uint256 public constant PARAM_COOLDOWN = 90 days;
    uint256 public constant MAX_LAMBDA = 1_000_000e18;
    uint8 public constant RAIL_FEE = 0;
    uint8 public constant RAIL_SHADR = 1;

    IShadrToken public immutable shadr;
    uint256 public immutable genesis;
    /// W: mature-cover window in epochs.
    uint256 public immutable window;
    /// M: note maturity in epochs. Enforced by cover_accrue; published here for wallets and circuits.
    uint256 public immutable maturityEpochs;
    /// V: emission stream length in epochs.
    uint256 public immutable vestEpochs;

    address public feeRouter;
    address public minter;

    /// SHADR funded into the growth reserve and not yet released.
    uint256 public reserveRemaining;
    /// Yearly emission ceilings (22% of supply in total). They can only go down.
    uint256[8] public yearCap = [
        uint256(30_000_000e18),
        30_000_000e18,
        30_000_000e18,
        30_000_000e18,
        30_000_000e18,
        25_000_000e18,
        25_000_000e18,
        20_000_000e18
    ];
    mapping(uint256 => uint256) public yearReleased;
    mapping(uint256 => bool) public yearCapBurned;

    struct Pool {
        bool registered;
        address asset;
        address reporter;
        uint64 createdEpoch;
        uint64 syncedEpoch;
        uint64 leafEpochs;
        uint64 lastHStarChange;
        uint64 lastVcapChange;
        uint256 vcap;
        uint256 minNote;
        uint256 hStar;
        uint256 lambda;
        int256 units;
        /// Lowest units seen in the open epoch. Deposits count from the next epoch; withdrawals count now.
        int256 epochLow;
        uint256 tvl;
        uint256 hwm;
        uint256 accF;
        uint256 accE;
        uint256 dripRate;
    }

    struct EpochRecord {
        uint256 accF;
        uint256 accE;
        uint256 matureCover;
        uint256 tvl;
    }

    struct Credit {
        uint64 head;
        uint256 headUsed;
        uint256 released;
        uint256 redeemed;
        uint256 expired;
    }

    mapping(address => Pool) internal pools;
    mapping(address => mapping(uint64 => int256)) public closingUnits;
    mapping(address => mapping(uint64 => uint256)) public coverFeesIn;
    mapping(address => mapping(uint64 => uint256)) internal dripAdd;
    mapping(address => mapping(uint64 => uint256)) internal dripRemove;
    mapping(address => mapping(uint64 => uint256)) internal dripBonus;
    mapping(address => mapping(uint64 => EpochRecord)) public epochRecord;
    mapping(address => mapping(uint8 => mapping(uint64 => uint256))) public releasedAt;
    mapping(address => mapping(uint8 => Credit)) public credit;

    event PoolRegistered(
        address indexed pool, address asset, address reporter, uint256 vcap, uint256 hStar, uint256 lambda
    );
    event CoverChanged(address indexed pool, int256 units, uint256 tvl);
    event EpochClosed(address indexed pool, uint64 indexed epoch, uint256 matureCover, uint256 accF, uint256 accE);
    event EmissionReleased(address indexed pool, uint64 indexed epoch, uint256 amount, uint256 newHwm);
    event EpochLeaf(address indexed pool, uint64 indexed epoch, uint256 leafIndex, uint256 root);
    event CreditExpired(address indexed pool, uint8 indexed rail, uint256 amount);
    event YearCapBurned(uint256 indexed year, uint256 amount);
    event ParamChanged(address indexed pool, bytes32 indexed what, uint256 value);

    error UnknownPool();
    error PoolExists();
    error NotReporter();
    error NotFeeRouter();
    error NotMinter();
    error EpochBacklog();
    error OutOfBounds();
    error Cooldown();
    error InsufficientCredit();
    error AlreadyWired();
    error TooEarly();
    error BadRail();

    constructor(address timelock_, IShadrToken shadr_, uint256 window_, uint256 maturity_, uint256 vest_)
        Governed(timelock_)
    {
        if (address(shadr_) == address(0)) revert ZeroAddress();
        if (window_ == 0 || window_ > 12 || maturity_ == 0 || maturity_ > 26 || vest_ == 0 || vest_ > 52) {
            revert OutOfBounds();
        }
        shadr = shadr_;
        genesis = block.timestamp;
        window = window_;
        maturityEpochs = maturity_;
        vestEpochs = vest_;
    }

    // ------------------------------------------------------------------ wiring and registration

    function wire(address feeRouter_, address minter_) external onlyInitializer {
        if (feeRouter != address(0)) revert AlreadyWired();
        if (feeRouter_ == address(0) || minter_ == address(0)) revert ZeroAddress();
        feeRouter = feeRouter_;
        minter = minter_;
    }

    /// @param reporter The contract allowed to report deposits and withdrawals: ShadePool v2 itself.
    function registerPool(
        address pool,
        address asset,
        address reporter,
        uint256 vcap,
        uint256 minNote,
        uint256 hStar,
        uint256 lambda
    ) external onlyGoverned {
        if (pool == address(0) || reporter == address(0)) revert ZeroAddress();
        Pool storage p = pools[pool];
        if (p.registered) revert PoolExists();
        if (vcap == 0 || minNote == 0 || minNote > vcap || hStar < ACCRUE_MIN_UNITS || lambda > MAX_LAMBDA) {
            revert OutOfBounds();
        }
        uint64 cur = currentEpoch();
        p.registered = true;
        p.asset = asset;
        p.reporter = reporter;
        p.createdEpoch = cur;
        p.syncedEpoch = cur;
        p.vcap = vcap;
        p.minNote = minNote;
        p.hStar = hStar;
        p.lambda = lambda;
        _initTree(_treeKey(pool), EPOCH_TREE_DEPTH);
        emit PoolRegistered(pool, asset, reporter, vcap, hStar, lambda);
    }

    // ------------------------------------------------------------------ reserve

    /// Moves SHADR into the growth reserve. Anyone can fund it; nobody can take it out except by emission.
    function fundReserve(uint256 amount) external {
        if (!shadr.transferFrom(msg.sender, address(this), amount)) revert OutOfBounds();
        reserveRemaining += amount;
    }

    /// After a year ends, the part of its cap that growth never triggered is burned.
    function burnUnusedYearCap(uint256 year) external {
        if (year >= 8 || yearCapBurned[year]) revert OutOfBounds();
        if (currentEpoch() < (year + 1) * EPOCHS_PER_YEAR) revert TooEarly();
        yearCapBurned[year] = true;
        uint256 unused = yearCap[year] - yearReleased[year];
        if (unused > reserveRemaining) unused = reserveRemaining;
        reserveRemaining -= unused;
        if (unused > 0) shadr.burn(unused);
        emit YearCapBurned(year, unused);
    }

    // ------------------------------------------------------------------ pool hooks (ShadePool v2)

    function onDeposit(address pool, uint256 value) external {
        Pool storage p = _reporterPool(pool);
        if (value >= p.minNote) {
            uint256 counted = value < p.vcap ? value : p.vcap;
            p.units += int256(counted * WAD / p.vcap);
        }
        p.tvl += value;
        emit CoverChanged(pool, p.units, p.tvl);
    }

    function onWithdraw(address pool, uint256 value) external {
        Pool storage p = _reporterPool(pool);
        // Full size subtracted, so H can only be under-counted.
        p.units -= int256(value * WAD / p.vcap);
        if (p.units < p.epochLow) p.epochLow = p.units;
        p.tvl -= value < p.tvl ? value : p.tvl;
        emit CoverChanged(pool, p.units, p.tvl);
    }

    function _reporterPool(address pool) internal returns (Pool storage p) {
        p = pools[pool];
        if (!p.registered) revert UnknownPool();
        if (msg.sender != p.reporter) revert NotReporter();
        if (!_sync(pool, p, MAX_SYNC)) revert EpochBacklog();
    }

    // ------------------------------------------------------------------ fee rail booking

    function bookCoverFee(address pool, uint256 amount) external {
        if (msg.sender != feeRouter) revert NotFeeRouter();
        Pool storage p = pools[pool];
        if (!p.registered) revert UnknownPool();
        if (!_sync(pool, p, MAX_SYNC)) revert EpochBacklog();
        coverFeesIn[pool][p.syncedEpoch] += amount;
    }

    // ------------------------------------------------------------------ epochs

    function currentEpoch() public view returns (uint64) {
        return uint64((block.timestamp - genesis) / EPOCH);
    }

    /// Closes every elapsed epoch (up to MAX_SYNC per call). Permissionless; keepers call it weekly.
    function sync(address pool) external {
        poke(pool, MAX_SYNC);
    }

    function poke(address pool, uint256 maxEpochs) public returns (bool caughtUp) {
        Pool storage p = pools[pool];
        if (!p.registered) revert UnknownPool();
        return _sync(pool, p, maxEpochs);
    }

    function _sync(address pool, Pool storage p, uint256 maxEpochs) internal returns (bool) {
        uint64 cur = currentEpoch();
        uint256 n;
        while (p.syncedEpoch < cur && n < maxEpochs) {
            _close(pool, p, p.syncedEpoch);
            p.syncedEpoch += 1;
            n++;
        }
        return p.syncedEpoch == cur;
    }

    function _close(address pool, Pool storage p, uint64 k) internal {
        closingUnits[pool][k] = p.epochLow;
        uint256 h = _matureAt(pool, p, k, k);
        p.epochLow = p.units;
        bool funded = p.tvl >= p.minNote;

        // Fee rail: this epoch's cover share, spread over the pool's public value.
        uint256 b = coverFeesIn[pool][k];
        if (b > 0) {
            if (funded) p.accF += b * WAD / p.tvl;
            _release(pool, RAIL_FEE, k, b);
        }

        // Emission rail: stream earlier releases into this epoch.
        p.dripRate = p.dripRate + dripAdd[pool][k] - dripRemove[pool][k];
        uint256 drip = p.dripRate + dripBonus[pool][k];
        if (drip > 0) {
            if (funded) p.accE += drip * WAD / p.tvl;
            _release(pool, RAIL_SHADR, k, drip);
        }

        // New high-water mark of mature cover toward H* releases SHADR, once per unit of growth.
        uint256 target = h < p.hStar ? h : p.hStar;
        if (target > p.hwm && p.lambda > 0) {
            uint256 full = p.lambda * (target - p.hwm) / WAD;
            uint256 year = k / EPOCHS_PER_YEAR;
            uint256 limit = (year < 8 && !yearCapBurned[year]) ? yearCap[year] - yearReleased[year] : 0;
            if (limit > reserveRemaining) limit = reserveRemaining;
            uint256 e;
            if (full <= limit) {
                e = full;
                p.hwm = target;
            } else {
                // Only the growth that was actually paid moves the mark, so capped growth can pay later.
                e = limit;
                p.hwm += limit * WAD / p.lambda;
            }
            if (e > 0) {
                yearReleased[year] += e;
                reserveRemaining -= e;
                uint256 per = e / vestEpochs;
                dripAdd[pool][k + 1] += per;
                dripRemove[pool][uint64(k + 1 + vestEpochs)] += per;
                dripBonus[pool][k + 1] += e % vestEpochs;
                emit EmissionReleased(pool, k, e, p.hwm);
            }
        }

        epochRecord[pool][k] = EpochRecord({accF: p.accF, accE: p.accE, matureCover: h, tvl: p.tvl});
        emit EpochClosed(pool, k, h, p.accF, p.accE);
    }

    function _release(address pool, uint8 rail, uint64 k, uint256 amount) internal {
        releasedAt[pool][rail][k] += amount;
        credit[pool][rail].released += amount;
    }

    /// min over epochs k-W..upTo of each epoch's lowest units; epochs before creation count as zero.
    /// The open epoch uses its running low; elapsed-but-unclosed epochs after it use the live value
    /// (nothing can change units without closing them first).
    function _matureAt(address pool, Pool storage p, uint64 k, uint64 upTo) internal view returns (uint256) {
        if (k < p.createdEpoch + window) return 0;
        int256 m = type(int256).max;
        for (uint64 j = uint64(k - window); j <= upTo; j++) {
            int256 u = j < p.syncedEpoch ? closingUnits[pool][j] : (j == p.syncedEpoch ? p.epochLow : p.units);
            if (u < m) m = u;
        }
        return m > 0 ? uint256(m) : 0;
    }

    // ------------------------------------------------------------------ epoch tree for the circuits

    /// Appends closed epochs to the pool's Poseidon epoch tree. Permissionless.
    /// CIRCUIT-DEPENDENT: leaf = Poseidon6(DOMAIN_EPOCH_LEAF, epoch, AccF, AccE, 0, 0). Freeze with cover_accrue.
    function commitEpochLeaves(address pool, uint256 maxLeaves) external returns (uint256 root) {
        Pool storage p = pools[pool];
        if (!p.registered) revert UnknownPool();
        bytes32 key = _treeKey(pool);
        root = trees[key].root;
        for (uint256 n = 0; n < maxLeaves; n++) {
            uint64 k = p.createdEpoch + p.leafEpochs;
            if (k >= p.syncedEpoch) break;
            EpochRecord storage r = epochRecord[pool][k];
            uint256 index;
            (index, root) = _insert(key, EPOCH_TREE_DEPTH, epochLeaf(k, r.accF, r.accE));
            p.leafEpochs += 1;
            emit EpochLeaf(pool, k, index, root);
        }
    }

    function epochLeaf(uint64 k, uint256 accF, uint256 accE) public pure returns (uint256) {
        if (accF >= FIELD || accE >= FIELD) revert FieldOverflow();
        uint256[6] memory preimage;
        preimage[0] = DOMAIN_EPOCH_LEAF;
        preimage[1] = k;
        preimage[2] = accF;
        preimage[3] = accE;
        return PoseidonT7.hash(preimage);
    }

    function epochRoot(address pool) external view returns (uint256) {
        return trees[_treeKey(pool)].root;
    }

    function isKnownEpochRoot(address pool, uint256 root) external view returns (bool) {
        return knownRoot[_treeKey(pool)][root];
    }

    function _treeKey(address pool) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(pool)));
    }

    // ------------------------------------------------------------------ credit (fixed-denomination redemptions)

    /// Called by the CoverNoteMinter when a redeem proof is accepted. Reverts if the rail has not
    /// released enough: over-minting is impossible no matter what the circuit says.
    function consumeCredit(address pool, uint8 rail, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        if (rail > RAIL_SHADR) revert BadRail();
        Pool storage p = pools[pool];
        if (!p.registered) revert UnknownPool();
        _sync(pool, p, MAX_SYNC);
        uint256 expired = _expireState(pool, p, rail, MAX_SYNC);
        Credit storage c = credit[pool][rail];
        if (amount > c.released - c.redeemed - c.expired) revert InsufficientCredit();
        c.redeemed += amount;
        // FIFO: the oldest released epoch is used first, so expiry is well defined.
        uint64 e = c.head;
        uint256 used = c.headUsed;
        uint256 left = amount;
        while (left > 0) {
            uint256 room = releasedAt[pool][rail][e] - used;
            if (room >= left) {
                used += left;
                left = 0;
            } else {
                left -= room;
                e++;
                used = 0;
            }
        }
        c.head = e;
        c.headUsed = used;
        _burnExpired(pool, rail, expired);
    }

    function availableCredit(address pool, uint8 rail) external view returns (uint256) {
        Credit storage c = credit[pool][rail];
        return c.released - c.redeemed - c.expired;
    }

    /// Credit older than 26 epochs expires: fee-rail leftovers go to the burn bucket, SHADR is burned.
    function expireCredit(address pool, uint8 rail, uint256 maxEpochs) external {
        if (rail > RAIL_SHADR) revert BadRail();
        Pool storage p = pools[pool];
        if (!p.registered) revert UnknownPool();
        _sync(pool, p, MAX_SYNC);
        _burnExpired(pool, rail, _expireState(pool, p, rail, maxEpochs));
    }

    /// Advances the FIFO head past expired epochs and books the leftovers as expired.
    /// External effects happen afterwards in _burnExpired (checks-effects-interactions).
    function _expireState(address pool, Pool storage p, uint8 rail, uint256 maxEpochs)
        internal
        returns (uint256 toBurn)
    {
        Credit storage c = credit[pool][rail];
        uint64 cur = currentEpoch();
        if (c.head < p.createdEpoch) c.head = p.createdEpoch;
        toBurn = 0;
        uint256 n = 0;
        while (n < maxEpochs && uint256(c.head) + EXPIRY_EPOCHS < cur && c.head < p.syncedEpoch) {
            uint256 leftover = releasedAt[pool][rail][c.head] - c.headUsed;
            toBurn += leftover;
            c.head += 1;
            c.headUsed = 0;
            n++;
        }
        c.expired += toBurn;
    }

    function _burnExpired(address pool, uint8 rail, uint256 amount) internal {
        if (amount == 0) return;
        emit CreditExpired(pool, rail, amount);
        if (rail == RAIL_FEE) IFeeRouter(feeRouter).expireCover(pool, amount);
        else shadr.burn(amount);
    }

    /// Pays released SHADR to the minter at batch settlement (already counted by consumeCredit).
    function releaseShadr(address to, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        if (!shadr.transfer(to, amount)) revert OutOfBounds();
    }

    // ------------------------------------------------------------------ views

    function isPool(address pool) external view returns (bool) {
        return pools[pool].registered;
    }

    function poolAsset(address pool) external view returns (address) {
        return pools[pool].asset;
    }

    function poolInfo(address pool) external view returns (Pool memory) {
        return pools[pool];
    }

    function poolAgeEpochs(address pool) external view returns (uint256) {
        Pool storage p = pools[pool];
        if (!p.registered) revert UnknownPool();
        return currentEpoch() - p.createdEpoch;
    }

    /// Live mature cover H for the current epoch (falls immediately on withdrawals).
    function matureCover(address pool) public view returns (uint256) {
        Pool storage p = pools[pool];
        if (!p.registered) revert UnknownPool();
        uint64 cur = currentEpoch();
        return _matureAt(pool, p, cur, cur);
    }

    function health(address pool) external view returns (uint256) {
        return ShadrMath.health(matureCover(pool), pools[pool].hStar);
    }

    function accrueEnabled(address pool) external view returns (bool) {
        return matureCover(pool) >= ACCRUE_MIN_UNITS;
    }

    // ------------------------------------------------------------------ bounded parameters (timelock only)

    /// H* moves at most +/-50% per change, at most once a quarter.
    function setHStar(address pool, uint256 value) external onlyTimelock {
        Pool storage p = _known(pool);
        if (block.timestamp < uint256(p.lastHStarChange) + PARAM_COOLDOWN) revert Cooldown();
        if (value < p.hStar / 2 || value > p.hStar * 3 / 2 || value < ACCRUE_MIN_UNITS) revert OutOfBounds();
        p.hStar = value;
        p.lastHStarChange = uint64(block.timestamp);
        emit ParamChanged(pool, "hStar", value);
    }

    /// vcap moves at most +/-50% per change, at most once a quarter. Units already counted stay counted.
    function setVcap(address pool, uint256 value) external onlyTimelock {
        Pool storage p = _known(pool);
        if (block.timestamp < uint256(p.lastVcapChange) + PARAM_COOLDOWN) revert Cooldown();
        if (value < p.vcap / 2 || value > p.vcap * 3 / 2 || value < p.minNote) revert OutOfBounds();
        p.vcap = value;
        p.lastVcapChange = uint64(block.timestamp);
        emit ParamChanged(pool, "vcap", value);
    }

    /// lambda can only go down.
    function lowerLambda(address pool, uint256 value) external onlyTimelock {
        Pool storage p = _known(pool);
        if (value > p.lambda) revert OutOfBounds();
        p.lambda = value;
        emit ParamChanged(pool, "lambda", value);
    }

    /// Yearly caps can only go down, never below what was already released.
    function lowerYearCap(uint256 year, uint256 value) external onlyTimelock {
        if (year >= 8 || value > yearCap[year] || value < yearReleased[year]) revert OutOfBounds();
        yearCap[year] = value;
        emit ParamChanged(address(0), "yearCap", value);
    }

    /// Migrating to a new pool contract is public 14 days ahead through the timelock.
    function setReporter(address pool, address reporter) external onlyTimelock {
        if (reporter == address(0)) revert ZeroAddress();
        _known(pool).reporter = reporter;
        emit ParamChanged(pool, "reporter", uint256(uint160(reporter)));
    }

    function _known(address pool) internal view returns (Pool storage p) {
        p = pools[pool];
        if (!p.registered) revert UnknownPool();
    }
}
