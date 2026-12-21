// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IShadeOptionsVault
/// @notice ERC-4626 shared LP collateral for experimental shielded crypto options.
/// Testnet only, unaudited. Isolated from Core ShadePoolV2. Job 3 implements this interface.
interface IShadeOptionsVault {
    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);
    event Withdraw(
        address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares
    );
    event CollateralLocked(bytes32 indexed marketId, uint256 amount);
    event CollateralReleased(bytes32 indexed marketId, uint256 residual, uint256 paidOut);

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

    function lockedCollateral() external view returns (uint256);

    function lockCollateral(bytes32 marketId, uint256 amount) external;

    function releaseCollateral(bytes32 marketId, uint256 residual, uint256 paidOut) external;
}
