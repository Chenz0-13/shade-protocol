// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadePoolV2} from "../pq/pool/ShadePoolV2.sol";

interface IERC20Sweep {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
}

interface IERC2612Sweep {
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;
}

/// @title ShadeStealthSweeper
/// @notice Gasless ERC-20 sweep from a stealth address that holds tokens and 0 ETH.
/// The stealth key signs an EIP-712 authorization. A relayer submits the transaction, pays gas,
/// and may take a capped fee. Optional re-shielding deposits the remainder back into ShadePoolV2.
/// Testnet only, unaudited. Financial privacy with user-controlled disclosure.
contract ShadeStealthSweeper {
    bytes32 public constant SWEEP_TYPEHASH = keccak256(
        "StealthSweep(address stealth,address token,address destination,uint256 amount,uint256 fee,uint256 maxFee,address relayer,uint256 nonce,uint256 deadline,bool reshield,bytes32 commitmentHash)"
    );
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("ShadeStealthSweeper");
    bytes32 private constant VERSION_HASH = keccak256("1");
    uint256 private constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    mapping(address stealth => mapping(uint256 nonce => bool used)) public nonceUsed;

    uint256 private entered = 1;

    event Swept(
        address indexed stealth,
        address indexed token,
        address indexed destination,
        uint256 amount,
        uint256 fee,
        address relayer,
        bool reshield
    );

    error Reentrancy();
    error Expired();
    error NonceUsed();
    error BadSignature();
    error WrongSigner();
    error FeeTooHigh();
    error FeeExceedsAmount();
    error BadAmount();
    error BadDestination();
    error RelayerMismatch();
    error TransferFailed();
    error ZeroAddress();
    error WrongPoolAsset();
    error BadBond();

    struct SweepAuth {
        address stealth;
        address token;
        address destination;
        uint256 amount;
        uint256 fee;
        uint256 maxFee;
        address relayer;
        uint256 nonce;
        uint256 deadline;
        bool reshield;
        uint256[8] commitment;
    }

    modifier nonReentrant() {
        if (entered != 1) revert Reentrancy();
        entered = 2;
        _;
        entered = 1;
    }

    function domainSeparator() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    function hashSweep(SweepAuth calldata auth) public view returns (bytes32) {
        bytes32 commitmentHash = keccak256(abi.encodePacked(auth.commitment));
        bytes32 structHash = keccak256(
            abi.encode(
                SWEEP_TYPEHASH,
                auth.stealth,
                auth.token,
                auth.destination,
                auth.amount,
                auth.fee,
                auth.maxFee,
                auth.relayer,
                auth.nonce,
                auth.deadline,
                auth.reshield,
                commitmentHash
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(), structHash));
    }

    /// Sweep using an existing allowance from the stealth address to this contract.
    function sweep(SweepAuth calldata auth, bytes calldata signature) external payable nonReentrant {
        _sweep(auth, signature);
    }

    /// EIP-2612 permit, then the same EIP-712 sweep. The stealth address needs 0 ETH.
    function sweepWithPermit(
        SweepAuth calldata auth,
        bytes calldata signature,
        uint256 permitDeadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external payable nonReentrant {
        IERC2612Sweep(auth.token).permit(auth.stealth, address(this), auth.amount, permitDeadline, v, r, s);
        _sweep(auth, signature);
    }

    function _sweep(SweepAuth calldata auth, bytes calldata signature) internal {
        if (auth.stealth == address(0) || auth.token == address(0)) revert ZeroAddress();
        if (block.timestamp > auth.deadline) revert Expired();
        if (nonceUsed[auth.stealth][auth.nonce]) revert NonceUsed();
        if (auth.amount == 0) revert BadAmount();
        if (auth.fee > auth.maxFee) revert FeeTooHigh();
        if (auth.fee > auth.amount) revert FeeExceedsAmount();
        if (auth.relayer != address(0) && auth.relayer != msg.sender) revert RelayerMismatch();
        if (!auth.reshield && auth.destination == address(0)) revert BadDestination();

        address signer = _recover(hashSweep(auth), signature);
        if (signer != auth.stealth) revert WrongSigner();
        nonceUsed[auth.stealth][auth.nonce] = true;

        // The stealth key signed this sweep. `from` is that signer, not an arbitrary address.
        // slither-disable-next-line arbitrary-send-erc20
        if (!IERC20Sweep(auth.token).transferFrom(auth.stealth, address(this), auth.amount)) revert TransferFailed();

        if (auth.fee != 0) {
            if (!IERC20Sweep(auth.token).transfer(msg.sender, auth.fee)) revert TransferFailed();
        }
        uint256 remainder = auth.amount - auth.fee;
        if (auth.reshield) {
            ShadePoolV2 pool = ShadePoolV2(payable(auth.destination));
            if (pool.asset() != auth.token) revert WrongPoolAsset();
            if (msg.value != pool.depositBond()) revert BadBond();
            if (!IERC20Sweep(auth.token).approve(address(pool), remainder)) revert TransferFailed();
            pool.depositToken{value: msg.value}(auth.commitment, remainder);
        } else {
            if (msg.value != 0) revert BadBond();
            if (remainder != 0) {
                if (!IERC20Sweep(auth.token).transfer(auth.destination, remainder)) revert TransferFailed();
            }
        }

        emit Swept(auth.stealth, auth.token, auth.destination, auth.amount, auth.fee, msg.sender, auth.reshield);
    }

    function _recover(bytes32 digest, bytes calldata sig) internal pure returns (address signer) {
        if (sig.length != 65) revert BadSignature();
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (uint256(s) > HALF_N || (v != 27 && v != 28)) revert BadSignature();
        signer = ecrecover(digest, v, r, s);
        if (signer == address(0)) revert BadSignature();
    }
}
