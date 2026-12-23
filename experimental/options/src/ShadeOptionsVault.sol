// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IShadeOptionsVault} from "./interfaces/IShadeOptionsVault.sol";
import {VaultMath} from "./libraries/VaultMath.sol";

interface IVaultAsset {
    function decimals() external view returns (uint8);

    function balanceOf(address account) external view returns (uint256);

    function transfer(address to, uint256 amount) external returns (bool);

    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @title ShadeOptionsVault
/// @notice ERC-4626 shared LP collateral for capped cash-settled crypto option spreads.
/// The asset is 6-decimal testnet USDC. Shares use a virtual offset so a first-depositor
/// donation cannot round the next depositor down to zero shares.
///
/// Open spreads reserve `maxPayout` up front. There are no margin calls. Settlement pays at most
/// the reserved amount. LPs can withdraw only `availableLiquidity()`, so an exit cannot spend
/// collateral that is backing an open spread.
///
/// Testnet only, unaudited. Experimental custody. This is not ShadePoolV2.
/// Financial privacy with user-controlled disclosure. Isolated from Core audit scope.
contract ShadeOptionsVault is IShadeOptionsVault {
    uint8 public constant ASSET_DECIMALS = 6;
    uint8 public constant DECIMALS_OFFSET = 6;
    uint16 public constant BPS = 10_000;
    uint16 public constant DEFAULT_MAX_UTILIZATION_BPS = 8_000;
    uint16 public constant MAX_UTILIZATION_BPS = 9_500;

    string public constant name = "Shade Options USDC Vault";
    string public constant symbol = "soUSDC";

    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;

    address public immutable override asset;

    address public override owner;
    address public override optionsPool;
    uint16 public override maxUtilizationBps;
    bool public override depositsPaused;
    bool public override paused;

    uint256 public totalSupply;
    uint256 public override reservedCollateral;
    uint256 public marketLockedTotal;
    uint256 public lifetimePremiums;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(bytes32 => uint256) public override collateralByMarket;

    uint256 private _status;

    error NotOwner();
    error NotOptionsPool();
    error ZeroAddress();
    error ZeroAmount();
    error ZeroShares();
    error BadAsset();
    error BadMarket();
    error BadUtilization();
    error BadReceiver();
    error DepositsArePaused();
    error VaultIsPaused();
    error ExceededMaxDeposit(uint256 assets, uint256 maxAssets);
    error ExceededMaxMint(uint256 shares, uint256 maxShares);
    error ExceededMaxWithdraw(uint256 assets, uint256 maxAssets);
    error ExceededMaxRedeem(uint256 shares, uint256 maxShares);
    error InsufficientLiquidity();
    error UtilizationExceeded();
    error InsufficientReserved();
    error InsufficientMarketCollateral();
    error PayoutExceedsRelease();
    error PremiumExceedsAssets();
    error Insolvency();
    error Reentrancy();
    error TransferFailed();
    error TransferFromFailed();
    error InsufficientBalance();
    error InsufficientAllowance();

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyOptionsPool() {
        if (optionsPool == address(0) || msg.sender != optionsPool) revert NotOptionsPool();
        _;
    }

    modifier nonReentrant() {
        if (_status == _ENTERED) revert Reentrancy();
        _status = _ENTERED;
        _;
        _status = _NOT_ENTERED;
    }

    modifier whenDepositsOpen() {
        if (paused || depositsPaused) revert DepositsArePaused();
        _;
    }

    modifier whenLpFlowsOpen() {
        if (paused) revert VaultIsPaused();
        _;
    }

    constructor(address asset_, address owner_, address optionsPool_) {
        if (asset_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        if (!_isSixDecimalAsset(asset_)) revert BadAsset();

        asset = asset_;
        owner = owner_;
        optionsPool = optionsPool_;
        maxUtilizationBps = DEFAULT_MAX_UTILIZATION_BPS;
        _status = _NOT_ENTERED;

        emit OwnerUpdated(owner_);
        emit OptionsPoolUpdated(optionsPool_);
        emit MaxUtilizationUpdated(DEFAULT_MAX_UTILIZATION_BPS);
    }

    function decimals() public pure returns (uint8) {
        return ASSET_DECIMALS + _decimalsOffset();
    }

    function totalAssets() public view override returns (uint256) {
        return IVaultAsset(asset).balanceOf(address(this));
    }

    function lockedCollateral() external view override returns (uint256) {
        return reservedCollateral;
    }

    function availableLiquidity() public view override returns (uint256) {
        uint256 assets = totalAssets();
        uint256 reserved = reservedCollateral;
        return reserved >= assets ? 0 : assets - reserved;
    }

    function unattributedCollateral() public view returns (uint256) {
        return reservedCollateral - marketLockedTotal;
    }

    function convertToShares(uint256 assets) public view override returns (uint256) {
        return _convertToShares(assets, false);
    }

    function convertToAssets(uint256 shares) public view override returns (uint256) {
        return _convertToAssets(shares, false);
    }

    function maxDeposit(address) public view override returns (uint256) {
        if (paused || depositsPaused) return 0;
        return type(uint256).max;
    }

    function maxMint(address) public view override returns (uint256) {
        if (paused || depositsPaused) return 0;
        return type(uint256).max;
    }

    function maxWithdraw(address owner_) public view override returns (uint256) {
        if (paused) return 0;
        return _convertToAssets(maxRedeem(owner_), false);
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        if (paused) return 0;
        uint256 ownerShares = balanceOf[owner_];
        if (ownerShares == 0) return 0;

        uint256 liquid = availableLiquidity();
        uint256 ownerAssets = _convertToAssets(ownerShares, false);
        if (ownerAssets <= liquid) return ownerShares;
        uint256 liquidShares = _convertToShares(liquid, false);
        return liquidShares < ownerShares ? liquidShares : ownerShares;
    }

    function previewDeposit(uint256 assets) public view override returns (uint256) {
        return _convertToShares(assets, false);
    }

    function previewMint(uint256 shares) public view override returns (uint256) {
        return _convertToAssets(shares, true);
    }

    function previewWithdraw(uint256 assets) public view override returns (uint256) {
        return _convertToShares(assets, true);
    }

    function previewRedeem(uint256 shares) public view override returns (uint256) {
        return _convertToAssets(shares, false);
    }

    function deposit(uint256 assets, address receiver)
        external
        override
        nonReentrant
        whenDepositsOpen
        returns (uint256 shares)
    {
        if (receiver == address(0)) revert ZeroAddress();
        uint256 maxAssets = maxDeposit(receiver);
        if (assets > maxAssets) revert ExceededMaxDeposit(assets, maxAssets);

        shares = previewDeposit(assets);
        if (assets > 0 && shares == 0) revert ZeroShares();

        _pull(msg.sender, assets);
        _mint(receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function mint(uint256 shares, address receiver)
        external
        override
        nonReentrant
        whenDepositsOpen
        returns (uint256 assets)
    {
        if (receiver == address(0)) revert ZeroAddress();
        uint256 maxShares = maxMint(receiver);
        if (shares > maxShares) revert ExceededMaxMint(shares, maxShares);

        assets = previewMint(shares);
        if (shares > 0 && assets == 0) revert ZeroShares();

        _pull(msg.sender, assets);
        _mint(receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner_)
        external
        override
        nonReentrant
        whenLpFlowsOpen
        returns (uint256 shares)
    {
        if (receiver == address(0) || owner_ == address(0)) revert ZeroAddress();
        uint256 maxAssets = maxWithdraw(owner_);
        if (assets > maxAssets) revert ExceededMaxWithdraw(assets, maxAssets);

        shares = previewWithdraw(assets);
        _withdraw(msg.sender, receiver, owner_, assets, shares);
    }

    function redeem(uint256 shares, address receiver, address owner_)
        external
        override
        nonReentrant
        whenLpFlowsOpen
        returns (uint256 assets)
    {
        if (receiver == address(0) || owner_ == address(0)) revert ZeroAddress();
        uint256 maxShares = maxRedeem(owner_);
        if (shares > maxShares) revert ExceededMaxRedeem(shares, maxShares);

        assets = previewRedeem(shares);
        _withdraw(msg.sender, receiver, owner_, assets, shares);
    }

    function reserveCollateral(uint256 amount) external override nonReentrant onlyOptionsPool {
        _increaseReserved(amount);
        emit CollateralReserved(amount);
    }

    function releaseCollateral(uint256 amount) external override nonReentrant onlyOptionsPool {
        if (amount == 0) revert ZeroAmount();
        _reduceUnattributed(amount);
        emit CollateralFreed(amount);
    }

    function lockCollateral(bytes32 marketId, uint256 amount) external override nonReentrant onlyOptionsPool {
        if (marketId == bytes32(0)) revert BadMarket();
        _increaseReserved(amount);
        collateralByMarket[marketId] += amount;
        marketLockedTotal += amount;
        emit CollateralLocked(marketId, amount);
    }

    function releaseCollateral(bytes32 marketId, uint256 residual, uint256 paidOut)
        external
        override
        nonReentrant
        onlyOptionsPool
    {
        if (marketId == bytes32(0)) revert BadMarket();
        uint256 releaseAmount = residual + paidOut;
        if (releaseAmount == 0) revert ZeroAmount();

        _reduceMarket(marketId, releaseAmount);
        if (paidOut != 0) _push(msg.sender, paidOut);
        emit CollateralReleased(marketId, residual, paidOut);
    }

    function collectPremium(address from, uint256 amount) external override nonReentrant onlyOptionsPool {
        if (from == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        _pull(from, amount);
        lifetimePremiums += amount;
        emit PremiumCollected(from, amount);
    }

    function recordPremium(uint256 amount) external override nonReentrant onlyOptionsPool {
        if (amount == 0) revert ZeroAmount();
        if (amount > totalAssets()) revert PremiumExceedsAssets();
        lifetimePremiums += amount;
        emit PremiumRecorded(amount);
    }

    function paySettlement(address to, uint256 payout, uint256 reservedToRelease)
        external
        override
        nonReentrant
        onlyOptionsPool
    {
        _settle(bytes32(0), to, payout, reservedToRelease, false);
    }

    function paySettlement(bytes32 marketId, address to, uint256 payout, uint256 reservedToRelease)
        external
        override
        nonReentrant
        onlyOptionsPool
    {
        if (marketId == bytes32(0)) revert BadMarket();
        _settle(marketId, to, payout, reservedToRelease, true);
    }

    function setOptionsPool(address optionsPool_) external override onlyOwner {
        optionsPool = optionsPool_;
        emit OptionsPoolUpdated(optionsPool_);
    }

    function setMaxUtilizationBps(uint16 maxUtilizationBps_) external override onlyOwner {
        if (maxUtilizationBps_ > MAX_UTILIZATION_BPS) revert BadUtilization();
        maxUtilizationBps = maxUtilizationBps_;
        emit MaxUtilizationUpdated(maxUtilizationBps_);
    }

    function pauseDeposits() external override onlyOwner {
        depositsPaused = true;
        emit DepositsPaused(true);
    }

    function unpauseDeposits() external override onlyOwner {
        depositsPaused = false;
        emit DepositsPaused(false);
    }

    function pauseAll() external override onlyOwner {
        paused = true;
        emit VaultPaused(true);
    }

    function unpauseAll() external override onlyOwner {
        paused = false;
        emit VaultPaused(false);
    }

    function transferOwner(address newOwner) external override onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        emit OwnerUpdated(newOwner);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (spender == address(0)) revert ZeroAddress();
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        _spendAllowance(from, msg.sender, amount);
        _move(from, to, amount);
        return true;
    }

    /// @dev OpenZeppelin ERC-4626 virtual offset. `10 ** offset` virtual shares against 1 virtual asset.
    function _decimalsOffset() internal pure returns (uint8) {
        return DECIMALS_OFFSET;
    }

    function _convertToShares(uint256 assets, bool roundUp) internal view returns (uint256) {
        uint256 virtualShares = 10 ** uint256(_decimalsOffset());
        return VaultMath.mulDiv(assets, totalSupply + virtualShares, totalAssets() + 1, roundUp);
    }

    function _convertToAssets(uint256 shares, bool roundUp) internal view returns (uint256) {
        uint256 virtualShares = 10 ** uint256(_decimalsOffset());
        return VaultMath.mulDiv(shares, totalAssets() + 1, totalSupply + virtualShares, roundUp);
    }

    function _increaseReserved(uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        uint256 assets = totalAssets();
        uint256 reserved = reservedCollateral;
        if (reserved > assets) revert Insolvency();

        uint256 available = assets - reserved;
        if (amount > available) revert InsufficientLiquidity();

        uint256 next = reserved + amount;
        uint256 cap = VaultMath.mulDiv(assets, maxUtilizationBps, BPS, false);
        if (next > cap) revert UtilizationExceeded();
        reservedCollateral = next;
    }

    function _reduceUnattributed(uint256 amount) internal {
        if (amount > reservedCollateral - marketLockedTotal) revert InsufficientReserved();
        reservedCollateral -= amount;
    }

    function _reduceMarket(bytes32 marketId, uint256 amount) internal {
        uint256 locked = collateralByMarket[marketId];
        if (amount > locked) revert InsufficientMarketCollateral();
        collateralByMarket[marketId] = locked - amount;
        marketLockedTotal -= amount;
        reservedCollateral -= amount;
    }

    function _settle(bytes32 marketId, address to, uint256 payout, uint256 reservedToRelease, bool useMarket) internal {
        if (reservedToRelease == 0) revert ZeroAmount();
        if (payout > reservedToRelease) revert PayoutExceedsRelease();
        if (to == address(0) || (payout != 0 && to == address(this))) revert BadReceiver();

        if (useMarket) {
            _reduceMarket(marketId, reservedToRelease);
        } else {
            _reduceUnattributed(reservedToRelease);
        }

        if (payout != 0) _push(to, payout);

        emit SettlementPaid(to, payout, reservedToRelease);
        if (useMarket) emit CollateralReleased(marketId, reservedToRelease - payout, payout);
    }

    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares) internal {
        if (assets > availableLiquidity()) revert InsufficientLiquidity();
        if (caller != owner_) _spendAllowance(owner_, caller, shares);
        _burn(owner_, shares);
        if (assets != 0) _push(receiver, assets);
        emit Withdraw(caller, receiver, owner_, assets, shares);
    }

    function _pull(address from, uint256 amount) internal {
        if (amount == 0) return;
        uint256 beforeBal = IVaultAsset(asset).balanceOf(address(this));
        _safeTransferFrom(from, address(this), amount);
        if (IVaultAsset(asset).balanceOf(address(this)) - beforeBal != amount) revert BadAsset();
    }

    function _push(address to, uint256 amount) internal {
        uint256 beforeBal = IVaultAsset(asset).balanceOf(address(this));
        _safeTransfer(to, amount);
        if (beforeBal - IVaultAsset(asset).balanceOf(address(this)) != amount) revert BadAsset();
    }

    function _safeTransfer(address to, uint256 amount) internal {
        (bool success, bytes memory data) =
            asset.call(abi.encodeWithSelector(IVaultAsset.transfer.selector, to, amount));
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(address from, address to, uint256 amount) internal {
        (bool success, bytes memory data) =
            asset.call(abi.encodeWithSelector(IVaultAsset.transferFrom.selector, from, to, amount));
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFromFailed();
    }

    function _mint(address to, uint256 shares) internal {
        if (to == address(0)) revert ZeroAddress();
        totalSupply += shares;
        balanceOf[to] += shares;
        emit Transfer(address(0), to, shares);
    }

    function _burn(address from, uint256 shares) internal {
        uint256 balance = balanceOf[from];
        if (balance < shares) revert InsufficientBalance();
        balanceOf[from] = balance - shares;
        totalSupply -= shares;
        emit Transfer(from, address(0), shares);
    }

    function _move(address from, address to, uint256 amount) internal {
        if (from == address(0) || to == address(0)) revert ZeroAddress();
        uint256 balance = balanceOf[from];
        if (balance < amount) revert InsufficientBalance();
        balanceOf[from] = balance - amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    function _spendAllowance(address owner_, address spender, uint256 shares) internal {
        uint256 allowed = allowance[owner_][spender];
        if (allowed == type(uint256).max) return;
        if (allowed < shares) revert InsufficientAllowance();
        allowance[owner_][spender] = allowed - shares;
    }

    function _isSixDecimalAsset(address asset_) private view returns (bool) {
        (bool success, bytes memory encoded) = asset_.staticcall(abi.encodeWithSelector(IVaultAsset.decimals.selector));
        if (!success || encoded.length < 32) return false;
        uint256 decoded = abi.decode(encoded, (uint256));
        return decoded == ASSET_DECIMALS;
    }
}
