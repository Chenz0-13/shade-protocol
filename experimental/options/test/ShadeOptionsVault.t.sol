// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, stdError} from "forge-std/Test.sol";
import {ShadeOptionsVault} from "../src/ShadeOptionsVault.sol";
import {IShadeOptionsVault} from "../src/interfaces/IShadeOptionsVault.sol";
import {VaultMath} from "../src/libraries/VaultMath.sol";
import {OptionMarketRegistry} from "../src/OptionMarketRegistry.sol";
import {IOptionMarketRegistry} from "../src/interfaces/IOptionMarketRegistry.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

/// @notice Reenters the vault from the USDC transfer hook and records the guard error.
contract ReenteringUSDC is MockUSDC {
    address public vault;
    bool public armed;
    bool public sawReentrancy;

    constructor() MockUSDC(6) {}

    function arm(address vault_) external {
        vault = vault_;
        armed = true;
        sawReentrancy = false;
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        if (armed) {
            armed = false;
            try ShadeOptionsVault(vault).deposit(1, address(this)) {
                sawReentrancy = false;
            } catch (bytes memory err) {
                sawReentrancy = _isReentrancy(err);
            }
        }
        _move(msg.sender, to, amount);
        return true;
    }

    function _isReentrancy(bytes memory err) private pure returns (bool) {
        if (err.length < 4) return false;
        bytes4 selector;
        assembly {
            selector := mload(add(err, 32))
        }
        return selector == ShadeOptionsVault.Reentrancy.selector;
    }
}

/// @notice External wrapper so overflow reverts are calls, not inlined library panics.
contract VaultMathHarness {
    function mulDiv(uint256 x, uint256 y, uint256 denominator, bool roundUp) external pure returns (uint256) {
        return VaultMath.mulDiv(x, y, denominator, roundUp);
    }
}

