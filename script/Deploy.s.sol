// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {InheritanceReactive} from "../src/InheritanceReactive.sol";
import {InheritanceVault} from "../src/InheritanceVault.sol";

/// @notice Step 1 (Reactive Lasna): deploy the RSC.
/// Env: PRIVATE_KEY, INACTIVITY_PERIOD (seconds, default 300 for demo),
///      RSC_FUNDING (wei of lREACT, default 1 ether).
/// forge script script/Deploy.s.sol:DeployReactive --rpc-url lasna --broadcast
contract DeployReactive is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        uint256 period = vm.envOr("INACTIVITY_PERIOD", uint256(300));
        uint256 funding = vm.envOr("RSC_FUNDING", uint256(1 ether));
        vm.startBroadcast(pk);
        InheritanceReactive reactive = new InheritanceReactive{value: funding}(84532, block.timestamp, period);
        vm.stopBroadcast();
        console.log("InheritanceReactive (Lasna):", address(reactive));
        console.log("Next: set REACTIVE_CONTRACT to this address and deploy the vault on Base Sepolia.");
    }
}

/// @notice Step 2 (Base Sepolia): deploy the vault.
/// Env: PRIVATE_KEY, REACTIVE_CONTRACT, BENEFICIARY,
///      INACTIVITY_PERIOD (default 300), VAULT_FEE_FUNDING (default 0.01 ether).
/// forge script script/Deploy.s.sol:DeployVault --rpc-url base_sepolia --broadcast
contract DeployVault is Script {
    // Reactive callback proxy on Base Sepolia (docs: Origins & Destinations).
    address internal constant BASE_SEPOLIA_PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address reactive = vm.envAddress("REACTIVE_CONTRACT");
        address beneficiary = vm.envAddress("BENEFICIARY");
        uint256 period = vm.envOr("INACTIVITY_PERIOD", uint256(300));
        uint256 funding = vm.envOr("VAULT_FEE_FUNDING", uint256(0.01 ether));
        vm.startBroadcast(pk);
        InheritanceVault vault = new InheritanceVault{value: funding}(
            IPayable(payable(BASE_SEPOLIA_PROXY)), reactive, beneficiary, period
        );
        vm.stopBroadcast();
        console.log("InheritanceVault (Base Sepolia):", address(vault));
        console.log("Vault deadline:", vault.deadline());
        console.log("Next: link it from Lasna with LinkVault (VAULT + VAULT_DEADLINE).");
    }
}

/// @notice Step 3 (Reactive Lasna): link vault + sync deadline, starting subscriptions.
/// Env: PRIVATE_KEY, REACTIVE_CONTRACT, VAULT, VAULT_DEADLINE.
/// forge script script/Deploy.s.sol:LinkVault --rpc-url lasna --broadcast
contract LinkVault is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        InheritanceReactive reactive = InheritanceReactive(payable(vm.envAddress("REACTIVE_CONTRACT")));
        address vault = vm.envAddress("VAULT");
        uint256 vaultDeadline = vm.envUint("VAULT_DEADLINE");
        vm.startBroadcast(pk);
        reactive.setVault(vault, vaultDeadline);
        vm.stopBroadcast();
        console.log("Linked. RSC now mirrors vault events and checks the deadline every Cron100 tick.");
    }
}
