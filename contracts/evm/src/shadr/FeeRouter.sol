// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Governed} from "./Governed.sol";
import {ShadrMath} from "./ShadrMath.sol";
import {ICoverLedger, IShadrToken, IERC20Like, IBuybackSwapper} from "./interfaces/IShadr.sol";

/// @title FeeRouter
/// @notice Holds every protocol fee parameter (the pools stay immutable) and splits each pool's fees,
/// in that pool's own asset, into four buckets:
///   Cover    rho * (1 + kappa * need)   paid to people who keep money shielded (fixed-denomination notes)
///   Work     w                          paid to bonded relayers / attestors / curators per unit of work
///   Security s                          sent to the security fund
///   Burn     the rest                   bought back as SHADR by a permissionless keeper and burned
/// Teleport tolls go 100% to the burn bucket. Every parameter has hard-coded bounds, including the
/// wash bound rho(1+kappa) + w < 1, so paying fees to yourself can never return more than 90 cents per dollar.
contract FeeRouter is Governed {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;

    // Hard-coded bounds (design: "Parameter bounds, timelock and ossification").
    uint256 public constant RHO_MIN = 1000;
    uint256 public constant RHO_MAX = 3500;
    uint256 public constant KAPPA_MAX = 10_000;
    uint256 public constant WORK_MIN = 500;
    uint256 public constant WORK_MAX = 2000;
    uint256 public constant SECURITY_MIN = 500;
    uint256 public constant SECURITY_MAX = 1500;
    uint256 public constant SHIELD_FEE_MAX = 15;
    uint256 public constant FMIN_MIN = 5;
    uint256 public constant FMIN_MAX = 15;
    uint256 public constant FMAX_MAX = 50;
    uint256 public constant LAUNCH_EPOCHS = 26;
    uint256 public constant SLICE_MAX_BPS = 2500;
    uint256 public constant SWEEP_COOLDOWN = 1 hours;

    enum FeeKind {
        Shield,
        Exit,
        Toll,
        Other
    }

    ICoverLedger public immutable ledger;
    IShadrToken public immutable shadr;
    address public workBond;
    address public minter;
    address public securityFund;
    IBuybackSwapper public swapper;

    uint256 public rho = 3000;
    uint256 public kappa = 10_000;
    uint256 public workShare = 1500;
    uint256 public securityShare = 1000;
    uint256 public shieldFeeBps = 10;
    uint256 public exitFeeMinBps = 10;
    uint256 public exitFeeMaxBps = 50;
    uint256 public sliceBps = 1000;

    struct Buckets {
        uint256 cover;
        uint256 work;
        uint256 burn;
        uint256 lastSweep;
        uint256 totalFees;
    }

    mapping(address => Buckets) public buckets;
    mapping(address => mapping(uint64 => uint256)) public workFees;
    mapping(address => uint256) public securityOwed;
    /// SHADR the router owes to buckets of pools whose asset is SHADR. Anything above this after a
    /// buyback swap is what the swap delivered, so no balance has to be read before the external call.
    uint256 public shadrAccounted;

    uint256 private entered = 1;

    event FeeCollected(
        address indexed pool, FeeKind kind, uint256 amount, uint256 cover, uint256 work, uint256 security, uint256 burn
    );
    event BurnSwept(address indexed pool, uint256 amountIn, uint256 shadrBurned);
    event SecurityFlushed(address indexed asset, uint256 amount);
    event ParamsChanged(bytes32 indexed what);

    error UnknownPool();
    error BadValue();
    error OutOfBounds();
    error NotMinter();
    error NotLedger();
    error NotWorkBond();
    error AlreadyWired();
    error NoSwapper();
    error Cooldown();
    error Slippage();
    error Reentrancy();
    error TransferFailed();

    modifier nonReentrant() {
        if (entered != 1) revert Reentrancy();
        entered = 2;
        _;
        entered = 1;
    }

    constructor(address timelock_, ICoverLedger ledger_, IShadrToken shadr_, address securityFund_)
        Governed(timelock_)
    {
        if (address(ledger_) == address(0) || address(shadr_) == address(0) || securityFund_ == address(0)) {
            revert ZeroAddress();
        }
        ledger = ledger_;
        shadr = shadr_;
        securityFund = securityFund_;
    }

    function wire(address workBond_, address minter_) external onlyInitializer {
        if (workBond != address(0)) revert AlreadyWired();
        if (workBond_ == address(0) || minter_ == address(0)) revert ZeroAddress();
        workBond = workBond_;
        minter = minter_;
    }

    // ------------------------------------------------------------------ quotes (used by ShadePool v2)

    function quoteShieldFee(address pool, uint256 amount) external view returns (uint256) {
        if (!ledger.isPool(pool)) revert UnknownPool();
        return amount * shieldFeeBps / BPS;
    }

    /// Exit fee from public pool health only: no note age is disclosed.
    function exitFeeRate(address pool) public view returns (uint256) {
        if (!ledger.isPool(pool)) revert UnknownPool();
        return ShadrMath.exitFeeRate(
            ledger.health(pool), exitFeeMinBps, exitFeeMaxBps, ledger.poolAgeEpochs(pool), LAUNCH_EPOCHS
        );
    }

    function quoteExitFee(address pool, uint256 amount) public view returns (uint256) {
        return amount * exitFeeRate(pool) / WAD;
    }

    /// CIRCUIT-DEPENDENT: ShadePool v2 calls this with the protocolFee public signal of shielded_transfer v2.
    /// Paying more than the quote is allowed, because health can move between proving and inclusion.
    function checkExitFee(address pool, uint256 withdrawAmount, uint256 protocolFee) external view returns (bool) {
        return protocolFee >= quoteExitFee(pool, withdrawAmount);
    }

    function split(address pool, uint256 amount)
        public
        view
        returns (uint256 cover, uint256 work, uint256 security, uint256 burn)
    {
        uint256 coverBps = ShadrMath.coverShareBps(ledger.health(pool), rho, kappa);
        cover = amount * coverBps / BPS;
        work = amount * workShare / BPS;
        security = amount * securityShare / BPS;
        burn = amount - cover - work - security;
    }

    // ------------------------------------------------------------------ fee intake

    /// Pays a fee for a pool. Native pools send msg.value == amount; token pools approve first.
    /// Permissionless: anyone may pay or donate fees, and the wash bound makes self-paying a loss.
    /// Fee-on-transfer and rebasing pool assets are not supported.
    function collect(address pool, FeeKind kind, uint256 amount) external payable nonReentrant {
        if (!ledger.isPool(pool) || amount == 0) revert UnknownPool();
        address asset = ledger.poolAsset(pool);
        if (asset == address(0) ? msg.value != amount : msg.value != 0) revert BadValue();

        // Effects first: health and epoch are views, so nothing external runs before the books are set.
        Buckets storage b = buckets[pool];
        b.totalFees += amount;
        if (asset == address(shadr)) shadrAccounted += amount;
        uint256 cover = 0;
        uint256 work = 0;
        uint256 security = 0;
        uint256 burn = 0;
        if (kind == FeeKind.Toll) {
            burn = amount;
        } else {
            (cover, work, security, burn) = split(pool, amount);
            b.cover += cover;
            b.work += work;
            workFees[pool][ledger.currentEpoch()] += work;
            securityOwed[asset] += security;
        }
        b.burn += burn;
        emit FeeCollected(pool, kind, amount, cover, work, security, burn);

        // Interactions: book the cover share for this epoch, then pull the tokens.
        if (cover > 0) ledger.bookCoverFee(pool, cover);
        if (asset != address(0) && !IERC20Like(asset).transferFrom(msg.sender, address(this), amount)) {
            revert TransferFailed();
        }
    }

    // ------------------------------------------------------------------ outflows

    function releaseCover(address pool, address to, uint256 amount) external nonReentrant {
        if (msg.sender != minter) revert NotMinter();
        buckets[pool].cover -= amount;
        _send(ledger.poolAsset(pool), to, amount);
    }

    function expireCover(address pool, uint256 amount) external {
        if (msg.sender != address(ledger)) revert NotLedger();
        Buckets storage b = buckets[pool];
        b.cover -= amount;
        b.burn += amount;
    }

    function payWork(address pool, address to, uint256 amount) external nonReentrant {
        if (msg.sender != workBond) revert NotWorkBond();
        buckets[pool].work -= amount;
        _send(ledger.poolAsset(pool), to, amount);
    }

    function expireWork(address pool, uint256 amount) external {
        if (msg.sender != workBond) revert NotWorkBond();
        Buckets storage b = buckets[pool];
        b.work -= amount;
        b.burn += amount;
    }

    function flushSecurity(address asset) external nonReentrant {
        uint256 amount = securityOwed[asset];
        securityOwed[asset] = 0;
        _send(asset, securityFund, amount);
        emit SecurityFlushed(asset, amount);
    }

    /// Buyback-and-burn, in small slices, by anyone. A pool whose asset is SHADR burns directly.
    /// Each slice is at most sliceBps of the bucket and one per pool per SWEEP_COOLDOWN, which bounds
    /// what a sandwich can take on a thin SHADR market; the caller sets minShadrOut.
    function sweepBurn(address pool, uint256 amountIn, uint256 minShadrOut)
        external
        nonReentrant
        returns (uint256 burned)
    {
        Buckets storage b = buckets[pool];
        if (amountIn == 0 || amountIn > b.burn) revert BadValue();
        address asset = ledger.poolAsset(pool);
        if (asset == address(shadr)) {
            b.burn -= amountIn;
            shadrAccounted -= amountIn;
            emit BurnSwept(pool, amountIn, amountIn);
            shadr.burn(amountIn);
            return amountIn;
        }
        IBuybackSwapper s = swapper;
        if (address(s) == address(0)) revert NoSwapper();
        if (block.timestamp < b.lastSweep + SWEEP_COOLDOWN) revert Cooldown();
        uint256 cap = b.burn * sliceBps / BPS;
        if (cap == 0) cap = b.burn;
        if (amountIn > cap) revert OutOfBounds();
        b.lastSweep = block.timestamp;
        b.burn -= amountIn;
        if (asset == address(0)) {
            s.swapToShadr{value: amountIn}(asset, amountIn, minShadrOut, address(this));
        } else {
            if (!IERC20Like(asset).approve(address(s), amountIn)) revert TransferFailed();
            s.swapToShadr(asset, amountIn, minShadrOut, address(this));
            if (!IERC20Like(asset).approve(address(s), 0)) revert TransferFailed();
        }
        // Everything above the SHADR owed to SHADR-asset pools is what the swap delivered (plus any donation).
        burned = shadr.balanceOf(address(this)) - shadrAccounted;
        if (burned == 0 || burned < minShadrOut) revert Slippage();
        emit BurnSwept(pool, amountIn, burned);
        shadr.burn(burned);
    }

    function _send(address asset, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (asset == address(shadr)) shadrAccounted -= amount;
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else if (!IERC20Like(asset).transfer(to, amount)) {
            revert TransferFailed();
        }
    }

    // ------------------------------------------------------------------ bounded parameters

    /// Shares in bps. Enforces every bound plus the wash bound rho(1+kappa) + w < 1 and that
    /// cover + work + security never exceeds 100% (so the burn share is never negative).
    function setSplit(uint256 rho_, uint256 kappa_, uint256 work_, uint256 security_) external onlyGoverned {
        if (rho_ < RHO_MIN || rho_ > RHO_MAX || kappa_ > KAPPA_MAX) revert OutOfBounds();
        if (work_ < WORK_MIN || work_ > WORK_MAX || security_ < SECURITY_MIN || security_ > SECURITY_MAX) {
            revert OutOfBounds();
        }
        uint256 coverMax = rho_ * (BPS + kappa_) / BPS;
        if (coverMax + work_ >= BPS || coverMax + work_ + security_ > BPS) revert OutOfBounds();
        rho = rho_;
        kappa = kappa_;
        workShare = work_;
        securityShare = security_;
        emit ParamsChanged("split");
    }

    function setFees(uint256 shieldBps, uint256 fminBps, uint256 fmaxBps) external onlyGoverned {
        if (shieldBps > SHIELD_FEE_MAX || fminBps < FMIN_MIN || fminBps > FMIN_MAX) revert OutOfBounds();
        if (fmaxBps > FMAX_MAX || fmaxBps < fminBps) revert OutOfBounds();
        shieldFeeBps = shieldBps;
        exitFeeMinBps = fminBps;
        exitFeeMaxBps = fmaxBps;
        emit ParamsChanged("fees");
    }

    function setSliceBps(uint256 value) external onlyGoverned {
        if (value == 0 || value > SLICE_MAX_BPS) revert OutOfBounds();
        sliceBps = value;
        emit ParamsChanged("slice");
    }

    function setSwapper(IBuybackSwapper value) external onlyGoverned {
        swapper = value;
        emit ParamsChanged("swapper");
    }

    function setSecurityFund(address value) external onlyGoverned {
        if (value == address(0)) revert ZeroAddress();
        securityFund = value;
        emit ParamsChanged("securityFund");
    }
}
