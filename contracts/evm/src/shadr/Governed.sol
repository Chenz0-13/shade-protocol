// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Parameter access for SHADR contracts. After deploy, only the ShadrTimelock may change
/// parameters. A one-off deploy-time initializer can wire contracts and register the first pools,
/// then must call lockInit(); after that the initializer has no power at all.
abstract contract Governed {
    address public immutable timelock;
    address public initializer;

    event InitLocked();

    error NotGoverned();
    error NotInitializer();
    error ZeroAddress();

    constructor(address timelock_) {
        if (timelock_ == address(0)) revert ZeroAddress();
        timelock = timelock_;
        initializer = msg.sender;
    }

    modifier onlyTimelock() {
        if (msg.sender != timelock) revert NotGoverned();
        _;
    }

    /// Timelock, or the initializer before lockInit().
    modifier onlyGoverned() {
        if (msg.sender != timelock && (msg.sender != initializer || initializer == address(0))) revert NotGoverned();
        _;
    }

    modifier onlyInitializer() {
        if (msg.sender != initializer || initializer == address(0)) revert NotInitializer();
        _;
    }

    function lockInit() external onlyInitializer {
        initializer = address(0);
        emit InitLocked();
    }
}
