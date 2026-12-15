// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title SHADR
/// @notice Fixed-supply ERC-20. All 1,000,000,000 SHADR are created in the constructor and there is
/// no mint function, owner, pause, blacklist or upgrade path. Anyone can burn their own tokens;
/// the FeeRouter, CoverLedger and WorkBond burn buybacks, expired credit, unused caps and slashes.
contract ShadrToken {
    string public constant name = "Shader Protocol";
    string public constant symbol = "SHADR";
    uint8 public constant decimals = 18;
    uint256 public constant INITIAL_SUPPLY = 1_000_000_000e18;

    uint256 public totalSupply;
    /// Cumulative SHADR destroyed. totalSupply + totalBurned == INITIAL_SUPPLY always.
    uint256 public totalBurned;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Burned(address indexed from, uint256 value, uint256 totalBurned);

    error ZeroAddress();
    error InsufficientBalance();
    error InsufficientAllowance();

    constructor(address initialHolder) {
        if (initialHolder == address(0)) revert ZeroAddress();
        totalSupply = INITIAL_SUPPLY;
        balanceOf[initialHolder] = INITIAL_SUPPLY;
        emit Transfer(address(0), initialHolder, INITIAL_SUPPLY);
    }

    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        _spendAllowance(from, value);
        _transfer(from, to, value);
        return true;
    }

    function burn(uint256 value) external {
        _burn(msg.sender, value);
    }

    function burnFrom(address from, uint256 value) external {
        _spendAllowance(from, value);
        _burn(from, value);
    }

    function _spendAllowance(address from, uint256 value) internal {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < value) revert InsufficientAllowance();
            unchecked {
                allowance[from][msg.sender] = allowed - value;
            }
        }
    }

    function _transfer(address from, address to, uint256 value) internal {
        // Sending to address(0) would hide a burn from totalBurned; use burn() instead.
        if (to == address(0)) revert ZeroAddress();
        uint256 bal = balanceOf[from];
        if (bal < value) revert InsufficientBalance();
        unchecked {
            balanceOf[from] = bal - value;
            balanceOf[to] += value;
        }
        emit Transfer(from, to, value);
    }

    function _burn(address from, uint256 value) internal {
        uint256 bal = balanceOf[from];
        if (bal < value) revert InsufficientBalance();
        unchecked {
            balanceOf[from] = bal - value;
            totalSupply -= value;
            totalBurned += value;
        }
        emit Transfer(from, address(0), value);
        emit Burned(from, value, totalBurned);
    }
}
