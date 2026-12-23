// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IGroth16Verifier} from "./interfaces/IGroth16Verifier.sol";
import {IOptionMarketRegistry} from "./interfaces/IOptionMarketRegistry.sol";
import {IShadeOptionsPool} from "./interfaces/IShadeOptionsPool.sol";
import {IShadeOptionsVault} from "./interfaces/IShadeOptionsVault.sol";
import {PoseidonT3} from "./libraries/PoseidonT3.sol";
import {PoseidonT7} from "./libraries/PoseidonT7.sol";
import {SafeERC20} from "./libraries/SafeERC20.sol";

/// @title ShadeOptionsPool
/// @notice Experimental shielded options pool for BTC, ETH, SOL, and AVAX capped spreads.
/// Join-Split spends a shielded USDC note into an OptionNote plus a change note.
/// Settlement pays a capped European spread into a shielded USDC note.
///
/// Testnet only, unaudited. Isolated from Core ShadePoolV2.
/// Financial privacy with user-controlled disclosure.
/// A single-party development verifier is not a ceremony. Real funds require an
/// MPC ceremony and an independent ZK audit.
contract ShadeOptionsPool is IShadeOptionsPool {
    uint256 public constant DEPTH = 20;
    uint256 public constant ROOT_HISTORY = 64;
    uint256 public constant VALUE_BITS = 64;
    uint256 public constant BN254_SCALAR_FIELD =
        21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint256 public constant DOMAIN_USDC_COMMITMENT = 11;
    uint256 public constant DOMAIN_OWNER = 13;
    uint256 public constant DOMAIN_EXT = 16;
    uint256 public constant DOMAIN_ASSET = 18;
    uint256 public constant DOMAIN_CHAIN = 19;
    uint256 public constant USDC_ASSET = 1;
    uint256 internal constant MASK128 = (uint256(1) << 128) - 1;

    IOptionMarketRegistry public immutable registryContract;
    IShadeOptionsVault public immutable vaultContract;
    IGroth16Verifier public immutable joinSplitVerifier;
    IGroth16Verifier public immutable settleVerifier;
    IGroth16Verifier public immutable dummyVerifier;
    bytes32 public immutable override vkHash;
    address public immutable usdc;

    uint256 public usdcNextIndex;
    uint256 public optionNextIndex;
    uint256 public override usdcRoot;
    uint256 public override optionRoot;
    uint256[21] public usdcZeros;
    uint256[21] public optionZeros;
    uint256[20] public usdcFilled;
    uint256[20] public optionFilled;

    uint256[ROOT_HISTORY] public usdcRootHistory;
    uint256[ROOT_HISTORY] public optionRootHistory;
    uint256 public usdcRootCursor;
    uint256 public optionRootCursor;
    mapping(uint256 => bool) public knownUsdcRoots;
    mapping(uint256 => bool) public knownOptionRoots;
    mapping(uint256 => bool) public usdcNullifiers;
    mapping(uint256 => bool) public optionNullifiers;
    mapping(bytes32 => uint256) public openNotes;

    uint256 private _status = 1;

    error ZeroAddress();
    error FieldOverflow();
    error ValueOutOfRange();
    error UnknownRoot();
    error NullifierSpent();
    error InvalidProof();
    error ExtDataMismatch();
    error TreeFull();
    error UnknownMarket();
    error MarketPaused();
    error MarketSettled();
    error MarketNotSettled();
    error ExpiryPassed();
    error ExpiryNotReached();
    error BadSide();
    error PayoutMismatch();
    error SettlementMismatch();
    error InsufficientPoolCash();
    error NoOpenNote();
    error Reentrancy();
    error BadProofEncoding();

    modifier nonReentrant() {
        if (_status != 1) revert Reentrancy();
        _status = 2;
        _;
        _status = 1;
    }

    constructor(
        address registry_,
        address vault_,
        address usdc_,
        address joinSplitVerifier_,
        address settleVerifier_,
        address dummyVerifier_,
        bytes32 vkHash_
    ) {
        if (
            registry_ == address(0) || vault_ == address(0) || usdc_ == address(0) || joinSplitVerifier_ == address(0)
                || settleVerifier_ == address(0) || dummyVerifier_ == address(0)
        ) revert ZeroAddress();
        if (vkHash_ == bytes32(0)) revert ZeroAddress();

        registryContract = IOptionMarketRegistry(registry_);
        vaultContract = IShadeOptionsVault(vault_);
        usdc = usdc_;
        joinSplitVerifier = IGroth16Verifier(joinSplitVerifier_);
        settleVerifier = IGroth16Verifier(settleVerifier_);
        dummyVerifier = IGroth16Verifier(dummyVerifier_);
        vkHash = vkHash_;

        usdcZeros[0] = 0;
        optionZeros[0] = 0;
        for (uint256 level = 0; level < DEPTH; level++) {
            uint256[2] memory pair;
            pair[0] = usdcZeros[level];
            pair[1] = usdcZeros[level];
            usdcZeros[level + 1] = PoseidonT3.hash(pair);
            usdcFilled[level] = usdcZeros[level];
            pair[0] = optionZeros[level];
            pair[1] = optionZeros[level];
            optionZeros[level + 1] = PoseidonT3.hash(pair);
            optionFilled[level] = optionZeros[level];
        }
        usdcRoot = usdcZeros[DEPTH];
        optionRoot = optionZeros[DEPTH];
        _rememberUsdcRoot(usdcRoot);
        _rememberOptionRoot(optionRoot);

        SafeERC20.safeApprove(usdc, vault_, type(uint256).max);
    }

    function usdcPool() external view override returns (address) {
        return address(this);
    }

    function registry() external view override returns (address) {
        return address(registryContract);
    }

    function vault() external view override returns (address) {
        return address(vaultContract);
    }

    function nullifierUsed(bytes32 nullifier) external view override returns (bool) {
        uint256 value = uint256(nullifier);
        return usdcNullifiers[value] || optionNullifiers[value];
    }

    /// @notice Public testnet on-ramp that mints a shielded USDC note into this pool.
    /// A later adapter can source notes from ShadePoolV2 after Core review.
    function depositUsdc(uint256 amount, uint256 blinding, uint256 rho, uint256 ownerPub)
        external
        override
        nonReentrant
        returns (uint256 commitment)
    {
        if (amount == 0 || amount > type(uint64).max) revert ValueOutOfRange();
        _field(blinding);
        _field(rho);
        _field(ownerPub);

        SafeERC20.safeTransferFrom(usdc, msg.sender, address(this), amount);

        uint256[6] memory preimage;
        preimage[0] = DOMAIN_USDC_COMMITMENT;
        preimage[1] = amount;
        preimage[2] = blinding;
        preimage[3] = rho;
        preimage[4] = ownerPub;
        preimage[5] = _assetTag(USDC_ASSET, block.chainid);
        commitment = PoseidonT7.hash(preimage);
        uint256 index = usdcNextIndex;
        _insertUsdc(commitment);
        emit UsdcDeposited(commitment, amount, usdcRoot, index);
    }

    function recordSettlementPrice(bytes32 marketId) external override nonReentrant returns (uint256 settlementPrice) {
        IOptionMarketRegistry.Market memory market = registryContract.getMarket(marketId);
        if (!market.listed) revert UnknownMarket();
        if (block.timestamp < market.expiry) revert ExpiryNotReached();
        settlementPrice = registryContract.recordSettlementPrice(marketId);
        emit SettlementRecorded(marketId, settlementPrice);
    }

    function spendPremium(
        bytes32 marketId,
        bool isCall,
        bytes32 usdcNullifier,
        bytes32 optionCommitment,
        bytes32 changeCommitment,
        bytes calldata proof
    ) external override nonReentrant {
        (Groth16Proof memory decoded, uint256[7] memory pubSignals, address relayer, address recipient) =
            abi.decode(proof, (Groth16Proof, uint256[7], address, address));
        if (pubSignals[1] != uint256(usdcNullifier)) revert BadProofEncoding();
        if (pubSignals[2] != uint256(optionCommitment)) revert BadProofEncoding();
        if (pubSignals[3] != uint256(changeCommitment)) revert BadProofEncoding();
        _openSpread(decoded, pubSignals, marketId, isCall, relayer, recipient);
    }

    function openSpread(
        Groth16Proof calldata proof,
        uint256[7] calldata pubSignals,
        bytes32 marketId,
        bool isCall,
        address relayer,
        address recipient
    ) external override nonReentrant {
        _openSpread(proof, pubSignals, marketId, isCall, relayer, recipient);
    }

    function _openSpread(
        Groth16Proof memory proof,
        uint256[7] memory pubSignals,
        bytes32 marketId,
        bool isCall,
        address relayer,
        address recipient
    ) internal {
        for (uint256 i = 0; i < 7; i++) {
            _field(pubSignals[i]);
        }
        uint256 root = pubSignals[0];
        uint256 nullifier = pubSignals[1];
        uint256 optionCommitment = pubSignals[2];
        uint256 changeCommitment = pubSignals[3];
        uint256 premium = pubSignals[4];
        uint256 fee = pubSignals[5];
        if (premium == 0 || premium > type(uint64).max) revert ValueOutOfRange();
        if (fee > type(uint64).max) revert ValueOutOfRange();
        if (!knownUsdcRoots[root]) revert UnknownRoot();
        if (usdcNullifiers[nullifier]) revert NullifierSpent();

        IOptionMarketRegistry.Market memory market = registryContract.getMarket(marketId);
        if (!market.listed) revert UnknownMarket();
        if (market.paused) revert MarketPaused();
        if (market.settled) revert MarketSettled();
        if (block.timestamp >= market.expiry) revert ExpiryPassed();

        uint256 expected = _extDataHash(marketId, isCall, market, premium, fee, relayer, recipient);
        if (pubSignals[6] != expected) revert ExtDataMismatch();
        if (!_verifyMemory7(joinSplitVerifier, proof, pubSignals)) revert InvalidProof();

        usdcNullifiers[nullifier] = true;

        uint256 cash = _usdcBalance();
        if (cash < premium + fee) revert InsufficientPoolCash();
        vaultContract.collectPremium(address(this), premium);
        vaultContract.lockCollateral(marketId, market.maxPayout);
        if (fee != 0) SafeERC20.safeTransfer(usdc, relayer, fee);

        _insertOption(optionCommitment);
        _insertUsdc(changeCommitment);
        openNotes[marketId] += 1;
        emit PremiumSpent(bytes32(optionCommitment), bytes32(changeCommitment), marketId);
    }

    function claim(bytes32 marketId, bytes32 optionNullifier, bytes32 payoutCommitment, bytes calldata proof)
        external
        override
        nonReentrant
    {
        (
            Groth16Proof memory decoded,
            uint256[6] memory pubSignals,
            bool isCall,
            uint256 fee,
            address relayer,
            address recipient
        ) = abi.decode(proof, (Groth16Proof, uint256[6], bool, uint256, address, address));
        if (pubSignals[1] != uint256(optionNullifier)) revert BadProofEncoding();
        if (pubSignals[2] != uint256(payoutCommitment)) revert BadProofEncoding();
        _settleNote(decoded, pubSignals, marketId, isCall, fee, relayer, recipient);
    }

    function claimSpread(
        Groth16Proof calldata proof,
        uint256[6] calldata pubSignals,
        bytes32 marketId,
        bool isCall,
        uint256 fee,
        address relayer,
        address recipient
    ) external override nonReentrant {
        Groth16Proof memory decoded = Groth16Proof({pA: proof.pA, pB: proof.pB, pC: proof.pC});
        uint256[6] memory signals;
        for (uint256 i = 0; i < 6; i++) {
            signals[i] = pubSignals[i];
        }
        _settleNote(decoded, signals, marketId, isCall, fee, relayer, recipient);
    }

    function dummyClaim(bytes32 optionNullifier, bytes calldata proof) external override nonReentrant {
        (
            Groth16Proof memory decoded,
            uint256[4] memory pubSignals,
            bytes32 marketId,
            bool isCall,
            uint256 fee,
            address relayer,
            address recipient
        ) = abi.decode(proof, (Groth16Proof, uint256[4], bytes32, bool, uint256, address, address));
        if (pubSignals[1] != uint256(optionNullifier)) revert BadProofEncoding();
        _settleDummy(decoded, pubSignals, marketId, isCall, fee, relayer, recipient);
    }

    function dummyClaimSpread(
        Groth16Proof calldata proof,
        uint256[4] calldata pubSignals,
        bytes32 marketId,
        bool isCall,
        uint256 fee,
        address relayer,
        address recipient
    ) external override nonReentrant {
        Groth16Proof memory decoded = Groth16Proof({pA: proof.pA, pB: proof.pB, pC: proof.pC});
        uint256[4] memory signals;
        for (uint256 i = 0; i < 4; i++) {
            signals[i] = pubSignals[i];
        }
        _settleDummy(decoded, signals, marketId, isCall, fee, relayer, recipient);
    }

    function _settleNote(
        Groth16Proof memory proof,
        uint256[6] memory pubSignals,
        bytes32 marketId,
        bool isCall,
        uint256 fee,
        address relayer,
        address recipient
    ) internal {
        for (uint256 i = 0; i < 6; i++) {
            _field(pubSignals[i]);
        }
        _field(fee);
        if (fee > type(uint64).max) revert ValueOutOfRange();
        if (pubSignals[3] > type(uint64).max) revert ValueOutOfRange();

        uint256 root = pubSignals[0];
        uint256 nullifier = pubSignals[1];
        uint256 payoutCommitment = pubSignals[2];
        uint256 payout = pubSignals[3];
        uint256 settlementPrice = pubSignals[4];
        if (!knownOptionRoots[root]) revert UnknownRoot();
        if (optionNullifiers[nullifier]) revert NullifierSpent();

        IOptionMarketRegistry.Market memory market = registryContract.getMarket(marketId);
        if (!market.listed) revert UnknownMarket();
        if (market.paused) revert MarketPaused();
        if (!market.settled) revert MarketNotSettled();
        if (settlementPrice != market.settlementPrice) revert SettlementMismatch();
        if (openNotes[marketId] == 0) revert NoOpenNote();

        uint256 expectedPayout = registryContract.computeSpreadPayout(
            isCall, market.strikeLow, market.strikeHigh, market.settlementPrice, market.size
        );
        if (payout != expectedPayout) revert PayoutMismatch();
        if (payout > market.maxPayout) revert PayoutMismatch();

        uint256 expected = _extDataHash(marketId, isCall, market, 0, fee, relayer, recipient);
        if (pubSignals[5] != expected) revert ExtDataMismatch();
        if (!_verifyMemory6(settleVerifier, proof, pubSignals)) revert InvalidProof();

        optionNullifiers[nullifier] = true;
        openNotes[marketId] -= 1;

        vaultContract.paySettlement(marketId, address(this), payout, market.maxPayout);
        if (fee != 0) {
            if (_usdcBalance() < fee) revert InsufficientPoolCash();
            SafeERC20.safeTransfer(usdc, relayer, fee);
        }
        _insertUsdc(payoutCommitment);
        emit OptionClaimed(bytes32(nullifier), bytes32(payoutCommitment), payout);
    }

    function _settleDummy(
        Groth16Proof memory proof,
        uint256[4] memory pubSignals,
        bytes32 marketId,
        bool isCall,
        uint256 fee,
        address relayer,
        address recipient
    ) internal {
        for (uint256 i = 0; i < 4; i++) {
            _field(pubSignals[i]);
        }
        _field(fee);
        if (fee > type(uint64).max) revert ValueOutOfRange();

        uint256 root = pubSignals[0];
        uint256 nullifier = pubSignals[1];
        uint256 payoutCommitment = pubSignals[2];
        if (!knownOptionRoots[root]) revert UnknownRoot();
        if (optionNullifiers[nullifier]) revert NullifierSpent();

        IOptionMarketRegistry.Market memory market = registryContract.getMarket(marketId);
        if (!market.listed) revert UnknownMarket();
        if (market.paused) revert MarketPaused();
        if (!market.settled) revert MarketNotSettled();
        if (openNotes[marketId] == 0) revert NoOpenNote();

        uint256 expected = _extDataHash(marketId, isCall, market, 0, fee, relayer, recipient);
        if (pubSignals[3] != expected) revert ExtDataMismatch();
        if (!_verifyMemory4(dummyVerifier, proof, pubSignals)) revert InvalidProof();

        optionNullifiers[nullifier] = true;
        openNotes[marketId] -= 1;

        vaultContract.paySettlement(marketId, address(this), 0, market.maxPayout);
        if (fee != 0) {
            if (_usdcBalance() < fee) revert InsufficientPoolCash();
            SafeERC20.safeTransfer(usdc, relayer, fee);
        }
        _insertUsdc(payoutCommitment);
        emit DummyClaimed(bytes32(nullifier));
    }

    function extDataHash(
        bytes32 marketId,
        bool isCall,
        uint256 premium,
        uint256 fee,
        address relayer,
        address recipient
    ) external view returns (uint256) {
        IOptionMarketRegistry.Market memory market = registryContract.getMarket(marketId);
        if (!market.listed) revert UnknownMarket();
        return _extDataHash(marketId, isCall, market, premium, fee, relayer, recipient);
    }

    function _extDataHash(
        bytes32 marketId,
        bool isCall,
        IOptionMarketRegistry.Market memory market,
        uint256 premium,
        uint256 fee,
        address relayer,
        address recipient
    ) internal view returns (uint256) {
        uint256 marketRaw = uint256(marketId);
        uint256 poolRaw = uint256(uint160(address(this)));
        uint256 relayerRaw = uint256(uint160(relayer));
        uint256 recipientRaw = uint256(uint160(recipient));
        uint256 longStrike = isCall ? market.strikeLow : market.strikeHigh;
        uint256 shortStrike = isCall ? market.strikeHigh : market.strikeLow;

        uint256[6] memory b0;
        b0[0] = DOMAIN_EXT;
        b0[1] = marketRaw & MASK128;
        b0[2] = marketRaw >> 128;
        b0[3] = isCall ? 1 : 0;
        b0[4] = longStrike;
        b0[5] = shortStrike;
        uint256 h0 = PoseidonT7.hash(b0);

        uint256[6] memory b1;
        b1[0] = h0;
        b1[1] = market.size;
        b1[2] = premium;
        b1[3] = fee;
        b1[4] = market.expiry;
        b1[5] = block.chainid;
        uint256 h1 = PoseidonT7.hash(b1);

        uint256[6] memory b2;
        b2[0] = h1;
        b2[1] = poolRaw & MASK128;
        b2[2] = poolRaw >> 128;
        b2[3] = relayerRaw & MASK128;
        b2[4] = relayerRaw >> 128;
        b2[5] = recipientRaw & MASK128;
        uint256 h2 = PoseidonT7.hash(b2);

        uint256[2] memory b3;
        b3[0] = h2;
        b3[1] = recipientRaw >> 128;
        return PoseidonT3.hash(b3);
    }

    function _assetTag(uint256 id, uint256 chainHome) internal pure returns (uint256) {
        uint256[2] memory assetPair;
        assetPair[0] = DOMAIN_ASSET;
        assetPair[1] = id;
        uint256[2] memory chainPair;
        chainPair[0] = DOMAIN_CHAIN;
        chainPair[1] = chainHome;
        uint256[2] memory packed;
        packed[0] = PoseidonT3.hash(assetPair);
        packed[1] = PoseidonT3.hash(chainPair);
        return PoseidonT3.hash(packed);
    }

    function _insertUsdc(uint256 leaf) internal {
        if (usdcNextIndex >= 2 ** DEPTH) revert TreeFull();
        usdcRoot = _insert(leaf, usdcNextIndex, usdcFilled, usdcZeros);
        usdcNextIndex += 1;
        _rememberUsdcRoot(usdcRoot);
    }

    function _insertOption(uint256 leaf) internal {
        if (optionNextIndex >= 2 ** DEPTH) revert TreeFull();
        optionRoot = _insert(leaf, optionNextIndex, optionFilled, optionZeros);
        optionNextIndex += 1;
        _rememberOptionRoot(optionRoot);
    }

    function _insert(uint256 leaf, uint256 index, uint256[20] storage filled, uint256[21] storage zeros)
        internal
        returns (uint256 current)
    {
        current = leaf;
        for (uint256 level = 0; level < DEPTH; level++) {
            if (index % 2 == 0) {
                filled[level] = current;
                uint256[2] memory pair;
                pair[0] = current;
                pair[1] = zeros[level];
                current = PoseidonT3.hash(pair);
            } else {
                uint256[2] memory pair;
                pair[0] = filled[level];
                pair[1] = current;
                current = PoseidonT3.hash(pair);
            }
            index /= 2;
        }
    }

    function _rememberUsdcRoot(uint256 root) internal {
        uint256 cursor = usdcRootCursor;
        uint256 previous = usdcRootHistory[cursor];
        if (previous != 0 && previous != root) {
            knownUsdcRoots[previous] = false;
        }
        usdcRootHistory[cursor] = root;
        knownUsdcRoots[root] = true;
        usdcRootCursor = (cursor + 1) % ROOT_HISTORY;
    }

    function _rememberOptionRoot(uint256 root) internal {
        uint256 cursor = optionRootCursor;
        uint256 previous = optionRootHistory[cursor];
        if (previous != 0 && previous != root) {
            knownOptionRoots[previous] = false;
        }
        optionRootHistory[cursor] = root;
        knownOptionRoots[root] = true;
        optionRootCursor = (cursor + 1) % ROOT_HISTORY;
    }

    function _verifyMemory7(IGroth16Verifier verifier, Groth16Proof memory proof, uint256[7] memory pubSignals)
        internal
        view
        returns (bool)
    {
        uint256[] memory signals = new uint256[](7);
        for (uint256 i = 0; i < 7; i++) {
            signals[i] = pubSignals[i];
        }
        return verifier.verifyProof(proof.pA, proof.pB, proof.pC, signals);
    }

    function _verifyMemory6(IGroth16Verifier verifier, Groth16Proof memory proof, uint256[6] memory pubSignals)
        internal
        view
        returns (bool)
    {
        uint256[] memory signals = new uint256[](6);
        for (uint256 i = 0; i < 6; i++) {
            signals[i] = pubSignals[i];
        }
        return verifier.verifyProof(proof.pA, proof.pB, proof.pC, signals);
    }

    function _verifyMemory4(IGroth16Verifier verifier, Groth16Proof memory proof, uint256[4] memory pubSignals)
        internal
        view
        returns (bool)
    {
        uint256[] memory signals = new uint256[](4);
        for (uint256 i = 0; i < 4; i++) {
            signals[i] = pubSignals[i];
        }
        return verifier.verifyProof(proof.pA, proof.pB, proof.pC, signals);
    }

    function _usdcBalance() internal view returns (uint256) {
        (bool success, bytes memory data) = usdc.staticcall(abi.encodeWithSelector(0x70a08231, address(this)));
        if (!success || data.length < 32) revert InsufficientPoolCash();
        return abi.decode(data, (uint256));
    }

    function _field(uint256 value) internal pure {
        if (value >= BN254_SCALAR_FIELD) revert FieldOverflow();
    }
}
