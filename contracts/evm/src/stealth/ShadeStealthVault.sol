// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadePoolV2} from "../pq/pool/ShadePoolV2.sol";

/// @title ShadeStealthVault
/// @notice One-shot CREATE2 receiver for a ShadePoolV2 stealth withdrawal.
/// The vault address is a commitment to the stealth payout fields, so the Core pool proof
/// (which binds recipient, relayer and fee) also binds schemeId, ephemeralPubKey and metadata.
/// Testnet only, unaudited.
contract ShadeStealthVault {
    address public immutable factory;

    error NotFactory();
    error TransferFailed();
    error ZeroStealthAddress();

    constructor() {
        factory = msg.sender;
    }

    receive() external payable {}

    /// Pull any claimable pool balance, then forward the vault's ETH or token balance to `stealthAddress`.
    function deliver(ShadePoolV2 pool, address stealthAddress) external {
        if (msg.sender != factory) revert NotFactory();
        if (stealthAddress == address(0)) revert ZeroStealthAddress();
        if (pool.owed(address(this)) != 0) {
            pool.claim();
        }
        address asset = pool.asset();
        if (asset == address(0)) {
            uint256 value = address(this).balance;
            if (value == 0) return;
            (bool ok,) = stealthAddress.call{value: value}("");
            if (!ok) revert TransferFailed();
            return;
        }
        uint256 bal = _balanceOf(asset, address(this));
        if (bal == 0) return;
        if (!_transfer(asset, stealthAddress, bal)) revert TransferFailed();
    }

    function _transfer(address token, address to, uint256 amount) internal returns (bool) {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), to)
            mstore(add(p, 36), amount)
            let out := add(p, 96)
            mstore(0x40, add(out, 32))
            success := call(gas(), token, 0, p, 68, out, 32)
            size := returndatasize()
            word := mload(out)
        }
        if (!success) return false;
        if (size == 0) return true;
        return size >= 32 && word == 1;
    }

    function _balanceOf(address token, address who) internal view returns (uint256 bal) {
        bool ok;
        uint256 size;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, 0x70a0823100000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), who)
            let out := add(p, 64)
            mstore(0x40, add(out, 32))
            ok := staticcall(gas(), token, p, 36, out, 32)
            size := returndatasize()
            bal := mload(out)
        }
        if (!ok || size < 32) revert TransferFailed();
    }
}
