// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Pure Proof of Cover v2 curves. All rates are WAD (1e18 = 100%), shares are basis points.
library ShadrMath {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant BPS_TO_WAD = 1e14;

    /// h = min(1, H / H*). H and H* are WAD cover units.
    function health(uint256 matureCover, uint256 hStar) internal pure returns (uint256) {
        if (hStar == 0 || matureCover >= hStar) return WAD;
        return matureCover * WAD / hStar;
    }

    /// need = max(0, 1 - h)
    function need(uint256 hWad) internal pure returns (uint256) {
        return hWad >= WAD ? 0 : WAD - hWad;
    }

    /// Cover share of fees in bps: rho * (1 + kappa * need). rho, kappa in bps.
    function coverShareBps(uint256 hWad, uint256 rhoBps, uint256 kappaBps) internal pure returns (uint256) {
        return rhoBps * (BPS * WAD + kappaBps * need(hWad)) / (BPS * WAD);
    }

    /// Exit fee rate (WAD): fmin + (fmax - fmin) * (1 - h)^2, with the launch discount:
    /// while the pool is younger than launchEpochs AND h < 50%, the part above fmin is scaled by
    /// delta, rising linearly from 0.25 to 1 over launchEpochs.
    function exitFeeRate(uint256 hWad, uint256 fminBps, uint256 fmaxBps, uint256 ageEpochs, uint256 launchEpochs)
        internal
        pure
        returns (uint256)
    {
        uint256 n = need(hWad);
        uint256 spread = (fmaxBps - fminBps) * BPS_TO_WAD;
        uint256 excess;
        if (ageEpochs < launchEpochs && hWad < WAD / 2) {
            // delta = 1/4 + (3/4) * age / launch, folded into one division: (launch + 3 * age) / (4 * launch)
            excess = spread * n * n * (launchEpochs + 3 * ageEpochs) / (WAD * WAD * 4 * launchEpochs);
        } else {
            excess = spread * n * n / (WAD * WAD);
        }
        return fminBps * BPS_TO_WAD + excess;
    }
}
