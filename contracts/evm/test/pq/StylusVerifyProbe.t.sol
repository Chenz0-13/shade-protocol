// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StylusVerifyProbe} from "../../src/pq/StylusVerifyProbe.sol";

contract EchoOk {
    fallback(bytes calldata data) external returns (bytes memory) {
        require(data.length > 0, "empty");
        return abi.encode(true);
    }
}

contract StylusVerifyProbeTest is Test {
    function test_probeReportsSuccessAndGas() public {
        StylusVerifyProbe p = new StylusVerifyProbe();
        (bool ok, uint256 used, bytes memory ret) = p.probe(address(new EchoOk()), hex"0102");
        assertTrue(ok);
        assertGt(used, 0);
        assertEq(abi.decode(ret, (bool)), true);
    }

    function test_probeReportsRevertWithoutBubbling() public {
        StylusVerifyProbe p = new StylusVerifyProbe();
        (bool ok,,) = p.probe(address(new EchoOk()), "");
        assertFalse(ok);
    }
}
