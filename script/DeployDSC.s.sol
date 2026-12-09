//SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;

import {Script} from "forge-std/Script.sol";
import {DecentralizedStableCoin} from "../src/DecentralizedStableCoin.sol";
import {DSCEngine} from "../src/DSCEngine.sol";
import {HelperConfig} from "./HelperConfig.s.sol";

contract DeployDSC is Script {
    DecentralizedStableCoin public dsc;
    DSCEngine public dscEngine;
    HelperConfig public helperConfig;
    address[] public tokenAddresses;
    address[] public priceFeedAddresses;

    function run() external returns (DecentralizedStableCoin, DSCEngine, HelperConfig) {
        helperConfig = new HelperConfig();

        (
            address wethTokenAddress,
            address wbtcTokenAddress,
            address wethUsdPriceFeedAddress,
            address wbtcUsdPriceFeedAddress,
            uint256 deployerKey
        ) = helperConfig.activeNetworkConfig();
        tokenAddresses = [wethTokenAddress, wbtcTokenAddress];
        priceFeedAddresses = [wethUsdPriceFeedAddress, wbtcUsdPriceFeedAddress];

        vm.startBroadcast(deployerKey);
        dsc = new DecentralizedStableCoin();
        dscEngine = new DSCEngine(tokenAddresses, priceFeedAddresses, address(dsc));
        dsc.transferOwnership(address(dscEngine)); // DSC ownership transferred to DSCEngine
        vm.stopBroadcast();
        return (dsc, dscEngine, helperConfig);
    }
}