/// @notice Unit, fuzz, and registry integration tests for the experimental options vault.
/// Testnet only, unaudited.
contract ShadeOptionsVaultTest is Test {
    uint256 internal constant USDC = 1e6;

    ShadeOptionsVault internal vault;
    MockUSDC internal usdc;

    address internal owner = address(0xA11CE);
    address internal pool = address(0xBEEF);
    address internal lp = address(0x1111);
    address internal lp2 = address(0x1112);
    address internal buyer = address(0x2222);
    address internal receiver = address(0x3333);
    address internal stranger = address(0xB0B);

    function setUp() public {
        usdc = new MockUSDC(6);
        vault = new ShadeOptionsVault(address(usdc), owner, pool);
    }

    function test_constructorSetsAssetOwnerAndDefaultUtilization() public view {
        assertEq(vault.asset(), address(usdc));
        assertEq(vault.owner(), owner);
        assertEq(vault.optionsPool(), pool);
        assertEq(vault.maxUtilizationBps(), 8_000);
        assertEq(vault.decimals(), 12);
        assertEq(usdc.decimals(), 6);
        assertEq(vault.lockedCollateral(), 0);
        assertEq(vault.reservedCollateral(), 0);
        assertEq(vault.availableLiquidity(), 0);
    }

    function test_constructorRejectsZeroAddressesAndBadDecimals() public {
        vm.expectRevert(ShadeOptionsVault.ZeroAddress.selector);
        new ShadeOptionsVault(address(0), owner, pool);

        vm.expectRevert(ShadeOptionsVault.ZeroAddress.selector);
        new ShadeOptionsVault(address(usdc), address(0), pool);

        MockUSDC wrong = new MockUSDC(18);
        vm.expectRevert(ShadeOptionsVault.BadAsset.selector);
        new ShadeOptionsVault(address(wrong), owner, pool);
    }

    function test_depositMintWithdrawRedeemHappyPath() public {
        uint256 assets = 5_000 * USDC;
        _fund(lp, assets);

        vm.startPrank(lp);
        uint256 shares = vault.deposit(assets, lp);
        assertEq(shares, vault.previewDeposit(assets));
        assertEq(shares, assets * 1e6);
        assertEq(vault.balanceOf(lp), shares);
        assertEq(vault.totalAssets(), assets);
        assertEq(usdc.balanceOf(address(vault)), assets);

        uint256 halfAssets = 2_000 * USDC;
        uint256 burned = vault.withdraw(halfAssets, lp, lp);
        assertEq(burned, vault.previewWithdraw(halfAssets));
        assertEq(usdc.balanceOf(lp), halfAssets);

        uint256 remaining = vault.balanceOf(lp);
        uint256 redeemed = vault.redeem(remaining, lp, lp);
        vm.stopPrank();

        assertEq(vault.balanceOf(lp), 0);
        assertEq(vault.totalSupply(), 0);
        assertLe(usdc.balanceOf(lp), assets);
        assertGe(usdc.balanceOf(lp) + 2, assets);
        assertEq(redeemed + halfAssets + 2 >= assets, true);
    }

    function test_mintPullsCeilAssetsAndSecondDepositorIsFair() public {
        uint256 first = 1_000 * USDC;
        _fund(lp, first);
        vm.prank(lp);
        uint256 shares = vault.deposit(first, lp);

        uint256 secondShares = shares;
        uint256 quoted = vault.previewMint(secondShares);
        _fund(lp2, quoted + 1);
        vm.prank(lp2);
        uint256 paid = vault.mint(secondShares, lp2);

        assertEq(paid, quoted);
        assertEq(vault.balanceOf(lp), vault.balanceOf(lp2));
        uint256 assets1 = vault.convertToAssets(vault.balanceOf(lp));
        uint256 assets2 = vault.convertToAssets(vault.balanceOf(lp2));
        assertApproxEqAbs(assets1, assets2, 2);
        assertApproxEqAbs(assets1, first, 2);
    }

    function test_withdrawAndRedeemOnBehalfSpendAllowance() public {
        uint256 assets = 1_000 * USDC;
        _fund(lp, assets);
        vm.startPrank(lp);
        vault.deposit(assets, lp);
        vault.approve(stranger, type(uint256).max);
        vm.stopPrank();

        uint256 pull = 100 * USDC;
        vm.prank(stranger);
        vault.withdraw(pull, stranger, lp);
        assertEq(usdc.balanceOf(stranger), pull);

        uint256 shares = vault.balanceOf(lp) / 2;
        vm.prank(stranger);
        uint256 got = vault.redeem(shares, receiver, lp);
        assertEq(usdc.balanceOf(receiver), got);
        assertGt(got, 0);
    }

    function test_withdrawOnBehalfRevertsWithoutAllowance() public {
        _deposit(lp, 100 * USDC);
        vm.prank(stranger);
        vm.expectRevert(ShadeOptionsVault.InsufficientAllowance.selector);
        vault.withdraw(1 * USDC, stranger, lp);
    }

    function test_sixDecimalSharePriceIsOneUsdcPerMillionShares() public {
        _deposit(lp, 1 * USDC);
        assertEq(vault.balanceOf(lp), 1_000_000_000_000);
        assertEq(vault.convertToAssets(vault.balanceOf(lp)), 1 * USDC);
        assertEq(vault.convertToShares(1 * USDC), 1_000_000_000_000);
    }

    function test_reserveAndReleaseUnattributedCollateral() public {
        _deposit(lp, 10_000 * USDC);

        vm.startPrank(pool);
        vault.reserveCollateral(8_000 * USDC);
        assertEq(vault.reservedCollateral(), 8_000 * USDC);
        assertEq(vault.lockedCollateral(), 8_000 * USDC);
        assertEq(vault.availableLiquidity(), 2_000 * USDC);
        assertEq(vault.unattributedCollateral(), 8_000 * USDC);

        vault.releaseCollateral(3_000 * USDC);
        vm.stopPrank();

        assertEq(vault.reservedCollateral(), 5_000 * USDC);
        assertEq(vault.availableLiquidity(), 5_000 * USDC);
        assertEq(vault.totalAssets(), 10_000 * USDC);
    }

    function test_reserveExactCapSucceedsAndOneOverReverts() public {
        uint256 assets = 10_000 * USDC;
        _deposit(lp, assets);
        uint256 cap = assets * 8_000 / 10_000;

        vm.prank(pool);
        vault.reserveCollateral(cap);
        assertEq(vault.reservedCollateral(), cap);

        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.UtilizationExceeded.selector);
        vault.reserveCollateral(1);
    }

    function test_reserveAboveAvailableReverts() public {
        _deposit(lp, 100 * USDC);
        vm.prank(owner);
        vault.setMaxUtilizationBps(9_500);

        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.InsufficientLiquidity.selector);
        vault.reserveCollateral(101 * USDC);
    }

    function test_releaseAboveReservedReverts() public {
        _deposit(lp, 1_000 * USDC);
        vm.prank(pool);
        vault.reserveCollateral(100 * USDC);

        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.InsufficientReserved.selector);
        vault.releaseCollateral(101 * USDC);
    }

    function test_lockAndReleaseMarketCollateralPaysThePool() public {
        _deposit(lp, 1_000 * USDC);
        bytes32 marketId = keccak256("BTC-CALL");

        vm.startPrank(pool);
        vault.lockCollateral(marketId, 100 * USDC);
        assertEq(vault.collateralByMarket(marketId), 100 * USDC);
        assertEq(vault.marketLockedTotal(), 100 * USDC);
        assertEq(vault.unattributedCollateral(), 0);

        uint256 poolBefore = usdc.balanceOf(pool);
        vault.releaseCollateral(marketId, 40 * USDC, 60 * USDC);
        vm.stopPrank();

        assertEq(usdc.balanceOf(pool) - poolBefore, 60 * USDC);
        assertEq(vault.collateralByMarket(marketId), 0);
        assertEq(vault.reservedCollateral(), 0);
        assertEq(vault.totalAssets(), 940 * USDC);
        assertEq(vault.availableLiquidity(), vault.totalAssets());
    }

    function test_marketReleaseCannotUseAnotherMarketsLock() public {
        _deposit(lp, 1_000 * USDC);
        bytes32 btc = keccak256("BTC");
        bytes32 eth = keccak256("ETH");

        vm.startPrank(pool);
        vault.lockCollateral(btc, 100 * USDC);
        vault.lockCollateral(eth, 100 * USDC);
        vm.expectRevert(ShadeOptionsVault.InsufficientMarketCollateral.selector);
        vault.releaseCollateral(btc, 150 * USDC, 0);
        vm.stopPrank();
    }

    function test_unattributedReleaseCannotConsumeMarketLock() public {
        _deposit(lp, 1_000 * USDC);
        vm.startPrank(pool);
        vault.lockCollateral(keccak256("BTC"), 100 * USDC);
        vm.expectRevert(ShadeOptionsVault.InsufficientReserved.selector);
        vault.releaseCollateral(1);
        vm.expectRevert(ShadeOptionsVault.InsufficientReserved.selector);
        vault.paySettlement(receiver, 1, 1);
        vm.stopPrank();
    }

    function test_paySettlementFullPartialAndZeroPayout() public {
        _deposit(lp, 1_000 * USDC);
        vm.prank(pool);
        vault.reserveCollateral(300 * USDC);

        vm.prank(pool);
        vault.paySettlement(receiver, 100 * USDC, 100 * USDC);
        assertEq(usdc.balanceOf(receiver), 100 * USDC);
        assertEq(vault.reservedCollateral(), 200 * USDC);

        vm.prank(pool);
        vault.paySettlement(receiver, 25 * USDC, 100 * USDC);
        assertEq(usdc.balanceOf(receiver), 125 * USDC);
        assertEq(vault.reservedCollateral(), 100 * USDC);
        assertEq(vault.totalAssets(), 875 * USDC);

        uint256 assetsBefore = vault.totalAssets();
        vm.prank(pool);
        vault.paySettlement(receiver, 0, 100 * USDC);
        assertEq(usdc.balanceOf(receiver), 125 * USDC);
        assertEq(vault.totalAssets(), assetsBefore);
        assertEq(vault.reservedCollateral(), 0);
        assertEq(vault.availableLiquidity(), assetsBefore);
    }

    function test_paySettlementRevertsWhenPayoutExceedsRelease() public {
        _deposit(lp, 1_000 * USDC);
        vm.prank(pool);
        vault.reserveCollateral(100 * USDC);

        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.PayoutExceedsRelease.selector);
        vault.paySettlement(receiver, 101 * USDC, 100 * USDC);
    }

    function test_paySettlementMarketEmitsResidualAndPaysReceiver() public {
        _deposit(lp, 1_000 * USDC);
        bytes32 marketId = keccak256("ETH");
        vm.prank(pool);
        vault.lockCollateral(marketId, 100 * USDC);

        vm.prank(pool);
        vault.paySettlement(marketId, receiver, 40 * USDC, 100 * USDC);

        assertEq(usdc.balanceOf(receiver), 40 * USDC);
        assertEq(vault.collateralByMarket(marketId), 0);
        assertEq(vault.reservedCollateral(), 0);
        assertEq(vault.totalAssets(), 960 * USDC);
    }

    function test_paySettlementRejectsVaultAsReceiver() public {
        _deposit(lp, 100 * USDC);
        vm.prank(pool);
        vault.reserveCollateral(10 * USDC);

        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.BadReceiver.selector);
        vault.paySettlement(address(vault), 1 * USDC, 10 * USDC);
    }

    function test_premiumAccruesToSharePriceWithoutMintingShares() public {
        _deposit(lp, 10_000 * USDC);
        uint256 sharesBefore = vault.balanceOf(lp);
        uint256 priceBefore = vault.convertToAssets(sharesBefore);

        _fund(buyer, 250 * USDC);
        vm.prank(pool);
        vault.collectPremium(buyer, 250 * USDC);

        assertEq(vault.balanceOf(lp), sharesBefore);
        assertEq(vault.lifetimePremiums(), 250 * USDC);
        assertEq(vault.totalAssets(), 10_250 * USDC);
        assertGt(vault.convertToAssets(sharesBefore), priceBefore);
        assertApproxEqAbs(vault.convertToAssets(sharesBefore), 10_250 * USDC, 2);

        usdc.mint(address(vault), 50 * USDC);
        vm.prank(pool);
        vault.recordPremium(50 * USDC);
        assertEq(vault.lifetimePremiums(), 300 * USDC);
        assertApproxEqAbs(vault.convertToAssets(vault.balanceOf(lp)), 10_300 * USDC, 2);
    }

    function test_directDonationAccruesToExistingLps() public {
        _deposit(lp, 1_000 * USDC);
        usdc.mint(stranger, 100 * USDC);
        vm.prank(stranger);
        usdc.transfer(address(vault), 100 * USDC);
        assertApproxEqAbs(vault.convertToAssets(vault.balanceOf(lp)), 1_100 * USDC, 2);
    }

    function test_maxWithdrawAndMaxRedeemAreCappedByAvailableLiquidity() public {
        _deposit(lp, 10_000 * USDC);
        _deposit(lp2, 10_000 * USDC);

        vm.prank(pool);
        vault.reserveCollateral(16_000 * USDC);

        assertEq(vault.availableLiquidity(), 4_000 * USDC);
        assertLe(vault.maxWithdraw(lp), vault.availableLiquidity());
        assertLt(vault.maxWithdraw(lp), 10_000 * USDC);
        assertLt(vault.maxRedeem(lp), vault.balanceOf(lp));

        uint256 maxAssets = vault.maxWithdraw(lp);
        vm.prank(lp);
        vault.withdraw(maxAssets, lp, lp);

        uint256 remaining = vault.maxWithdraw(lp);
        vm.prank(lp);
        vm.expectRevert(
            abi.encodeWithSelector(ShadeOptionsVault.ExceededMaxWithdraw.selector, remaining + 1, remaining)
        );
        vault.withdraw(remaining + 1, lp, lp);

        assertGe(vault.totalAssets(), vault.reservedCollateral());
        assertEq(vault.reservedCollateral(), 16_000 * USDC);
        assertEq(vault.availableLiquidity(), vault.totalAssets() - vault.reservedCollateral());
    }

    function test_ownerCanWithdrawIdleBufferWhileSpreadIsReserved() public {
        _deposit(lp, 1_000 * USDC);
        vm.prank(pool);
        vault.lockCollateral(keccak256("BTC"), 800 * USDC);

        uint256 idle = vault.maxRedeem(lp);
        vm.prank(lp);
        uint256 got = vault.redeem(idle, lp, lp);
        assertLe(got, 200 * USDC);
        assertEq(vault.reservedCollateral(), 800 * USDC);
        assertGe(vault.totalAssets(), 800 * USDC);
    }

    function test_utilizationCapIsConfigurableAndBounded() public {
        _deposit(lp, 10_000 * USDC);

        vm.prank(stranger);
        vm.expectRevert(ShadeOptionsVault.NotOwner.selector);
        vault.setMaxUtilizationBps(9_000);

        vm.prank(owner);
        vm.expectRevert(ShadeOptionsVault.BadUtilization.selector);
        vault.setMaxUtilizationBps(9_501);

        vm.prank(owner);
        vault.setMaxUtilizationBps(9_500);
        vm.prank(pool);
        vault.reserveCollateral(9_500 * USDC);
        assertEq(vault.reservedCollateral(), 9_500 * USDC);

        vm.prank(pool);
        vault.releaseCollateral(9_500 * USDC);

        vm.prank(owner);
        vault.setMaxUtilizationBps(0);
        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.UtilizationExceeded.selector);
        vault.reserveCollateral(1);
    }

    function test_unauthorizedCallerRevertsOnCollateralAndAdmin() public {
        _deposit(lp, 100 * USDC);

        vm.startPrank(stranger);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.reserveCollateral(1);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.releaseCollateral(1);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.lockCollateral(keccak256("BTC"), 1);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.releaseCollateral(keccak256("BTC"), 1, 0);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.collectPremium(lp, 1);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.recordPremium(1);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.paySettlement(receiver, 0, 1);
        vm.expectRevert(ShadeOptionsVault.NotOwner.selector);
        vault.pauseDeposits();
        vm.expectRevert(ShadeOptionsVault.NotOwner.selector);
        vault.pauseAll();
        vm.expectRevert(ShadeOptionsVault.NotOwner.selector);
        vault.setOptionsPool(stranger);
        vm.expectRevert(ShadeOptionsVault.NotOwner.selector);
        vault.transferOwner(stranger);
        vm.stopPrank();

        vm.prank(owner);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.reserveCollateral(1);
    }

    function test_pauseDepositsBlocksEntryButNotExitOrSettlement() public {
        _deposit(lp, 1_000 * USDC);
        vm.prank(pool);
        vault.reserveCollateral(100 * USDC);

        vm.prank(owner);
        vault.pauseDeposits();
        assertEq(vault.maxDeposit(lp), 0);
        assertEq(vault.maxMint(lp), 0);

        _fund(lp, 1 * USDC);
        vm.prank(lp);
        vm.expectRevert(ShadeOptionsVault.DepositsArePaused.selector);
        vault.deposit(1 * USDC, lp);

        vm.prank(lp);
        vm.expectRevert(ShadeOptionsVault.DepositsArePaused.selector);
        vault.mint(1, lp);

        uint256 idle = vault.maxWithdraw(lp);
        vm.prank(lp);
        vault.withdraw(idle, lp, lp);

        vm.prank(pool);
        vault.paySettlement(receiver, 0, 100 * USDC);
        assertEq(vault.reservedCollateral(), 0);

        vm.prank(owner);
        vault.unpauseDeposits();
        _fund(lp2, 10 * USDC);
        vm.prank(lp2);
        vault.deposit(10 * USDC, lp2);
        assertGt(vault.balanceOf(lp2), 0);
    }

    function test_pauseAllBlocksLpFlowsWithoutTrappingSettlement() public {
        _deposit(lp, 1_000 * USDC);
        bytes32 marketId = keccak256("SOL");
        vm.prank(pool);
        vault.lockCollateral(marketId, 100 * USDC);

        vm.prank(owner);
        vault.pauseAll();
        assertEq(vault.maxWithdraw(lp), 0);
        assertEq(vault.maxRedeem(lp), 0);
        assertTrue(vault.paused());

        vm.prank(lp);
        vm.expectRevert(ShadeOptionsVault.VaultIsPaused.selector);
        vault.withdraw(1, lp, lp);

        vm.prank(lp);
        vm.expectRevert(ShadeOptionsVault.DepositsArePaused.selector);
        vault.deposit(0, lp);

        _fund(buyer, 5 * USDC);
        vm.prank(pool);
        vault.collectPremium(buyer, 5 * USDC);
        vm.prank(pool);
        vault.paySettlement(marketId, receiver, 20 * USDC, 100 * USDC);

        assertEq(usdc.balanceOf(receiver), 20 * USDC);
        assertEq(vault.reservedCollateral(), 0);
        assertEq(vault.totalAssets(), 985 * USDC);

        vm.prank(lp);
        vm.expectRevert(ShadeOptionsVault.VaultIsPaused.selector);
        vault.redeem(1, lp, lp);

        vm.prank(owner);
        vault.unpauseAll();
        uint256 back = _redeemAll(lp);
        assertApproxEqAbs(back, 985 * USDC, 2);
    }

    function test_zeroAmountsAndOverflowEdges() public {
        _deposit(lp, 100 * USDC);

        vm.startPrank(pool);
        vm.expectRevert(ShadeOptionsVault.ZeroAmount.selector);
        vault.reserveCollateral(0);
        vm.expectRevert(ShadeOptionsVault.ZeroAmount.selector);
        vault.releaseCollateral(0);
        vm.expectRevert(ShadeOptionsVault.ZeroAmount.selector);
        vault.lockCollateral(keccak256("AVAX"), 0);
        vm.expectRevert(ShadeOptionsVault.BadMarket.selector);
        vault.lockCollateral(bytes32(0), 1);
        vm.expectRevert(ShadeOptionsVault.ZeroAmount.selector);
        vault.collectPremium(buyer, 0);
        vm.expectRevert(ShadeOptionsVault.ZeroAmount.selector);
        vault.recordPremium(0);
        vm.expectRevert(ShadeOptionsVault.ZeroAmount.selector);
        vault.paySettlement(receiver, 0, 0);
        vm.stopPrank();

        vm.prank(pool);
        vm.expectRevert(stdError.arithmeticError);
        vault.releaseCollateral(keccak256("AVAX"), type(uint256).max, 1);

        vm.prank(lp);
        uint256 minted = vault.deposit(0, lp);
        assertEq(minted, 0);

        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.InsufficientLiquidity.selector);
        vault.reserveCollateral(type(uint256).max);
    }

    function test_mulDivRoundsAndRevertsOnOverflow() public {
        VaultMathHarness math = new VaultMathHarness();
        assertEq(math.mulDiv(5, 1, 2, false), 2);
        assertEq(math.mulDiv(5, 1, 2, true), 3);

        vm.expectRevert(VaultMath.Overflow.selector);
        math.mulDiv(type(uint256).max, type(uint256).max, 1, false);
        vm.expectRevert(VaultMath.DivisionByZero.selector);
        math.mulDiv(1, 1, 0, false);
    }

    function test_recordPremiumRevertsWhenAmountExceedsAssets() public {
        _deposit(lp, 10 * USDC);
        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.PremiumExceedsAssets.selector);
        vault.recordPremium(11 * USDC);
    }

    function test_setOptionsPoolRotatesTheRole() public {
        vm.prank(owner);
        vault.setOptionsPool(stranger);

        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.NotOptionsPool.selector);
        vault.reserveCollateral(1);

        _deposit(lp, 100 * USDC);
        vm.prank(stranger);
        vault.reserveCollateral(10 * USDC);
        assertEq(vault.reservedCollateral(), 10 * USDC);
    }

    function test_eventsFireOnStateTransitions() public {
        _fund(lp, 1_000 * USDC);
        vm.prank(lp);
        vm.expectEmit(true, true, false, true, address(vault));
        emit IShadeOptionsVault.Deposit(lp, lp, 1_000 * USDC, 1_000 * USDC * 1e6);
        vault.deposit(1_000 * USDC, lp);

        vm.prank(pool);
        vm.expectEmit(false, false, false, true, address(vault));
        emit IShadeOptionsVault.CollateralReserved(100 * USDC);
        vault.reserveCollateral(100 * USDC);

        bytes32 marketId = keccak256("BTC");
        vm.prank(pool);
        vm.expectEmit(true, false, false, true, address(vault));
        emit IShadeOptionsVault.CollateralLocked(marketId, 50 * USDC);
        vault.lockCollateral(marketId, 50 * USDC);

        _fund(buyer, 5 * USDC);
        vm.prank(pool);
        vm.expectEmit(true, false, false, true, address(vault));
        emit IShadeOptionsVault.PremiumCollected(buyer, 5 * USDC);
        vault.collectPremium(buyer, 5 * USDC);

        vm.prank(pool);
        vm.expectEmit(true, false, false, true, address(vault));
        emit IShadeOptionsVault.SettlementPaid(receiver, 20 * USDC, 50 * USDC);
        vault.paySettlement(marketId, receiver, 20 * USDC, 50 * USDC);

        vm.prank(pool);
        vm.expectEmit(false, false, false, true, address(vault));
        emit IShadeOptionsVault.CollateralFreed(100 * USDC);
        vault.releaseCollateral(100 * USDC);

        vm.prank(owner);
        vm.expectEmit(false, false, false, true, address(vault));
        emit IShadeOptionsVault.DepositsPaused(true);
        vault.pauseDeposits();

        vm.prank(owner);
        vm.expectEmit(false, false, false, true, address(vault));
        emit IShadeOptionsVault.VaultPaused(true);
        vault.pauseAll();
    }

    function test_inflationAttackCannotStealNextDeposit() public {
        address attacker = address(0xA77);
        address victim = address(0xB1C);

        usdc.mint(attacker, 1);
        vm.startPrank(attacker);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1, attacker);
        vm.stopPrank();

        uint256 donation = 2_000 * USDC;
        usdc.mint(attacker, donation);
        vm.prank(attacker);
        usdc.transfer(address(vault), donation);

        uint256 victimDeposit = 1_000 * USDC;
        uint256 unprotectedShares = victimDeposit / (1 + donation);
        assertEq(unprotectedShares, 0);

        usdc.mint(victim, victimDeposit);
        vm.startPrank(victim);
        usdc.approve(address(vault), type(uint256).max);
        uint256 victimShares = vault.deposit(victimDeposit, victim);
        vm.stopPrank();

        assertGt(victimShares, 0);
        uint256 victimOut = vault.previewRedeem(victimShares);
        assertGe(victimOut, (victimDeposit * 999) / 1_000);

        uint256 attackerShares = vault.balanceOf(attacker);
        vm.prank(attacker);
        uint256 attackerOut = vault.redeem(attackerShares, attacker, attacker);
        vm.prank(victim);
        victimOut = vault.redeem(victimShares, victim, victim);

        assertGe(victimOut, (victimDeposit * 999) / 1_000);
        assertLe(attackerOut, 1 + donation);
    }

    function test_extremeDonationRevertsInsteadOfMintingZeroShares() public {
        address attacker = address(0xA77);
        address victim = address(0xB1C);
        usdc.mint(attacker, 1);
        vm.startPrank(attacker);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1, attacker);
        vm.stopPrank();

        uint256 victimDeposit = 1_000 * USDC;
        uint256 donation = victimDeposit * 1e6 * 10;
        usdc.mint(attacker, donation);
        vm.prank(attacker);
        usdc.transfer(address(vault), donation);

        usdc.mint(victim, victimDeposit);
        vm.startPrank(victim);
        usdc.approve(address(vault), type(uint256).max);
        vm.expectRevert(ShadeOptionsVault.ZeroShares.selector);
        vault.deposit(victimDeposit, victim);
        vm.stopPrank();

        assertEq(usdc.balanceOf(victim), victimDeposit);
        assertEq(vault.balanceOf(victim), 0);
    }

    function test_reentrancyDuringWithdrawIsRejected() public {
        ReenteringUSDC token = new ReenteringUSDC();
        ShadeOptionsVault guarded = new ShadeOptionsVault(address(token), owner, pool);
        token.mint(lp, 1_000 * USDC);
        vm.startPrank(lp);
        token.approve(address(guarded), type(uint256).max);
        guarded.deposit(1_000 * USDC, lp);
        vm.stopPrank();

        token.arm(address(guarded));
        uint256 sharesBefore = guarded.balanceOf(lp);
        vm.prank(lp);
        guarded.withdraw(100 * USDC, lp, lp);

        assertTrue(token.sawReentrancy());
        assertLt(guarded.balanceOf(lp), sharesBefore);
        assertEq(guarded.reservedCollateral(), 0);
    }

    function testFuzz_reserveReleasePayoutInvariants(
        uint96 depositRaw,
        uint96 reserveRaw,
        uint96 releaseRaw,
        uint96 payoutRaw,
        uint96 premiumRaw
    ) public {
        uint256 depositAmount = bound(depositRaw, 1 * USDC, 50_000_000 * USDC);
        _deposit(lp, depositAmount);

        uint256 cap = depositAmount * vault.maxUtilizationBps() / 10_000;
        uint256 reserveAmount = bound(reserveRaw, 1, cap);
        vm.prank(pool);
        vault.reserveCollateral(reserveAmount);

        uint256 premium = bound(premiumRaw, 0, 1_000_000 * USDC);
        if (premium > 0) {
            _fund(buyer, premium);
            vm.prank(pool);
            vault.collectPremium(buyer, premium);
        }

        uint256 releaseAmount = bound(releaseRaw, 1, reserveAmount);
        uint256 payout = bound(payoutRaw, 0, releaseAmount);
        uint256 receiverBefore = usdc.balanceOf(receiver);

        vm.prank(pool);
        vault.paySettlement(receiver, payout, releaseAmount);

        assertLe(payout, releaseAmount);
        assertLe(vault.reservedCollateral(), vault.totalAssets());
        assertEq(vault.availableLiquidity(), vault.totalAssets() - vault.reservedCollateral());
        assertEq(vault.reservedCollateral(), reserveAmount - releaseAmount);
        assertEq(vault.totalAssets(), depositAmount + premium - payout);
        assertEq(usdc.balanceOf(receiver) - receiverBefore, payout);
    }

    function testFuzz_withdrawNeverBreaksReservation(uint96 depositRaw, uint96 reserveRaw, uint96 withdrawRaw) public {
        uint256 depositAmount = bound(depositRaw, 1 * USDC, 20_000_000 * USDC);
        _deposit(lp, depositAmount);

        uint256 cap = depositAmount * vault.maxUtilizationBps() / 10_000;
        vm.assume(cap > 1);
        uint256 reserveAmount = bound(reserveRaw, 1, cap);
        vm.prank(pool);
        vault.reserveCollateral(reserveAmount);

        uint256 maxOut = vault.maxWithdraw(lp);
        uint256 want = bound(withdrawRaw, 0, maxOut);
        if (want > 0) {
            vm.prank(lp);
            vault.withdraw(want, lp, lp);
        }

        assertEq(vault.reservedCollateral(), reserveAmount);
        assertLe(vault.reservedCollateral(), vault.totalAssets());
        assertEq(vault.availableLiquidity(), vault.totalAssets() - vault.reservedCollateral());
        assertLe(vault.maxWithdraw(lp), vault.availableLiquidity());
    }

    function testFuzz_payoutAboveReleaseReverts(uint96 depositRaw, uint96 extraRaw) public {
        uint256 depositAmount = bound(depositRaw, 10 * USDC, 1_000_000 * USDC);
        _deposit(lp, depositAmount);
        uint256 reserveAmount = depositAmount / 2;
        vm.prank(pool);
        vault.reserveCollateral(reserveAmount);

        uint256 extra = bound(extraRaw, 1, 1_000_000 * USDC);
        vm.prank(pool);
        vm.expectRevert(ShadeOptionsVault.PayoutExceedsRelease.selector);
        vault.paySettlement(receiver, reserveAmount + extra, reserveAmount);

        assertEq(vault.reservedCollateral(), reserveAmount);
        assertEq(usdc.balanceOf(receiver), 0);
    }

    function testFuzz_inflationDoesNotZeroANormalDeposit(uint96 victimRaw, uint96 donationRaw) public {
        uint256 victimDeposit = bound(victimRaw, 1 * USDC, 1_000_000 * USDC);
        uint256 donation = bound(donationRaw, victimDeposit, victimDeposit * 1_000);

        address attacker = address(0xA77);
        usdc.mint(attacker, 1 + donation);
        vm.startPrank(attacker);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1, attacker);
        usdc.transfer(address(vault), donation);
        vm.stopPrank();

        usdc.mint(lp, victimDeposit);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        uint256 shares = vault.deposit(victimDeposit, lp);
        vm.stopPrank();

        assertGt(shares, 0);
        uint256 back = vault.previewRedeem(shares);
        assertGe(back, (victimDeposit * 99) / 100);

        uint256 attackerShares = vault.balanceOf(attacker);
        vm.prank(attacker);
        uint256 attackerOut = vault.redeem(attackerShares, attacker, attacker);
        assertLe(attackerOut, 1 + donation);
    }

    function test_btcAndEthCappedCallSpreadLifecycle() public {
        (
            OptionMarketRegistry registry,
            bytes32 btcId,
            bytes32 ethId,
            MockAggregator btcPrimary,
            MockAggregator btcSecondary,
            MockAggregator ethPrimary,
            MockAggregator ethSecondary
        ) = _listBtcAndEth();

        uint256 depositAmount = 50_000 * USDC;
        _deposit(lp, depositAmount);

        IOptionMarketRegistry.Market memory btc = registry.getMarket(btcId);
        IOptionMarketRegistry.Market memory eth = registry.getMarket(ethId);
        assertEq(btc.maxPayout, 100 * USDC);
        assertEq(eth.maxPayout, 100 * USDC);

        vm.startPrank(pool);
        vault.lockCollateral(btcId, btc.maxPayout);
        vault.lockCollateral(ethId, eth.maxPayout);
        vm.stopPrank();

        assertEq(vault.reservedCollateral(), 200 * USDC);
        assertEq(vault.availableLiquidity(), depositAmount - 200 * USDC);
        assertLe(vault.maxWithdraw(lp), vault.availableLiquidity());

        uint256 btcPremium = 40 * USDC;
        uint256 ethPremium = 25 * USDC;
        _fund(buyer, btcPremium + ethPremium);
        vm.startPrank(pool);
        vault.collectPremium(buyer, btcPremium);
        vault.collectPremium(buyer, ethPremium);
        vm.stopPrank();
        assertEq(vault.totalAssets(), depositAmount + btcPremium + ethPremium);

        vm.warp(btc.expiry);
        btcPrimary.setAnswer(91_000e8, block.timestamp);
        btcSecondary.setAnswer(91_000e8, block.timestamp);
        ethPrimary.setAnswer(2_500e8, block.timestamp);
        ethSecondary.setAnswer(2_500e8, block.timestamp);

        uint256 btcPrice = registry.recordSettlementPrice(btcId);
        uint256 ethPrice = registry.recordSettlementPrice(ethId);
        uint256 btcPayout = registry.computeSpreadPayout(true, btc.strikeLow, btc.strikeHigh, btcPrice, btc.size);
        uint256 ethPayout = registry.computeSpreadPayout(true, eth.strikeLow, eth.strikeHigh, ethPrice, eth.size);

        assertEq(btcPayout, btc.maxPayout);
        assertEq(ethPayout, 0);
        assertLe(btcPayout, btc.maxPayout);
        assertLe(ethPayout, eth.maxPayout);

        vm.startPrank(pool);
        vault.paySettlement(btcId, receiver, btcPayout, btc.maxPayout);
        vault.paySettlement(ethId, receiver, ethPayout, eth.maxPayout);
        vm.stopPrank();

        assertEq(usdc.balanceOf(receiver), btcPayout);
        assertEq(vault.reservedCollateral(), 0);
        assertEq(vault.collateralByMarket(btcId), 0);
        assertEq(vault.collateralByMarket(ethId), 0);

        uint256 expected = depositAmount + btcPremium + ethPremium - btcPayout;
        uint256 back = _redeemAll(lp);
        assertApproxEqAbs(back, expected, 2);
        assertLt(back, depositAmount);
        assertGe(back + 2, depositAmount - btc.maxPayout);
        assertEq(vault.totalSupply(), 0);
    }

    function test_otmCallSpreadLeavesPremiumAsLpProfit() public {
        (OptionMarketRegistry registry, bytes32 marketId, MockAggregator primary, MockAggregator secondary) = _listBtc();
        uint256 depositAmount = 10_000 * USDC;
        _deposit(lp, depositAmount);

        IOptionMarketRegistry.Market memory market = registry.getMarket(marketId);
        vm.prank(pool);
        vault.reserveCollateral(market.maxPayout);

        uint256 premium = 25 * USDC;
        _fund(buyer, premium);
        vm.prank(pool);
        vault.collectPremium(buyer, premium);

        vm.warp(market.expiry);
        primary.setAnswer(int256(uint256(80_000e8)), block.timestamp);
        secondary.setAnswer(int256(uint256(80_000e8)), block.timestamp);
        uint256 price = registry.recordSettlementPrice(marketId);
        uint256 payout = registry.computeSpreadPayout(true, market.strikeLow, market.strikeHigh, price, market.size);
        assertEq(payout, 0);

        vm.prank(pool);
        vault.paySettlement(receiver, payout, market.maxPayout);

        uint256 back = _redeemAll(lp);
        assertApproxEqAbs(back, depositAmount + premium, 2);
        assertGt(back, depositAmount);
    }

    function test_itmCallSpreadLossIsCappedByReservedCollateral() public {
        (OptionMarketRegistry registry, bytes32 marketId, MockAggregator primary, MockAggregator secondary) = _listBtc();
        uint256 depositAmount = 10_000 * USDC;
        _deposit(lp, depositAmount);

        IOptionMarketRegistry.Market memory market = registry.getMarket(marketId);
        vm.prank(pool);
        vault.lockCollateral(marketId, market.maxPayout);

        uint256 premium = 10 * USDC;
        _fund(buyer, premium);
        vm.prank(pool);
        vault.collectPremium(buyer, premium);

        vm.warp(market.expiry);
        primary.setAnswer(96_000e8, block.timestamp);
        secondary.setAnswer(96_000e8, block.timestamp);
        uint256 price = registry.recordSettlementPrice(marketId);
        uint256 payout = registry.computeSpreadPayout(true, market.strikeLow, market.strikeHigh, price, market.size);
        assertEq(payout, market.maxPayout);
        assertLe(payout, market.maxPayout);

        vm.prank(pool);
        vault.paySettlement(marketId, receiver, payout, market.maxPayout);
        assertEq(usdc.balanceOf(receiver), payout);

        uint256 back = _redeemAll(lp);
        assertApproxEqAbs(back, depositAmount + premium - payout, 2);
        assertGe(back + 2, depositAmount - market.maxPayout);
        assertLt(back, depositAmount);
    }

    function test_partialSpreadSettlementMatchesRegistryPayout() public {
        (OptionMarketRegistry registry, bytes32 marketId, MockAggregator primary, MockAggregator secondary) = _listBtc();
        _deposit(lp, 10_000 * USDC);
        IOptionMarketRegistry.Market memory market = registry.getMarket(marketId);

        vm.prank(pool);
        vault.lockCollateral(marketId, market.maxPayout);

        vm.warp(market.expiry);
        uint256 mid = (market.strikeLow + market.strikeHigh) / 2;
        primary.setAnswer(int256(mid), block.timestamp);
        secondary.setAnswer(int256(mid), block.timestamp);
        uint256 price = registry.recordSettlementPrice(marketId);
        uint256 payout = registry.computeSpreadPayout(true, market.strikeLow, market.strikeHigh, price, market.size);

        assertGt(payout, 0);
        assertLt(payout, market.maxPayout);

        vm.prank(pool);
        vault.paySettlement(marketId, receiver, payout, market.maxPayout);
        assertEq(usdc.balanceOf(receiver), payout);
        assertEq(vault.reservedCollateral(), 0);
        assertApproxEqAbs(vault.totalAssets(), 10_000 * USDC - payout, 0);
    }

    function _deposit(address account, uint256 amount) internal {
        _fund(account, amount);
        vm.prank(account);
        vault.deposit(amount, account);
    }

    function _redeemAll(address account) internal returns (uint256 assets) {
        uint256 shares = vault.balanceOf(account);
        vm.prank(account);
        assets = vault.redeem(shares, account, account);
    }

    function _fund(address account, uint256 amount) internal {
        usdc.mint(account, amount);
        vm.prank(account);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _listBtc()
        internal
        returns (OptionMarketRegistry registry, bytes32 marketId, MockAggregator primary, MockAggregator secondary)
    {
        registry = new OptionMarketRegistry(owner);
        primary = new MockAggregator(8, 95_000e8);
        secondary = new MockAggregator(8, 95_000e8);
        bytes32 assetId = registry.ASSET_BTC();
        vm.startPrank(owner);
        registry.configureAsset(assetId, address(primary), address(secondary), 1 hours, 100);
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        marketId = registry.registerMarket(assetId, expiry, 90_000e8, 90_100e8, 1);
        vm.stopPrank();
    }

    function _listBtcAndEth()
        internal
        returns (
            OptionMarketRegistry registry,
            bytes32 btcId,
            bytes32 ethId,
            MockAggregator btcPrimary,
            MockAggregator btcSecondary,
            MockAggregator ethPrimary,
            MockAggregator ethSecondary
        )
    {
        registry = new OptionMarketRegistry(owner);
        btcPrimary = new MockAggregator(8, 95_000e8);
        btcSecondary = new MockAggregator(8, 95_000e8);
        ethPrimary = new MockAggregator(8, 3_500e8);
        ethSecondary = new MockAggregator(8, 3_500e8);
        bytes32 btc = registry.ASSET_BTC();
        bytes32 eth = registry.ASSET_ETH();
        uint64 expiry = _nextFriday0800(block.timestamp + 1);
        vm.startPrank(owner);
        registry.configureAsset(btc, address(btcPrimary), address(btcSecondary), 1 hours, 100);
        registry.configureAsset(eth, address(ethPrimary), address(ethSecondary), 1 hours, 100);
        btcId = registry.registerMarket(btc, expiry, 90_000e8, 90_100e8, 1);
        ethId = registry.registerMarket(eth, expiry, 3_000e8, 3_100e8, 1);
        vm.stopPrank();
    }

    function _nextFriday0800(uint256 ts) internal pure returns (uint64) {
        uint256 first = 115_200;
        if (ts <= first) return uint64(first);
        uint256 elapsed = ts - first;
        uint256 candidate = first + (elapsed / 7 days) * 7 days;
        if (candidate < ts) candidate += 7 days;
        return uint64(candidate);
    }
}
