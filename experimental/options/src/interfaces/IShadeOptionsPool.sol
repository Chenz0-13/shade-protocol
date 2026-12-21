// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IShadeOptionsPool
/// @notice Shielded options pool for Join-Split premium spends and expiry claims.
/// Testnet only, unaudited. Isolated from Core ShadePoolV2. Job 4 implements this interface.
/// Financial privacy with user-controlled disclosure.
interface IShadeOptionsPool {
    event PremiumSpent(bytes32 indexed optionCommitment, bytes32 indexed changeCommitment, bytes32 indexed marketId);
    event OptionClaimed(bytes32 indexed nullifier, bytes32 indexed payoutCommitment, uint256 payout);
    event DummyClaimed(bytes32 indexed nullifier);

    function usdcPool() external view returns (address);

    function registry() external view returns (address);

    function vault() external view returns (address);

    function optionRoot() external view returns (uint256);

    function nullifierUsed(bytes32 nullifier) external view returns (bool);

    /// @notice Spend one shielded USDC note into one OptionNote plus one USDC change note.
    function spendPremium(
        bytes32 marketId,
        bool isCall,
        bytes32 usdcNullifier,
        bytes32 optionCommitment,
        bytes32 changeCommitment,
        bytes calldata proof
    ) external;

    /// @notice Claim a settled OptionNote into a shielded USDC payout note.
    function claim(
        bytes32 marketId,
        bytes32 optionNullifier,
        bytes32 payoutCommitment,
        bytes calldata proof
    ) external;

    /// @notice Optional zero-payout dummy claim used to hide expiry claim timing.
    function dummyClaim(bytes32 optionNullifier, bytes calldata proof) external;
}
