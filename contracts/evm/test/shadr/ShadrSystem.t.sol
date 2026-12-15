// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadrBase} from "./ShadrBase.sol";
import {FeeRouter} from "../../src/shadr/FeeRouter.sol";

/// End-to-end accounting properties over random usage.
contract ShadrSystemTest is ShadrBase {
    function testFuzz_accountingHolds(uint256 seed) public {
        address p = address(pool);
        uint256 live;
        for (uint256 week = 0; week < 20; week++) {
            uint256 r = uint256(keccak256(abi.encode(seed, week)));
            uint256 deposits = r % 12;
            uint256 withdrawals = (r >> 8) % 8;
            uint256 fee = ((r >> 16) % 5) * 0.1 ether;
            _deposits(deposits, 1 ether);
            live += deposits;
            if (withdrawals > live) withdrawals = live;
            for (uint256 i = 0; i < withdrawals; i++) {
                pool.withdraw(1 ether);
            }
            live -= withdrawals;
            if (fee > 0) _collect(fee, FeeRouter.FeeKind((r >> 24) % 3));
            _advance(1);
        }
        ledger.expireCredit(p, 0, 64);
        ledger.expireCredit(p, 1, 64);

        // Growth reserve: nothing created or lost.
        assertEq(ledger.reserveRemaining() + ledger.yearReleased(0), RESERVE);
        // Each unit of growth pays once, up to lambda * H*.
        assertLe(ledger.poolInfo(p).hwm, HSTAR);
        assertLe(ledger.yearReleased(0), LAMBDA * HSTAR / 1e18);
        assertEq(ledger.yearReleased(0), LAMBDA * ledger.poolInfo(p).hwm / 1e18);
        // Released SHADR credit never exceeds what was released into the stream.
        (,, uint256 releasedShadr,,) = ledger.credit(p, 1);
        assertLe(releasedShadr, ledger.yearReleased(0));
        // The router holds exactly its buckets plus the security fund's share.
        (uint256 cover, uint256 work, uint256 burn) = _bucket(p);
        assertEq(address(router).balance, cover + work + burn + router.securityOwed(address(0)));
        // SHADR supply only ever goes down.
        assertEq(token.totalSupply() + token.totalBurned(), token.INITIAL_SUPPLY());
    }
}
