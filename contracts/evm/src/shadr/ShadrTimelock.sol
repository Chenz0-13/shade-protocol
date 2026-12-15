// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ShadrTimelock
/// @notice The only path to change any SHADR parameter. One proposer (no multisig), a hard-coded
/// 14-day delay so anyone can leave before a change applies, and a fixed ossification time after
/// which nothing can be queued or executed. The target contracts enforce their own hard-coded
/// bounds, so even a hostile proposer can only move values inside those ranges.
contract ShadrTimelock {
    uint256 public constant DELAY = 14 days;
    uint256 public constant GRACE_PERIOD = 14 days;
    /// Ossification can be set at most 3 years out (design: 24 months after mainnet).
    uint256 public constant MAX_OSSIFY_DELAY = 3 * 365 days;

    address public proposer;
    uint256 public immutable ossifyAt;
    mapping(bytes32 => uint256) public eta;

    event Queued(bytes32 indexed id, address indexed target, bytes data, bytes32 salt, uint256 eta);
    event Executed(bytes32 indexed id, address indexed target, bytes data);
    event Cancelled(bytes32 indexed id);
    event ProposerChanged(address indexed previous, address indexed next);

    error NotProposer();
    error NotSelf();
    error Ossified();
    error BadOssifyTime();
    error BadProposer();
    error AlreadyQueued();
    error NotQueued();
    error NotReady();
    error Stale();
    error CallFailed(bytes reason);

    constructor(address proposer_, uint256 ossifyAt_) {
        if (ossifyAt_ <= block.timestamp + DELAY || ossifyAt_ > block.timestamp + MAX_OSSIFY_DELAY) {
            revert BadOssifyTime();
        }
        // A zero proposer at deployment would ossify the timelock from birth by mistake; use renounce() for that.
        if (proposer_ == address(0)) revert BadProposer();
        proposer = proposer_;
        ossifyAt = ossifyAt_;
        emit ProposerChanged(address(0), proposer_);
    }

    function operationId(address target, bytes calldata data, bytes32 salt) public pure returns (bytes32) {
        return keccak256(abi.encode(target, data, salt));
    }

    function queue(address target, bytes calldata data, bytes32 salt) external returns (bytes32 id) {
        if (msg.sender != proposer) revert NotProposer();
        uint256 when = block.timestamp + DELAY;
        // A change must apply before ossification, never after it.
        if (when > ossifyAt) revert Ossified();
        id = operationId(target, data, salt);
        if (eta[id] != 0) revert AlreadyQueued();
        eta[id] = when;
        emit Queued(id, target, data, salt, when);
    }

    function cancel(bytes32 id) external {
        if (msg.sender != proposer) revert NotProposer();
        if (eta[id] == 0) revert NotQueued();
        delete eta[id];
        emit Cancelled(id);
    }

    /// Anyone can execute a ready operation.
    function execute(address target, bytes calldata data, bytes32 salt) external returns (bytes memory result) {
        bytes32 id = operationId(target, data, salt);
        uint256 when = eta[id];
        if (when == 0) revert NotQueued();
        if (block.timestamp < when) revert NotReady();
        if (block.timestamp > when + GRACE_PERIOD) revert Stale();
        if (block.timestamp > ossifyAt) revert Ossified();
        delete eta[id];
        bool ok;
        (ok, result) = target.call(data);
        if (!ok) revert CallFailed(result);
        emit Executed(id, target, data);
    }

    /// Hand the proposer role to someone else. Only through the timelock itself, so it is public 14 days ahead.
    function setProposer(address next) external {
        if (msg.sender != address(this)) revert NotSelf();
        emit ProposerChanged(proposer, next);
        proposer = next;
    }

    /// Early ossification: the proposer gives up the role forever.
    function renounce() external {
        if (msg.sender != proposer) revert NotProposer();
        emit ProposerChanged(proposer, address(0));
        proposer = address(0);
    }

    function isOssified() external view returns (bool) {
        return proposer == address(0) || block.timestamp > ossifyAt;
    }
}
