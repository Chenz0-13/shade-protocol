// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShadrToken} from "../../src/shadr/ShadrToken.sol";

contract ShadrTokenTest is Test {
    ShadrToken internal token;
    address internal alice = address(0xA1);
    address internal bob = address(0xB0B);

    function setUp() public {
        token = new ShadrToken(address(this));
    }

    function testFixedSupplyMintedOnce() public view {
        assertEq(token.totalSupply(), 1_000_000_000e18);
        assertEq(token.balanceOf(address(this)), 1_000_000_000e18);
        assertEq(token.decimals(), 18);
        assertEq(token.symbol(), "SHADR");
    }

    function testNoMintFunctionExists() public {
        (bool ok,) = address(token).call(abi.encodeWithSignature("mint(address,uint256)", alice, 1));
        assertFalse(ok);
    }

    function testBurnShrinksSupplyAndCountsBurned() public {
        token.burn(10e18);
        assertEq(token.totalSupply(), 1_000_000_000e18 - 10e18);
        assertEq(token.totalBurned(), 10e18);
    }

    function testBurnFromNeedsAllowance() public {
        token.transfer(alice, 5e18);
        vm.expectRevert(ShadrToken.InsufficientAllowance.selector);
        token.burnFrom(alice, 1e18);
        vm.prank(alice);
        token.approve(address(this), 2e18);
        token.burnFrom(alice, 2e18);
        assertEq(token.balanceOf(alice), 3e18);
        assertEq(token.allowance(alice, address(this)), 0);
    }

    function testTransferToZeroReverts() public {
        vm.expectRevert(ShadrToken.ZeroAddress.selector);
        token.transfer(address(0), 1);
    }

    function testInfiniteAllowanceIsNotDecremented() public {
        token.transfer(alice, 5e18);
        vm.prank(alice);
        token.approve(bob, type(uint256).max);
        vm.prank(bob);
        token.transferFrom(alice, bob, 1e18);
        assertEq(token.allowance(alice, bob), type(uint256).max);
    }

    function testFuzz_supplyPlusBurnedIsConstant(uint256 sendAmount, uint256 burnAmount) public {
        sendAmount = bound(sendAmount, 0, 1_000_000_000e18);
        token.transfer(alice, sendAmount);
        burnAmount = bound(burnAmount, 0, sendAmount);
        vm.prank(alice);
        token.burn(burnAmount);
        assertEq(token.totalSupply() + token.totalBurned(), token.INITIAL_SUPPLY());
        assertEq(token.balanceOf(alice) + token.balanceOf(address(this)), token.totalSupply());
    }
}
