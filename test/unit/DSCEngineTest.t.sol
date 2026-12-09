// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;

import {Test, console} from "forge-std/Test.sol";
import {DeployDSC} from "../../script/DeployDSC.s.sol";
import {DecentralizedStableCoin} from "../../src/DecentralizedStableCoin.sol";
import {DSCEngine} from "../../src/DSCEngine.sol";
import {HelperConfig} from "../../script/HelperConfig.s.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";

contract DSCEngineTest is Test {
    DeployDSC deployer;
    DecentralizedStableCoin dsc;
    DSCEngine dscEngine;
    HelperConfig helperConfig;
    address wethTokenAddress;
    address wethUsdPriceFeedAddress;
    address public USER = address(1);
    uint256 public constant APPROVED_COLLATERAL_AMOUNT = 10 ether;
    uint256 public constant USER_STARTING_ERC20_COLLATERAL_BALANCE = 1000 ether;

    function setUp() public {
        deployer = new DeployDSC();
        (dsc, dscEngine, helperConfig) = deployer.run();
        (wethTokenAddress,, wethUsdPriceFeedAddress,,) = helperConfig.activeNetworkConfig();
        ERC20Mock(wethTokenAddress).mint(USER, USER_STARTING_ERC20_COLLATERAL_BALANCE);
    }

    /*//////////////////////////////////////////////////////////////
                       PRICE FEED TEST SECTION
    //////////////////////////////////////////////////////////////*/
    function test_GetRealTimeUsdValueOfCollateral() public view {
        uint256 ethAmount = 15e18;
        // 15e18 * 2000/eth = 30,000 e18
        uint256 expectedUsdValue = 30000e18;
        uint256 actualUsdValue = dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, ethAmount);
        assertEq(actualUsdValue, expectedUsdValue);
    }

    /*//////////////////////////////////////////////////////////////
                       DEPOSIT COLLATERAL TEST
    //////////////////////////////////////////////////////////////*/
    function test_RevertIfDepositedCollateralIsZero() public {
        vm.startPrank(USER);
        ERC20Mock(wethTokenAddress).approve(address(dscEngine), APPROVED_COLLATERAL_AMOUNT);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.depositCollateral(wethTokenAddress, 0);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                       Constructor TEST
    //////////////////////////////////////////////////////////////*/
}
