// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {ShadrToken} from "../src/shadr/ShadrToken.sol";
import {ShadrTimelock} from "../src/shadr/ShadrTimelock.sol";
import {CoverLedger} from "../src/shadr/CoverLedger.sol";
import {FeeRouter} from "../src/shadr/FeeRouter.sol";
import {WorkBond} from "../src/shadr/WorkBond.sol";
import {CoverNoteMinter, RejectAllCoverVerifier} from "../src/shadr/CoverNoteMinter.sol";
import {ICoverLedger, IFeeRouter, IShadrToken} from "../src/shadr/interfaces/IShadr.sol";

/// Testnet-only deploy of the SHADR contracts.
/// Env: DEPLOYER_PRIVATE_KEY (required), TIMELOCK_PROPOSER (default deployer), SECURITY_FUND (default
/// deployer), OSSIFY_DAYS (default 730), LOCK_INIT (default false: keeps the deploy-time initializer so
/// testnet pools can be registered without a 14-day wait; set true to hand everything to the timelock).
/// The cover verifiers are RejectAllCoverVerifier until cover_accrue / cover_redeem exist.
contract DeployShadr is Script {
    uint256 internal constant RESERVE = 220_000_000e18;
    uint256 internal constant BOOTSTRAP = 60_000_000e18;

    function run() external {
        uint256 chainId = block.chainid;
        require(
            chainId == 46630 || chainId == 99801 || chainId == 998 || chainId == 84532 || chainId == 31337,
            "testnet or anvil only"
        );
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(key);
        address proposer = vm.envOr("TIMELOCK_PROPOSER", deployer);
        address securityFund = vm.envOr("SECURITY_FUND", deployer);
        uint256 ossifyDays = vm.envOr("OSSIFY_DAYS", uint256(730));
        bool lockInit = vm.envOr("LOCK_INIT", false);

        vm.startBroadcast(key);
        ShadrToken token = new ShadrToken(deployer);
        ShadrTimelock timelock = new ShadrTimelock(proposer, block.timestamp + ossifyDays * 1 days);
        CoverLedger ledger = new CoverLedger(address(timelock), IShadrToken(address(token)), 4, 4, 12);
        FeeRouter router =
            new FeeRouter(address(timelock), ICoverLedger(address(ledger)), IShadrToken(address(token)), securityFund);
        WorkBond bond = new WorkBond(
            address(timelock), IShadrToken(address(token)), ICoverLedger(address(ledger)), IFeeRouter(address(router))
        );
        RejectAllCoverVerifier reject = new RejectAllCoverVerifier();
        CoverNoteMinter minter = new CoverNoteMinter(
            address(timelock),
            ICoverLedger(address(ledger)),
            IFeeRouter(address(router)),
            IShadrToken(address(token)),
            reject,
            reject
        );
        ledger.wire(address(router), address(minter));
        router.wire(address(bond), address(minter));
        token.approve(address(ledger), RESERVE);
        ledger.fundReserve(RESERVE);
        token.approve(address(bond), BOOTSTRAP);
        bond.fundBootstrap(BOOTSTRAP);
        if (lockInit) {
            ledger.lockInit();
            router.lockInit();
            bond.lockInit();
            minter.lockInit();
        }
        vm.stopBroadcast();

        console2.log("ShadrToken", address(token));
        console2.log("ShadrTimelock", address(timelock));
        console2.log("CoverLedger", address(ledger));
        console2.log("FeeRouter", address(router));
        console2.log("WorkBond", address(bond));
        console2.log("RejectAllCoverVerifier", address(reject));
        console2.log("CoverNoteMinter", address(minter));
    }
}
