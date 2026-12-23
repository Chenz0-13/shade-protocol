// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IShadeOptionsPool
/// @notice Shielded options pool for Join-Split premium spends and expiry claims.
/// Testnet only, unaudited. Isolated from Core ShadePoolV2.
/// Financial privacy with user-controlled disclosure.
interface IShadeOptionsPool {
    struct Groth16Proof {
        uint256[2] pA;
        uint256[2][2] pB;
        uint256[2] pC;
    }

    event UsdcDeposited(uint256 indexed commitment, uint256 amount, uint256 root, uint256 index);
    event PremiumSpent(bytes32 indexed optionCommitment, bytes32 indexed changeCommitment, bytes32 indexed marketId);
    event OptionClaimed(bytes32 indexed nullifier, bytes32 indexed payoutCommitment, uint256 payout);
    event DummyClaimed(bytes32 indexed nullifier);
    event SettlementRecorded(bytes32 indexed marketId, uint256 settlementPrice);

    function usdcPool() external view returns (address);

    function registry() external view returns (address);

    function vault() external view returns (address);

    function optionRoot() external view returns (uint256);

    function usdcRoot() external view returns (uint256);

    function vkHash() external view returns (bytes32);

    function nullifierUsed(bytes32 nullifier) external view returns (bool);

    function depositUsdc(uint256 amount, uint256 blinding, uint256 rho, uint256 ownerPub)
        external
        returns (uint256 commitment);

    function recordSettlementPrice(bytes32 marketId) external returns (uint256 settlementPrice);

    /// @notice Spend one shielded USDC note into one OptionNote plus one USDC change note.
    function spendPremium(
        bytes32 marketId,
        bool isCall,
        bytes32 usdcNullifier,
        bytes32 optionCommitment,
        bytes32 changeCommitment,
        bytes calldata proof
    ) external;

    function openSpread(
        Groth16Proof calldata proof,
        uint256[7] calldata pubSignals,
        bytes32 marketId,
        bool isCall,
        address relayer,
        address recipient
    ) external;

    /// @notice Claim a settled OptionNote into a shielded USDC payout note.
    function claim(bytes32 marketId, bytes32 optionNullifier, bytes32 payoutCommitment, bytes calldata proof) external;

    function claimSpread(
        Groth16Proof calldata proof,
        uint256[6] calldata pubSignals,
        bytes32 marketId,
        bool isCall,
        uint256 fee,
        address relayer,
        address recipient
    ) external;

    /// @notice Optional zero-payout dummy claim used to hide expiry claim timing.
    function dummyClaim(bytes32 optionNullifier, bytes calldata proof) external;

    function dummyClaimSpread(
        Groth16Proof calldata proof,
        uint256[4] calldata pubSignals,
        bytes32 marketId,
        bool isCall,
        uint256 fee,
        address relayer,
        address recipient
    ) external;
}
