// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title VaultMath
/// @notice Full-precision `x * y / denominator` for ShadeOptionsVault share conversion.
/// The 512-bit algorithm is the Remco Bloemen / Uniswap / OpenZeppelin `mulDiv` (MIT).
/// Testnet only, unaudited.
library VaultMath {
    error DivisionByZero();
    error Overflow();

    /// @param roundUp When true, round away from zero if there is a remainder.
    function mulDiv(uint256 x, uint256 y, uint256 denominator, bool roundUp) internal pure returns (uint256) {
        uint256 result = _mulDiv(x, y, denominator);
        if (roundUp && mulmod(x, y, denominator) > 0) {
            if (result == type(uint256).max) revert Overflow();
            unchecked {
                return result + 1;
            }
        }
        return result;
    }

    function _mulDiv(uint256 x, uint256 y, uint256 denominator) private pure returns (uint256 result) {
        if (denominator == 0) revert DivisionByZero();

        unchecked {
            uint256 prod0 = x * y;
            uint256 prod1;
            assembly {
                let mm := mulmod(x, y, not(0))
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }

            if (prod1 == 0) {
                return prod0 / denominator;
            }

            if (denominator <= prod1) revert Overflow();

            uint256 remainder;
            assembly {
                remainder := mulmod(x, y, denominator)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }

            uint256 twos = denominator & (0 - denominator);
            assembly {
                denominator := div(denominator, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }

            prod0 |= prod1 * twos;

            uint256 inverse = (3 * denominator) ^ 2;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;
            inverse *= 2 - denominator * inverse;

            result = prod0 * inverse;
            return result;
        }
    }
}
