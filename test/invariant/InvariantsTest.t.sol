//SPDX-License-Identifier: MIT
// This file will have our invariants i,e, the properties of the system that should always hold true/

// what are our invariants?
//  1. The total supply of the dsc token (debt) should always be less than the collateral present in the system.
//  2. Getter view functions should never revert --> evergreen invariants.
//

pragma solidity ^0.8.18;

import {Test, console} from "../../lib/forge-std/src/Test.sol";
import {StdInvariant} from "../../lib/forge-std/src/StdInvariant.sol";
import {DeployDSC} from "../../script/DeployDSC.s.sol";
import {DSCEngine} from "../../src/DSCEngine.sol";
import {HelperConfig} from "../../script/HelperConfig.s.sol";
import {DecentralizedStableCoin} from "../../src/DecentralizedStableCoin.sol";
import {IERC20} from "../../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Handler} from "./Handler.t.sol";

contract InvariantsTest is StdInvariant, Test {
    DeployDSC deployer;
    DSCEngine dscEngine;
    DecentralizedStableCoin dsc;
    Handler handler;
    HelperConfig helperConfig;
    address wethTokenAddress;
    address wbtcTokenAddress;
    address wethUsdPriceFeedAddress;
    address wbtcUsdPriceFeedAddress;

    function setUp() external {
        deployer = new DeployDSC();
        (dsc, dscEngine, helperConfig) = deployer.run();
        (wethTokenAddress, wbtcTokenAddress, wethUsdPriceFeedAddress, wbtcUsdPriceFeedAddress,) =
            helperConfig.activeNetworkConfig();
        handler = new Handler(dscEngine, dsc);
        targetContract(address(handler));
        //targetContract(address(dscEngine)); // If we were doing open invariants, we would target the engine contract. and thats it
        // call functions in target contract in sense orderly way, like call reedem collateral only if there is some collateral to redeem.
    }

    function invariant_protocolMustHaveMoreCollateralThanTotalDscSupply() public view {
        // 1. get the total collateral(Weth, Wbtc) from protocol and its value in $
        uint256 totalWethDepositedToDscEngine = IERC20(wethTokenAddress).balanceOf(address(dscEngine));
        uint256 totalWbtcDepositedToDscEngine = IERC20(wbtcTokenAddress).balanceOf(address(dscEngine));

        uint256 totalWethDepositedToDscEngineUsdValue =
            dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, totalWethDepositedToDscEngine);
        uint256 totalWbtcDepositedToDscEngineUsdValue =
            dscEngine.getRealTimeUsdValueOfCollateral(wbtcTokenAddress, totalWbtcDepositedToDscEngine);

        uint256 totalCollateralDepositedToDscEngineUsdValue =
            totalWethDepositedToDscEngineUsdValue + totalWbtcDepositedToDscEngineUsdValue;

        // 2. Get the total suppy of DSC in the world, which is via dsc only,so
        uint256 totalDscSupply = dsc.totalSupply();
        console.log("totalCollateralDepositedToDscEngineUsdValue", totalCollateralDepositedToDscEngineUsdValue);
        console.log("totalWethDepositedToDscEngineUsdValue", totalWethDepositedToDscEngineUsdValue);
        console.log("totalDscSupply", totalDscSupply);

        assert(totalCollateralDepositedToDscEngineUsdValue >= totalDscSupply);
    }

    function invariant_gettersShouldNotRevert() public view {
        dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 100 ether);
        dscEngine.getRealTimeUsdValueOfCollateral(wbtcTokenAddress, 100 ether);
        dscEngine.getTokenDecimals(wethTokenAddress);
        dscEngine.getTokenDecimals(wbtcTokenAddress);
    }
}
