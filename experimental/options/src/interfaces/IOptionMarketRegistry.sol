// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IOptionMarketRegistry
/// @notice Experimental R&D registry for shielded crypto option markets.
/// Testnet only, unaudited. Isolated from Core ShadePoolV2.
interface IOptionMarketRegistry {
    struct AssetConfig {
        address primaryOracle;
        address secondaryOracle;
        uint64 maxStaleness;
        uint16 maxDeviationBps;
        bool configured;
    }

    struct Market {
        bytes32 assetId;
        uint64 expiry;
        uint256 strikeLow;
        uint256 strikeHigh;
        uint256 size;
        uint256 maxPayout;
        uint256 settlementPrice;
        bool settled;
        bool paused;
        bool listed;
    }

    event AssetConfigured(
        bytes32 indexed assetId, address primaryOracle, address secondaryOracle, uint64 maxStaleness, uint16 maxDeviationBps
    );
    event MarketRegistered(
        bytes32 indexed marketId,
        bytes32 indexed assetId,
        uint64 expiry,
        uint256 strikeLow,
        uint256 strikeHigh,
        uint256 size,
        uint256 maxPayout
    );
    event SettlementRecorded(bytes32 indexed marketId, uint256 settlementPrice, uint256 primaryPrice, uint256 secondaryPrice);
    event MarketPaused(bytes32 indexed marketId, bool paused);
    event RegistryPaused(bool paused);
    event OwnerUpdated(address indexed owner);

    function owner() external view returns (address);

    function paused() external view returns (bool);

    function assetConfig(bytes32 assetId) external view returns (AssetConfig memory);

    function getMarket(bytes32 marketId) external view returns (Market memory);

    function marketId(bytes32 assetId, uint64 expiry, uint256 strikeLow, uint256 strikeHigh)
        external
        pure
        returns (bytes32);

    function isAllowedAsset(bytes32 assetId) external pure returns (bool);

    function isStandardExpiry(uint256 expiry) external pure returns (bool);

    function isAllowedBucket(uint256 maxPayout) external pure returns (bool);

    function configureAsset(
        bytes32 assetId,
        address primaryOracle,
        address secondaryOracle,
        uint64 maxStaleness,
        uint16 maxDeviationBps
    ) external;

    function registerMarket(bytes32 assetId, uint64 expiry, uint256 strikeLow, uint256 strikeHigh, uint256 size)
        external
        returns (bytes32 marketId);

    function recordSettlementPrice(bytes32 marketId) external returns (uint256 settlementPrice);

    function pauseIfOraclesDiverged(bytes32 marketId) external;

    function computeSpreadPayout(
        bool isCall,
        uint256 strikeLow,
        uint256 strikeHigh,
        uint256 settlementPrice,
        uint256 size
    ) external pure returns (uint256 payout);

    function setPaused(bool paused_) external;

    function setMarketPaused(bytes32 marketId, bool paused_) external;

    function transferOwner(address newOwner) external;
}
