// SPDX-License-Identifier: MIT
// This handler will allow us to implement the handler approach, the order in which we want the foundry statefull fuzz to call our invariant tests.

pragma solidity ^0.8.18;

import {Test} from "forge-std/Test.sol";
import {DSCEngine} from "../../src/DSCEngine.sol";
import {DecentralizedStableCoin} from "../../src/DecentralizedStableCoin.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MockV3Aggregator} from "../mocks/MockV3Aggregator.sol";

contract Handler is Test {
    DSCEngine public dscEngine;
    DecentralizedStableCoin public dsc;
    ERC20Mock wethToken;
    ERC20Mock wbtcToken;
    uint256 MAX_COLLATERAL_DEPOSIT = type(uint96).max;
    uint256 MAX_DSC_MINT = type(uint96).max;
    MockV3Aggregator public ethUsdPriceFeed;

    constructor(DSCEngine _dscEngine, DecentralizedStableCoin _dsc) {
        dscEngine = _dscEngine;
        dsc = _dsc;
        address[] memory collateralTokens = dscEngine.getCollateralTokens();
        wethToken = ERC20Mock(collateralTokens[0]);
        wbtcToken = ERC20Mock(collateralTokens[1]);

        ethUsdPriceFeed = MockV3Aggregator(dscEngine.getCollateralTokenPriceFeedAddress(address(wethToken)));
    }

    // reseem collateral only have some collateral
    // whatever params are there , they will be fuzzed
    function depositCollateral(uint256 collateralSeed, uint256 amountCollateral) public {
        ERC20Mock collateralToken = _getCollateralFromSeed(uint256(collateralSeed));
        amountCollateral = bound(amountCollateral, 1, MAX_COLLATERAL_DEPOSIT);

        vm.startPrank(msg.sender);
        collateralToken.mint(msg.sender, amountCollateral); // Handler gets balance
        collateralToken.approve(address(dscEngine), amountCollateral); // and engine can pull it
        dscEngine.depositCollateral(address(collateralToken), amountCollateral);
        vm.stopPrank();
    }

    function reedeemCollateral(uint256 collateralSeed, uint256 amountCollateral) public {
        ERC20Mock collateralToken = _getCollateralFromSeed(uint256(collateralSeed));
        uint256 maxCollateralToRedeem = dscEngine.getUserCollateralBalance(msg.sender, address(collateralToken));
        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dscEngine.getAccountInformation(msg.sender);
        // Nothing redeemable unless collateral exceeds the 200% requirement (2 * debt).
        if (collateralValueInUsd <= totalDscMinted * 2) return;

        uint256 excessCollateralInUsd = collateralValueInUsd - totalDscMinted * 2;
        uint256 maxRedeemByHealth = dscEngine.getTokenAmountFromUsd(address(collateralToken), excessCollateralInUsd);

        amountCollateral = bound(amountCollateral, 0, Math.min(maxCollateralToRedeem, maxRedeemByHealth));
        if (amountCollateral == 0) return; // nothing deposited by this caller → skip this call
        vm.startPrank(msg.sender);
        dscEngine.redeemCollateral(address(collateralToken), amountCollateral);
        vm.stopPrank();
    }

    function mintDsc(uint256 amountDsc) public {
        //amountDsc = bound(amountDsc, 1, MAX_DSC_MINT);

        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dscEngine.getAccountInformation(msg.sender);
        int256 maxDscToMint = int256((collateralValueInUsd / 2)) - int256(totalDscMinted);
        if (maxDscToMint < 0) return;
        amountDsc = bound(amountDsc, 0, uint256(maxDscToMint));
        if (amountDsc == 0) return;

        vm.startPrank(msg.sender);
        dscEngine.mintDsc(amountDsc);
        vm.stopPrank();
    }

    // This breaks the invariant test suite
    // function updateCollateralPrice(uint96 newPrice) public {
    //     int256 newPriceInt = int256(uint256(newPrice));
    //     ethUsdPriceFeed.updateAnswer(newPriceInt);
    // }

    //Helper function
    function _getCollateralFromSeed(uint256 collateralSeed) private view returns (ERC20Mock) {
        if (collateralSeed % 2 == 0) {
            return wethToken;
        }
        return wbtcToken;
    }
}
