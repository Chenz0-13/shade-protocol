// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAggregatorV3} from "./interfaces/IAggregatorV3.sol";
import {IOptionMarketRegistry} from "./interfaces/IOptionMarketRegistry.sol";

/// @title OptionMarketRegistry
/// @notice Experimental R&D registry for BTC, ETH, SOL, and AVAX capped option spreads.
/// Testnet only, unaudited. Isolated from Core ShadePoolV2. Financial privacy with user-controlled disclosure.
///
/// Governance is a single owner address. That owner may be ShaderPQGuard or the protocol timelock.
/// Dual oracles must both be fresh and inside the deviation band before a median settlement price is locked.
contract OptionMarketRegistry is IOptionMarketRegistry {
    bytes32 public constant ASSET_BTC = bytes32("BTC");
    bytes32 public constant ASSET_ETH = bytes32("ETH");
    bytes32 public constant ASSET_SOL = bytes32("SOL");
    bytes32 public constant ASSET_AVAX = bytes32("AVAX");

    uint8 public constant PRICE_DECIMALS = 8;
    uint8 public constant USDC_DECIMALS = 6;
    uint256 public constant PRICE_TO_USDC = 100; // 10 ** (PRICE_DECIMALS - USDC_DECIMALS)

    uint256 public constant BUCKET_100 = 100 * 1e6;
    uint256 public constant BUCKET_500 = 500 * 1e6;
    uint256 public constant BUCKET_2500 = 2500 * 1e6;
    uint256 public constant BUCKET_10000 = 10_000 * 1e6;

    uint256 public constant MAX_MARKETS_PER_EXPIRY = 5;
    uint16 public constant MAX_DEVIATION_BPS_CAP = 2_000;
    /// 1970-01-02 08:00 UTC, the first Friday 08:00 UTC after the Unix epoch.
    uint256 public constant FIRST_FRIDAY_0800_UTC = 115_200;
    uint256 public constant WEEK = 7 days;

    address public override owner;
    bool public override paused;

    mapping(bytes32 => AssetConfig) private _assetConfig;
    mapping(bytes32 => Market) private _markets;
    mapping(bytes32 => uint256) public marketsPerExpiry;

    error NotOwner();
    error ZeroAddress();
    error RegistryIsPaused();
    error MarketIsPaused();
    error UnknownAsset();
    error AssetNotConfigured();
    error SameOracle();
    error BadOracle();
    error BadStaleness();
    error BadDeviation();
    error BadExpiry();
    error ExpiryPassed();
    error BadSpread();
    error BadSize();
    error BucketNotAllowed();
    error TooManyMarkets();
    error MarketExists();
    error UnknownMarket();
    error AlreadySettled();
    error ExpiryNotReached();
    error StaleOracle();
    error OracleDiverged();
    error Overflow();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert RegistryIsPaused();
        _;
    }

    constructor(address owner_) {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        emit OwnerUpdated(owner_);
    }

    function assetConfig(bytes32 assetId) external view override returns (AssetConfig memory) {
        return _assetConfig[assetId];
    }

    function getMarket(bytes32 id) external view override returns (Market memory) {
        return _markets[id];
    }

    function marketId(bytes32 assetId, uint64 expiry, uint256 strikeLow, uint256 strikeHigh)
        public
        pure
        override
        returns (bytes32)
    {
        return keccak256(abi.encode(assetId, expiry, strikeLow, strikeHigh));
    }

    function isAllowedAsset(bytes32 assetId) public pure override returns (bool) {
        return assetId == ASSET_BTC || assetId == ASSET_ETH || assetId == ASSET_SOL || assetId == ASSET_AVAX;
    }

    function isStandardExpiry(uint256 expiry) public pure override returns (bool) {
        if (expiry < FIRST_FRIDAY_0800_UTC) return false;
        return (expiry - FIRST_FRIDAY_0800_UTC) % WEEK == 0;
    }

    function isAllowedBucket(uint256 maxPayout) public pure override returns (bool) {
        return maxPayout == BUCKET_100 || maxPayout == BUCKET_500 || maxPayout == BUCKET_2500 || maxPayout == BUCKET_10000;
    }

    function configureAsset(
        bytes32 assetId,
        address primaryOracle,
        address secondaryOracle,
        uint64 maxStaleness,
        uint16 maxDeviationBps
    ) external override onlyOwner {
        if (!isAllowedAsset(assetId)) revert UnknownAsset();
        if (primaryOracle == address(0) || secondaryOracle == address(0)) revert ZeroAddress();
        if (primaryOracle == secondaryOracle) revert SameOracle();
        if (maxStaleness == 0) revert BadStaleness();
        if (maxDeviationBps == 0 || maxDeviationBps > MAX_DEVIATION_BPS_CAP) revert BadDeviation();
        _requireOracle(primaryOracle);
        _requireOracle(secondaryOracle);

        _assetConfig[assetId] = AssetConfig({
            primaryOracle: primaryOracle,
            secondaryOracle: secondaryOracle,
            maxStaleness: maxStaleness,
            maxDeviationBps: maxDeviationBps,
            configured: true
        });
        emit AssetConfigured(assetId, primaryOracle, secondaryOracle, maxStaleness, maxDeviationBps);
    }

    function registerMarket(bytes32 assetId, uint64 expiry, uint256 strikeLow, uint256 strikeHigh, uint256 size)
        external
        override
        onlyOwner
        whenNotPaused
        returns (bytes32 id)
    {
        if (!isAllowedAsset(assetId)) revert UnknownAsset();
        if (!_assetConfig[assetId].configured) revert AssetNotConfigured();
        if (!isStandardExpiry(expiry)) revert BadExpiry();
        if (expiry <= block.timestamp) revert ExpiryPassed();
        if (strikeLow == 0 || strikeLow >= strikeHigh) revert BadSpread();
        if (size == 0) revert BadSize();

        uint256 payoutCap = _maxPayout(strikeLow, strikeHigh, size);
        if (!isAllowedBucket(payoutCap)) revert BucketNotAllowed();

        id = marketId(assetId, expiry, strikeLow, strikeHigh);
        if (_markets[id].listed) revert MarketExists();

        bytes32 expiryKey = keccak256(abi.encode(assetId, expiry));
        uint256 listed = marketsPerExpiry[expiryKey] + 1;
        if (listed > MAX_MARKETS_PER_EXPIRY) revert TooManyMarkets();
        marketsPerExpiry[expiryKey] = listed;

        _markets[id] = Market({
            assetId: assetId,
            expiry: expiry,
            strikeLow: strikeLow,
            strikeHigh: strikeHigh,
            size: size,
            maxPayout: payoutCap,
            settlementPrice: 0,
            settled: false,
            paused: false,
            listed: true
        });
        emit MarketRegistered(id, assetId, expiry, strikeLow, strikeHigh, size, payoutCap);
    }

    function recordSettlementPrice(bytes32 id) external override whenNotPaused returns (uint256 settlementPrice) {
        Market storage market = _markets[id];
        if (!market.listed) revert UnknownMarket();
        if (market.paused) revert MarketIsPaused();
        if (market.settled) revert AlreadySettled();
        if (block.timestamp < market.expiry) revert ExpiryNotReached();

        AssetConfig memory cfg = _assetConfig[market.assetId];
        if (!cfg.configured) revert AssetNotConfigured();

        uint256 primaryPrice = _readFresh(cfg.primaryOracle, cfg.maxStaleness);
        uint256 secondaryPrice = _readFresh(cfg.secondaryOracle, cfg.maxStaleness);

        if (_deviationBps(primaryPrice, secondaryPrice) > cfg.maxDeviationBps) revert OracleDiverged();

        settlementPrice = (primaryPrice + secondaryPrice) / 2;
        market.settlementPrice = settlementPrice;
        market.settled = true;
        emit SettlementRecorded(id, settlementPrice, primaryPrice, secondaryPrice);
    }

    function computeSpreadPayout(
        bool isCall,
        uint256 strikeLow,
        uint256 strikeHigh,
        uint256 settlementPrice,
        uint256 size
    ) public pure override returns (uint256 payout) {
        if (strikeLow == 0 || strikeLow >= strikeHigh) revert BadSpread();
        if (size == 0) revert BadSize();

        uint256 maxPayout = _maxPayout(strikeLow, strikeHigh, size);
        if (isCall) {
            if (settlementPrice <= strikeLow) return 0;
            if (settlementPrice >= strikeHigh) return maxPayout;
            return _scale((settlementPrice - strikeLow) * size);
        }

        if (settlementPrice >= strikeHigh) return 0;
        if (settlementPrice <= strikeLow) return maxPayout;
        return _scale((strikeHigh - settlementPrice) * size);
    }

    /// @notice Anyone may trip the market pause when the two feeds diverge. Settlement still reverts on divergence.
    function pauseIfOraclesDiverged(bytes32 id) external override whenNotPaused {
        Market storage market = _markets[id];
        if (!market.listed) revert UnknownMarket();
        AssetConfig memory cfg = _assetConfig[market.assetId];
        if (!cfg.configured) revert AssetNotConfigured();

        uint256 primaryPrice = _readFresh(cfg.primaryOracle, cfg.maxStaleness);
        uint256 secondaryPrice = _readFresh(cfg.secondaryOracle, cfg.maxStaleness);
        if (_deviationBps(primaryPrice, secondaryPrice) > cfg.maxDeviationBps) {
            market.paused = true;
            emit MarketPaused(id, true);
        }
    }

    function setPaused(bool paused_) external override onlyOwner {
        paused = paused_;
        emit RegistryPaused(paused_);
    }

    function setMarketPaused(bytes32 id, bool paused_) external override onlyOwner {
        if (!_markets[id].listed) revert UnknownMarket();
        _markets[id].paused = paused_;
        emit MarketPaused(id, paused_);
    }

    function transferOwner(address newOwner) external override onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        emit OwnerUpdated(newOwner);
    }

    function _maxPayout(uint256 strikeLow, uint256 strikeHigh, uint256 size) internal pure returns (uint256) {
        uint256 width = strikeHigh - strikeLow;
        if (width > type(uint256).max / size) revert Overflow();
        return _scale(width * size);
    }

    function _scale(uint256 raw) internal pure returns (uint256) {
        return raw / PRICE_TO_USDC;
    }

    function _requireOracle(address oracle) internal view {
        if (oracle.code.length == 0) revert BadOracle();
        try IAggregatorV3(oracle).decimals() returns (uint8 decimals_) {
            if (decimals_ != PRICE_DECIMALS) revert BadOracle();
        } catch {
            revert BadOracle();
        }
    }

    function _readFresh(address oracle, uint64 maxStaleness) internal view returns (uint256 price) {
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = IAggregatorV3(oracle).latestRoundData();
        if (answer <= 0) revert BadOracle();
        if (updatedAt == 0 || answeredInRound < roundId) revert StaleOracle();
        if (updatedAt > block.timestamp) revert StaleOracle();
        if (block.timestamp - updatedAt > maxStaleness) revert StaleOracle();
        price = uint256(answer);
    }

    function _deviationBps(uint256 a, uint256 b) internal pure returns (uint256) {
        uint256 hi = a > b ? a : b;
        uint256 lo = a > b ? b : a;
        if (hi == 0) revert BadOracle();
        uint256 gap = hi - lo;
        if (gap > type(uint256).max / 10_000) revert Overflow();
        return (gap * 10_000) / hi;
    }
}
