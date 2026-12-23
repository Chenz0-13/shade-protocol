// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IShadeOptionsVault
/// @notice ERC-4626 shared LP collateral for experimental shielded crypto options.
/// Testnet only, unaudited. Isolated from Core ShadePoolV2.
/// Implemented by ShadeOptionsVault. Financial privacy with user-controlled disclosure.
interface IShadeOptionsVault {
    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);
    event Withdraw(
        address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares
    );
    event CollateralLocked(bytes32 indexed marketId, uint256 amount);
    event CollateralReleased(bytes32 indexed marketId, uint256 residual, uint256 paidOut);
    event CollateralReserved(uint256 amount);
    event CollateralFreed(uint256 amount);
    event PremiumCollected(address indexed from, uint256 amount);
    event PremiumRecorded(uint256 amount);
    event SettlementPaid(address indexed to, uint256 payout, uint256 reservedReleased);
    event OptionsPoolUpdated(address indexed optionsPool);
    event MaxUtilizationUpdated(uint16 maxUtilizationBps);
    event DepositsPaused(bool paused);
    event VaultPaused(bool paused);
    event OwnerUpdated(address indexed owner);

    function asset() external view returns (address);

    function totalAssets() external view returns (uint256);

    function convertToShares(uint256 assets) external view returns (uint256);

    function convertToAssets(uint256 shares) external view returns (uint256);

    function maxDeposit(address receiver) external view returns (uint256);

    function previewDeposit(uint256 assets) external view returns (uint256);

    function deposit(uint256 assets, address receiver) external returns (uint256 shares);

    function maxMint(address receiver) external view returns (uint256);

    function previewMint(uint256 shares) external view returns (uint256);

    function mint(uint256 shares, address receiver) external returns (uint256 assets);

    function maxWithdraw(address owner) external view returns (uint256);

    function previewWithdraw(uint256 assets) external view returns (uint256);

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);

    function maxRedeem(address owner) external view returns (uint256);

    function previewRedeem(uint256 shares) external view returns (uint256);

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);

    function owner() external view returns (address);

    function optionsPool() external view returns (address);

    function maxUtilizationBps() external view returns (uint16);

    function depositsPaused() external view returns (bool);

    function paused() external view returns (bool);

    /// @notice Collateral reserved for open capped spreads. Same value as `reservedCollateral`.
    function lockedCollateral() external view returns (uint256);

    /// @notice Collateral reserved for open capped spreads. Same value as `lockedCollateral`.
    function reservedCollateral() external view returns (uint256);

    /// @notice Idle USDC LPs can withdraw. `totalAssets() - reservedCollateral`.
    function availableLiquidity() external view returns (uint256);

    /// @notice USDC reserved against one listed market.
    function collateralByMarket(bytes32 marketId) external view returns (uint256);

    /// @notice Reserve `amount` of USDC against `marketId`. Options pool only.
    function lockCollateral(bytes32 marketId, uint256 amount) external;

    /// @notice Reserve unattributed USDC. Options pool only.
    /// Cannot spend a market lock. Use `lockCollateral` when the reserve belongs to a market.
    function reserveCollateral(uint256 amount) external;

    /// @notice Free unattributed reserved USDC. Does not transfer assets and does not touch market locks.
    function releaseCollateral(uint256 amount) external;

    /// @notice Free a market lock. `paidOut` is transferred to the options pool. Residual stays for LPs.
    /// Reverts unless `paidOut <= residual + paidOut` and the market lock covers `residual + paidOut`.
    function releaseCollateral(bytes32 marketId, uint256 residual, uint256 paidOut) external;

    /// @notice Pull premium USDC from `from` into the vault. Share price rises. No new shares are minted.
    function collectPremium(address from, uint256 amount) external;

    /// @notice Record premium USDC that was already pushed into the vault. Does not pull tokens.
    function recordPremium(uint256 amount) external;

    /// @notice Pay `payout` of an unattributed reserve to `to` and free `reservedToRelease`.
    /// Reverts unless `payout <= reservedToRelease`.
    function paySettlement(address to, uint256 payout, uint256 reservedToRelease) external;

    /// @notice Pay `payout` of a market reserve to `to` and free `reservedToRelease` on that market.
    /// Reverts unless `payout <= reservedToRelease`.
    function paySettlement(bytes32 marketId, address to, uint256 payout, uint256 reservedToRelease) external;

    function setOptionsPool(address optionsPool_) external;

    function setMaxUtilizationBps(uint16 maxUtilizationBps_) external;

    function pauseDeposits() external;

    function unpauseDeposits() external;

    function pauseAll() external;

    function unpauseAll() external;

    function transferOwner(address newOwner) external;
}
