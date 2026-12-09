// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";

/// Same EIP-170 / EIP-3860 caps as the ShadePool size test (the tightest testnet limits).
contract ShadrSizesTest is Test {
    function testShadrContractsFitEvmTestnetLimits() public view {
        string[7] memory ids = [
            "ShadrToken.sol:ShadrToken",
            "ShadrTimelock.sol:ShadrTimelock",
            "CoverLedger.sol:CoverLedger",
            "FeeRouter.sol:FeeRouter",
            "WorkBond.sol:WorkBond",
            "CoverNoteMinter.sol:CoverNoteMinter",
            "CoverNoteMinter.sol:RejectAllCoverVerifier"
        ];
        for (uint256 i = 0; i < ids.length; i++) {
            uint256 runtime = vm.getDeployedCode(ids[i]).length;
            uint256 initcode = vm.getCode(ids[i]).length;
            console2.log(ids[i], runtime, initcode);
            assertLt(runtime, 24576, ids[i]);
            assertLt(initcode, 49152, ids[i]);
        }
    }
}
