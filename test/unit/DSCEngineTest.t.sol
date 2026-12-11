// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;

import {Test, console} from "forge-std/Test.sol";
import {DeployDSC} from "../../script/DeployDSC.s.sol";
import {DecentralizedStableCoin} from "../../src/DecentralizedStableCoin.sol";
import {DSCEngine} from "../../src/DSCEngine.sol";
import {HelperConfig} from "../../script/HelperConfig.s.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";
import {MockV3Aggregator} from "../mocks/MockV3Aggregator.sol";
import {Vm} from "forge-std/Vm.sol";
import {OracleLib} from "../../src/libraries/OracleLib.sol";

contract DSCEngineTest is Test {
    DeployDSC deployer;
    DecentralizedStableCoin dsc;
    DSCEngine dscEngine;
    HelperConfig helperConfig;
    address wethTokenAddress;
    address wbtcTokenAddress;
    address wethUsdPriceFeedAddress;
    address wbtcUsdPriceFeedAddress;
    address public USER = address(1);
    address public LIQUIDATOR = address(2);
    uint256 public constant APPROVED_COLLATERAL_AMOUNT = 10 ether;
    uint256 public constant USER_STARTING_ERC20_COLLATERAL_BALANCE = 1000 ether;
    // Mock feed setup (mirrors HelperConfig): 8-decimal feeds.
    uint8 public constant MOCK_FEED_DECIMALS = 8;
    int256 public constant MOCK_ETH_USD_PRICE = 2000e8; // $2,000 per ETH
    int256 public constant MOCK_BTC_USD_PRICE = 1000e8; // $1,000 per mock-WBTC unit

    function setUp() public {
        if (block.chainid == 11155111) {
            // ---- Sepolia fork mode -------------------------------------------------
            // We cannot use DeployDSC's Sepolia config here: its WBTC token address
            // (0x8f3C...) has no contract code at the fork block, so the engine
            // constructor's decimals() call reverts, and real WETH/WBTC cannot be
            // minted to USER. Instead, deploy the *same local mocks* plus DSC/engine
            // onto the forked state. The tests then behave identically (and
            // deterministically) under `forge test` and `forge test --fork-url ...`.
            helperConfig = new HelperConfig();
            ERC20Mock wethMock = new ERC20Mock();
            ERC20Mock wbtcMock = new ERC20Mock();
            MockV3Aggregator wethFeedMock = new MockV3Aggregator(MOCK_FEED_DECIMALS, MOCK_ETH_USD_PRICE);
            MockV3Aggregator wbtcFeedMock = new MockV3Aggregator(MOCK_FEED_DECIMALS, MOCK_BTC_USD_PRICE);
            wethTokenAddress = address(wethMock);
            wbtcTokenAddress = address(wbtcMock);
            wethUsdPriceFeedAddress = address(wethFeedMock);
            wbtcUsdPriceFeedAddress = address(wbtcFeedMock);

            address[] memory tokenAddresses = new address[](2);
            address[] memory priceFeedAddresses = new address[](2);
            tokenAddresses[0] = wethTokenAddress;
            tokenAddresses[1] = wbtcTokenAddress;
            priceFeedAddresses[0] = wethUsdPriceFeedAddress;
            priceFeedAddresses[1] = wbtcUsdPriceFeedAddress;

            dsc = new DecentralizedStableCoin();
            dscEngine = new DSCEngine(tokenAddresses, priceFeedAddresses, address(dsc));
            dsc.transferOwnership(address(dscEngine));
        } else {
            // ---- Local (Anvil) mode ------------------------------------------------
            deployer = new DeployDSC();
            (dsc, dscEngine, helperConfig) = deployer.run();
            (wethTokenAddress, wbtcTokenAddress, wethUsdPriceFeedAddress, wbtcUsdPriceFeedAddress,) =
                helperConfig.activeNetworkConfig();
        }
        ERC20Mock(wethTokenAddress).mint(USER, USER_STARTING_ERC20_COLLATERAL_BALANCE);
        ERC20Mock(wbtcTokenAddress).mint(USER, USER_STARTING_ERC20_COLLATERAL_BALANCE);
    }

    // ---- Internal helpers (keep individual tests short and readable) ----

    function _deposit(address token, uint256 amount) internal {
        vm.startPrank(USER);
        ERC20Mock(token).approve(address(dscEngine), amount);
        dscEngine.depositCollateral(token, amount);
        vm.stopPrank();
    }

    function _mint(uint256 amount) internal {
        vm.startPrank(USER);
        dscEngine.mintDsc(amount);
        vm.stopPrank();
    }

    // Generalized variants used by the combined-function and liquidation tests.
    function _depositFor(address who, address token, uint256 amount) internal {
        vm.startPrank(who);
        ERC20Mock(token).approve(address(dscEngine), amount);
        dscEngine.depositCollateral(token, amount);
        vm.stopPrank();
    }

    function _mintFor(address who, uint256 amount) internal {
        vm.prank(who);
        dscEngine.mintDsc(amount);
    }

    function _approveDscFor(address who, uint256 amount) internal {
        vm.prank(who);
        dsc.approve(address(dscEngine), amount);
    }

    // Gives the liquidator DSC minted by USER (arrange step: USER mints first, in the test).
    function _fundLiquidatorWithDsc(uint256 amount) internal {
        vm.prank(USER);
        dsc.transfer(LIQUIDATOR, amount);
    }

    // Builds a 2-element dynamic address array (constructor takes address[] memory).
    function _twoAddresses(address a, address b) internal pure returns (address[] memory arr) {
        arr = new address[](2);
        arr[0] = a;
        arr[1] = b;
    }

    /*//////////////////////////////////////////////////////////////
                       Constructor TEST
    //////////////////////////////////////////////////////////////*/
    function test_ConstructorSetsCorrectCollateralTokenToPriceFeedAddressInStorage() public view {
        assertEq(dscEngine.getPriceFeed(wethTokenAddress), wethUsdPriceFeedAddress);
        assertEq(dscEngine.getPriceFeed(wbtcTokenAddress), wbtcUsdPriceFeedAddress);
    }

    function test_ConstructorStoresTokenAndFeedDecimals() public view {
        // Both token mocks are ERC20Mock (18 decimals) and both feeds are 8 decimals,
        // in local mode and in fork mode (see setUp).
        assertEq(dscEngine.getTokenDecimals(wethTokenAddress), 18);
        assertEq(dscEngine.getTokenDecimals(wbtcTokenAddress), 18);
        assertEq(dscEngine.getPriceFeedDecimals(wethTokenAddress), 8);
        assertEq(dscEngine.getPriceFeedDecimals(wbtcTokenAddress), 8);
    }

    function test_ConstructorStoresCollateralTokens() public view {
        assertEq(dscEngine.getCollateralTokens().length, 2);
        assertEq(dscEngine.getCollateralToken(0), wethTokenAddress);
        assertEq(dscEngine.getCollateralToken(1), wbtcTokenAddress);
    }

    function test_ConstructorSetsDscTokenAndOwnership() public view {
        assertEq(dscEngine.getDscToken(), address(dsc));
        assertEq(dsc.owner(), address(dscEngine));
    }

    function test_RevertIfTokenAndPriceFeedArrayLengthDoNotMatch() public {
        address[] memory mockTokenAddresses = new address[](2);
        mockTokenAddresses[0] = wethTokenAddress;
        mockTokenAddresses[1] = wbtcTokenAddress;
        address[] memory mockPriceFeedAddresses = new address[](1);
        mockPriceFeedAddresses[0] = wethUsdPriceFeedAddress;

        vm.expectRevert(DSCEngine.DSCEngine__TokenAndPriceFeedLengthMismatch.selector);
        new DSCEngine(mockTokenAddresses, mockPriceFeedAddresses, address(dsc));
    }

    function test_ConstructorRevertsIfEmptyTokenList() public {
        vm.expectRevert(DSCEngine.DSCEngine__EmptyAddressList.selector);
        new DSCEngine(new address[](0), new address[](0), address(dsc));
    }

    function test_ConstructorRevertsIfZeroDscAddress() public {
        address zero = address(0);
        vm.expectRevert(DSCEngine.DSCEngine__ZeroAddressNotAllowed.selector);
        new DSCEngine(
            _twoAddresses(wethTokenAddress, wbtcTokenAddress),
            _twoAddresses(wethUsdPriceFeedAddress, wbtcUsdPriceFeedAddress),
            zero
        );
    }

    function test_ConstructorRevertsIfZeroTokenAddress() public {
        address zero = address(0);
        vm.expectRevert(DSCEngine.DSCEngine__ZeroAddressNotAllowed.selector);
        new DSCEngine(
            _twoAddresses(zero, wbtcTokenAddress),
            _twoAddresses(wethUsdPriceFeedAddress, wbtcUsdPriceFeedAddress),
            address(dsc)
        );
    }

    function test_ConstructorRevertsIfZeroPriceFeedAddress() public {
        address zero = address(0);
        vm.expectRevert(DSCEngine.DSCEngine__ZeroAddressNotAllowed.selector);
        new DSCEngine(
            _twoAddresses(wethTokenAddress, wbtcTokenAddress),
            _twoAddresses(zero, wbtcUsdPriceFeedAddress),
            address(dsc)
        );
    }

    function test_ConstructorRevertsIfDuplicateToken() public {
        // Without this check the same token would be pushed twice into s_collateralTokens
        // and its deposits double-counted in account valuations.
        vm.expectRevert(DSCEngine.DSCEngine__DuplicateCollateralToken.selector);
        new DSCEngine(
            _twoAddresses(wethTokenAddress, wethTokenAddress),
            _twoAddresses(wethUsdPriceFeedAddress, wbtcUsdPriceFeedAddress),
            address(dsc)
        );
    }

    /*//////////////////////////////////////////////////////////////
                       PRICE FEED TEST SECTION
                       1. getRealTimeUsdValueOfCollateral
                       2. getTokenAmountFromUsd
    //////////////////////////////////////////////////////////////*/
    function test_GetRealTimeUsdValueOfCollateral() public view {
        uint256 ethAmount = 15e18;
        // 15e18 * 2000/eth = 30,000 e18
        uint256 expectedUsdValue = 30000e18;
        uint256 actualUsdValue = dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, ethAmount);
        assertEq(actualUsdValue, expectedUsdValue);
    }

    function test_GetRealTimeUsdValueOfCollateralOneEther() public view {
        // 1 ETH @ $2,000 → $2,000
        assertEq(dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 1 ether), 2000e18);
    }

    function test_GetRealTimeUsdValueOfCollateralZeroAmount() public view {
        assertEq(dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 0), 0);
    }

    function test_GetRealTimeUsdValueOfCollateralFractionalAmount() public view {
        // 0.5 ETH @ $2,000 → $1,000
        assertEq(dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 0.5 ether), 1000e18);
    }

    function test_GetRealTimeUsdValueOfCollateralOneWei() public view {
        // 1 wei @ $2,000 → 2000 (i.e. 2000e-18 USD = $0.000000000000002)
        assertEq(dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 1), 2000);
    }

    function test_GetRealTimeUsdValueOfCollateralSecondToken() public view {
        // Mock-WBTC trades at $1,000 in HelperConfig; the mock has 18 decimals like WETH.
        assertEq(dscEngine.getRealTimeUsdValueOfCollateral(wbtcTokenAddress, 2 ether), 2000e18);
    }

    function test_GetRealTimeUsdValueRevertsForNotAllowedToken() public {
        address notAllowed = address(0x1234);
        vm.expectRevert(DSCEngine.DSCEngine__TokenNotAllowedAsCollateral.selector);
        dscEngine.getRealTimeUsdValueOfCollateral(notAllowed, 1 ether);
    }

    function test_GetRealTimeUsdValueRevertsOnNegativePrice() public {
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(-1);
        vm.expectRevert(DSCEngine.DSCEngine__PriceFeedNegative.selector);
        dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 1 ether);
    }

    function test_GetRealTimeUsdValueRevertsOnZeroPrice() public {
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(0);
        vm.expectRevert(DSCEngine.DSCEngine__PriceFeedNegative.selector);
        dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 1 ether);
    }

    function test_GetRealTimeUsdValueReflectsUpdatedPrice() public {
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(3000e8); // ETH now $3,000
        // 2 ETH @ $3,000 → $6,000
        assertEq(dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 2 ether), 6000e18);
    }

    function test_GetRealTimeUsdValueRevertsIfStalePrice() public {
        // Mock feed's updatedAt is its deployment time; warp past the 3-hour timeout.
        vm.warp(block.timestamp + 3 hours + 1);
        vm.expectRevert(OracleLib.OracleLib__StalePriceFeed.selector);
        dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 1 ether);
    }

    function test_GetRealTimeUsdValueAtExactTimeoutStillWorks() public {
        // Boundary is inclusive: exactly OracleLib TIMEOUT (3 hours) old is still accepted.
        vm.warp(block.timestamp + 3 hours);
        assertEq(dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 1 ether), 2000e18);
    }

    function test_GetRealTimeUsdValueRevertsIfPriceFromFuture() public {
        // updatedAt ahead of block.timestamp is also treated as stale/invalid.
        MockV3Aggregator(wethUsdPriceFeedAddress).updateRoundData(1, 2000e8, block.timestamp + 1, block.timestamp);
        vm.expectRevert(OracleLib.OracleLib__StalePriceFeed.selector);
        dscEngine.getRealTimeUsdValueOfCollateral(wethTokenAddress, 1 ether);
    }

    function test_GetTokenAmountFromUsd() public {
        uint256 scaledUsdAmount = 100 * 10 ** 18;
        uint256 expectedWethTokenAmount = 0.05 ether;
        uint256 actualWethTokenAmount = dscEngine.getTokenAmountFromUsd(wethTokenAddress, scaledUsdAmount);
        assertEq(actualWethTokenAmount, expectedWethTokenAmount);
    }

    function test_GetTokenAmountFromUsdZeroAmount() public view {
        assertEq(dscEngine.getTokenAmountFromUsd(wethTokenAddress, 0), 0);
    }

    function test_GetTokenAmountFromUsdOneDollar() public view {
        // $1 at $2,000/ETH = 0.0005 ETH = 5e14 wei
        assertEq(dscEngine.getTokenAmountFromUsd(wethTokenAddress, 1 ether), 5e14);
    }

    function test_GetTokenAmountFromUsdSecondToken() public view {
        // $1,000 at $1,000/mock-WBTC = 1 whole mock-WBTC unit
        assertEq(dscEngine.getTokenAmountFromUsd(wbtcTokenAddress, 1000 ether), 1 ether);
    }

    function test_GetTokenAmountFromUsdRevertsForNotAllowedToken() public {
        vm.expectRevert(DSCEngine.DSCEngine__TokenNotAllowedAsCollateral.selector);
        dscEngine.getTokenAmountFromUsd(address(0x1234), 100 ether);
    }

    function test_GetTokenAmountFromUsdRevertsOnZeroPrice() public {
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(0);
        vm.expectRevert(DSCEngine.DSCEngine__PriceFeedNegative.selector);
        dscEngine.getTokenAmountFromUsd(wethTokenAddress, 100 ether);
    }

    function test_GetTokenAmountFromUsdRevertsOnNegativePrice() public {
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(-1);
        vm.expectRevert(DSCEngine.DSCEngine__PriceFeedNegative.selector);
        dscEngine.getTokenAmountFromUsd(wethTokenAddress, 100 ether);
    }

    function test_GetTokenAmountFromUsdRevertsIfStalePrice() public {
        vm.warp(block.timestamp + 3 hours + 1);
        vm.expectRevert(OracleLib.OracleLib__StalePriceFeed.selector);
        dscEngine.getTokenAmountFromUsd(wethTokenAddress, 100 ether);
    }

    /*//////////////////////////////////////////////////////////////
                       DEPOSIT COLLATERAL TEST
                       1. depositCollateral
                       2. depositCollateralAndMintDsc
    //////////////////////////////////////////////////////////////*/
    function test_RevertIfDepositedCollateralIsZero() public {
        vm.startPrank(USER);
        ERC20Mock(wethTokenAddress).approve(address(dscEngine), APPROVED_COLLATERAL_AMOUNT);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.depositCollateral(wethTokenAddress, 0);
        vm.stopPrank();
    }

    function test_DepositCollateralUpdatesStorageAndBalances() public {
        uint256 userBalanceBefore = ERC20Mock(wethTokenAddress).balanceOf(USER);

        _deposit(wethTokenAddress, APPROVED_COLLATERAL_AMOUNT);

        // Storage: engine's per-user collateral accounting updated.
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), APPROVED_COLLATERAL_AMOUNT);
        // Token movements: USER paid, engine received, allowance fully consumed.
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(USER), userBalanceBefore - APPROVED_COLLATERAL_AMOUNT);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), APPROVED_COLLATERAL_AMOUNT);
        assertEq(ERC20Mock(wethTokenAddress).allowance(USER, address(dscEngine)), 0);
    }

    function test_DepositCollateralEmitsEvent() public {
        // Approve first (in its own prank) so the Approval event is not the "next" event
        // that expectEmit checks — we want to assert on CollateralDeposited specifically.
        vm.startPrank(USER);
        ERC20Mock(wethTokenAddress).approve(address(dscEngine), APPROVED_COLLATERAL_AMOUNT);
        vm.stopPrank();

        vm.expectEmit(true, true, true, true, address(dscEngine));
        emit DSCEngine.CollateralDeposited(USER, wethTokenAddress, APPROVED_COLLATERAL_AMOUNT);

        vm.prank(USER);
        dscEngine.depositCollateral(wethTokenAddress, APPROVED_COLLATERAL_AMOUNT);
    }

    function test_DepositCollateralAccumulates() public {
        _deposit(wethTokenAddress, 10 ether);
        _deposit(wethTokenAddress, 15 ether);

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 25 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 25 ether);
    }

    function test_DepositCollateralSecondTokenIndependently() public {
        _deposit(wbtcTokenAddress, 10 ether);

        assertEq(dscEngine.getUserCollateralBalance(USER, wbtcTokenAddress), 10 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 0);
        assertEq(ERC20Mock(wbtcTokenAddress).balanceOf(address(dscEngine)), 10 ether);
        // A different user who never deposited has a zero recorded balance.
        assertEq(dscEngine.getUserCollateralBalance(address(2), wbtcTokenAddress), 0);
    }

    function test_DepositRevertsIfTokenNotAllowed() public {
        //address notAllowed = address(0x1234);
        ERC20Mock randomToken = new ERC20Mock();
        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__TokenNotAllowedAsCollateral.selector);
        dscEngine.depositCollateral(address(randomToken), 10 ether);
        vm.stopPrank();

        // Nothing was recorded or moved.
        assertEq(dscEngine.getUserCollateralBalance(USER, address(randomToken)), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 0);
    }

    function test_DepositRevertsWithoutApproval() public {
        vm.startPrank(USER);
        // No approve() call: the token's transferFrom reverts (insufficient allowance).
        //ERC20Mock(wethTokenAddress).approve(address(dscEngine), APPROVED_COLLATERAL_AMOUNT);
        vm.expectRevert();
        dscEngine.depositCollateral(wethTokenAddress, 10 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 0);
    }

    function test_DepositRevertsWithInsufficientBalance() public {
        uint256 tooMuch = USER_STARTING_ERC20_COLLATERAL_BALANCE + 1 ether;
        vm.startPrank(USER);
        ERC20Mock(wethTokenAddress).approve(address(dscEngine), tooMuch);
        // Approved, but USER does not own that many tokens → transferFrom reverts.
        vm.expectRevert();
        dscEngine.depositCollateral(wethTokenAddress, tooMuch);
        vm.stopPrank();

        // The pre-transfer storage credit is rolled back with the revert.
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                       MINT DSC TEST
    //////////////////////////////////////////////////////////////*/
    // Reference numbers used below (mock prices):
    //   Deposit 10 ether WETH @ $2,000 = $20,000 collateral.
    //   Health factor >= 1 requires collateral >= 2x debt, so max mint = 10,000 DSC.

    function test_MintDscRevertsIfAmountIsZero() public {
        _deposit(wethTokenAddress, 10 ether);

        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.mintDsc(0);
        vm.stopPrank();
    }

    function test_MintDscRevertsWithoutCollateral() public {
        // No deposit at all: collateral value 0 → health factor 0 → revert.
        // _deposit(wethTokenAddress, 10 ether);
        vm.startPrank(USER);
        vm.expectRevert(abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorBelowThreshold.selector, uint256(0)));
        dscEngine.mintDsc(1 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dsc.balanceOf(USER), 0);
    }

    function test_MintDscWithinLimitUpdatesStorageAndBalance() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000 collateral

        _mint(5000 ether); // This is 5000 DSC in 18 decimal places, 1DSC=1$,so this is just 5000 $

        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(USER), 5000 ether);
        // adjusted collateral = 20000 * 50/100 = 10000; HF = 10000/5000 = 2.0
        assertEq(dscEngine.getHealthFactor(USER), 2e18);
    }

    function test_MintDscAtExactBoundarySucceeds() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000 collateral

        _mint(10000 ether); // exactly 200% collateralized, This is 10000 DSC in 18 decimal places, 1DSC=1$,so this is just 10000 $

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
        assertEq(dscEngine.getHealthFactor(USER), 1e18);
    }

    function test_MintDscAboveBoundaryReverts() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000 collateral → max healthy mint 10,000 DSC

        uint256 attempt = 10000 ether + 1; //This is 10001 DSC in 18 decimal places, 1DSC=1$,so this is just 10001 $
        // HF after the attempted mint: adjusted collateral (10000e18) * 1e18 / attempted debt.
        uint256 expectedHealthFactor = (10000e18 * 1e18) / attempt;

        vm.startPrank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorBelowThreshold.selector, expectedHealthFactor)
        );
        dscEngine.mintDsc(attempt);
        vm.stopPrank();

        // Revert rolled back both the recorded debt and the token mint.
        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dsc.balanceOf(USER), 0);
    }

    function test_MintDscCumulativeUpToBoundary() public {
        _deposit(wethTokenAddress, 10 ether); //$20,000 collateral

        _mint(6000 ether); //6000$
        _mint(4000 ether); // cumulative 10,000 = exactly 200%

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
        assertEq(dscEngine.getHealthFactor(USER), 1e18);
    }

    function test_MintDscCumulativeAboveBoundaryReverts() public {
        _deposit(wethTokenAddress, 10 ether);

        _mint(6000 ether);

        // One more DSC over the cumulative limit: debt 10,001 vs adjusted collateral 10,000.
        uint256 adjustedCollateral = 10000e18;
        uint256 attemptedDebt = 10001 ether;
        uint256 expectedHealthFactor = (adjustedCollateral * 1e18) / attemptedDebt;
        vm.startPrank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorBelowThreshold.selector, expectedHealthFactor)
        );
        dscEngine.mintDsc(4001 ether);
        vm.stopPrank();

        // Only the first (successful) mint remains recorded.
        assertEq(dscEngine.getUserDscMinted(USER), 6000 ether);
        assertEq(dsc.balanceOf(USER), 6000 ether);
    }

    /*//////////////////////////////////////////////////////////////
                 HEALTH FACTOR / ACCOUNT INFO TEST
    //////////////////////////////////////////////////////////////*/
    function test_GetHealthFactorIsMaxWithZeroDebt() public view {
        // No deposits, no mints.
        assertEq(dscEngine.getHealthFactor(USER), type(uint256).max);
    }

    function test_GetHealthFactorIsMaxAfterDepositOnly() public {
        _deposit(wethTokenAddress, 10 ether);
        assertEq(dscEngine.getHealthFactor(USER), type(uint256).max);
    }

    function test_GetHealthFactorBoundaryAndHealthy() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000 collateral

        _mint(5000 ether);
        assertEq(dscEngine.getHealthFactor(USER), 2e18); // 20,000 / 2 / 5,000 = 2.0

        _mint(5000 ether); // cumulative 10,000
        assertEq(dscEngine.getHealthFactor(USER), 1e18); // exactly 200%
    }

    function test_GetHealthFactorBelowThresholdAfterPriceDrop() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000 collateral @ $2,000/ETH
        _mint(10000 ether); // HF = 1.0
        assertEq(dscEngine.getHealthFactor(USER), 1e18);

        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1500e8); // ETH drops to $1,500

        // Collateral now $15,000; adjusted = 7,500; HF = 7500/10000 = 0.75 → liquidatable.
        assertEq(dscEngine.getHealthFactor(USER), 0.75e18);
    }

    function test_MintRevertsAfterPriceDropMakesPositionUnhealthy() public {
        _deposit(wethTokenAddress, 10 ether); //$20,000
        _mint(10000 ether); // $10,000 Dept

        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1500e8);

        // Even minting 1 more DSC must revert: debt 10,001 vs adjusted collateral 7,500.
        uint256 adjustedCollateral = 7500e18;
        uint256 attemptedDebt = 10001 ether;
        uint256 expectedHealthFactor = (adjustedCollateral * 1e18) / attemptedDebt;
        vm.startPrank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorBelowThreshold.selector, expectedHealthFactor)
        );
        dscEngine.mintDsc(1 ether);
        vm.stopPrank();
    }

    function test_GetAccountCollateralValueInUsdNoDeposits() public view {
        assertEq(dscEngine.getAccountCollateralValueInUsd(USER), 0);
    }

    function test_GetAccountCollateralValueInUsdSingleToken() public {
        _deposit(wethTokenAddress, 10 ether); // 10 ETH @ $2,000, $20,000
        assertEq(dscEngine.getAccountCollateralValueInUsd(USER), 20000e18);
    }

    function testGetAccountCollateralValueInUsdTwoTokens() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000
        _deposit(wbtcTokenAddress, 10 ether); // 10 mock-WBTC @ $1,000 = $10,000
        assertEq(dscEngine.getAccountCollateralValueInUsd(USER), 30000e18);
    }

    function test_GetAccountCollateralValueInUsdAfterPriceUpdate() public {
        _deposit(wethTokenAddress, 10 ether);
        _deposit(wbtcTokenAddress, 10 ether);

        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // ETH now $1,000

        // 10 ETH @ $1,000 ($10,000) + 10 mock-WBTC @ $1,000 ($10,000) = $20,000
        assertEq(dscEngine.getAccountCollateralValueInUsd(USER), 20000e18);
    }

    function test_GetAccountCollateralValueInUsdSkipsZeroBalanceTokens() public {
        _deposit(wethTokenAddress, 10 ether); // WETH only; mock-WBTC balance stays 0

        // Break the WBTC feed. Valuation must skip the zero-balance token instead of
        // reverting on its feed, so it still returns just the WETH value.
        MockV3Aggregator(wbtcUsdPriceFeedAddress).updateAnswer(0);
        assertEq(dscEngine.getAccountCollateralValueInUsd(USER), 20000e18);
    }

    function test_GetAccountInformationEmptyAccount() public view {
        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dscEngine.getAccountInformation(USER);
        assertEq(totalDscMinted, 0);
        assertEq(collateralValueInUsd, 0);
    }

    function test_GetAccountInformationDepositOnly() public {
        _deposit(wethTokenAddress, 10 ether);

        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dscEngine.getAccountInformation(USER);
        assertEq(totalDscMinted, 0);
        assertEq(collateralValueInUsd, 20000e18);
    }

    function test_GetAccountInformationAfterMint() public {
        _deposit(wethTokenAddress, 10 ether); //$20,000
        _mint(5000 ether); //$5000

        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dscEngine.getAccountInformation(USER);
        assertEq(totalDscMinted, 5000 ether);
        assertEq(collateralValueInUsd, 20000e18);
    }

    function test_GetAccountInformationTwoTokens() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000
        _deposit(wbtcTokenAddress, 10 ether); // $10,000
        _mint(5000 ether);

        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dscEngine.getAccountInformation(USER);
        assertEq(totalDscMinted, 5000 ether);
        assertEq(collateralValueInUsd, 30000e18);
    }

    /*//////////////////////////////////////////////////////////////
             DEPOSIT COLLATERAL AND MINT DSC TEST
             (depositCollateralAndMintDsc — deposit + mint in ONE call)
    //////////////////////////////////////////////////////////////*/
    // Reference numbers (mock prices): 10 ether WETH @ $2,000 = $20,000 collateral.
    // Health factor >= 1 requires collateral >= 2x debt, so max mint = 10,000 DSC.

    function test_DepositAndMintUpdatesAllStorageAndBalances() public {
        // Approve first (separate prank) so expectEmit sees CollateralDeposited, not Approval.
        vm.startPrank(USER);
        ERC20Mock(wethTokenAddress).approve(address(dscEngine), 10 ether);
        vm.stopPrank();

        vm.expectEmit(true, true, true, true, address(dscEngine));
        emit DSCEngine.CollateralDeposited(USER, wethTokenAddress, 10 ether);

        vm.startPrank(USER);
        dscEngine.depositCollateralAndMintDsc(wethTokenAddress, 10 ether, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(USER), 5000 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(USER), USER_STARTING_ERC20_COLLATERAL_BALANCE - 10 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 10 ether);
        assertEq(dscEngine.getHealthFactor(USER), 2e18);
    }

    function test_DepositAndMintAtExactBoundary() public {
        vm.startPrank(USER);
        ERC20Mock(wethTokenAddress).approve(address(dscEngine), 10 ether);
        dscEngine.depositCollateralAndMintDsc(wethTokenAddress, 10 ether, 10000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
        assertEq(dscEngine.getHealthFactor(USER), 1e18);
    }

    function test_DepositAndMintRevertsIfCollateralZero() public {
        // depositCollateral's moreThanZero modifier fires first; nothing is minted.
        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.depositCollateralAndMintDsc(wethTokenAddress, 0, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dsc.balanceOf(USER), 0);
    }

    function test_DepositAndMintRevertsIfMintZeroAndRollsBackDeposit() public {
        // mintDsc's moreThanZero modifier fires second — the deposit leg must roll back too.
        vm.startPrank(USER);
        ERC20Mock(wethTokenAddress).approve(address(dscEngine), 10 ether);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.depositCollateralAndMintDsc(wethTokenAddress, 10 ether, 0);
        vm.stopPrank();

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(USER), USER_STARTING_ERC20_COLLATERAL_BALANCE);
    }

    function test_DepositAndMintRevertsIfTokenNotAllowed() public {
        address notAllowed = address(0x1234);
        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__TokenNotAllowedAsCollateral.selector);
        dscEngine.depositCollateralAndMintDsc(notAllowed, 10 ether, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dsc.balanceOf(USER), 0);
    }

    function test_DepositAndMintRevertsAboveBoundaryAndRollsBackDeposit() public {
        // 10 ether collateral = $20,000 → max healthy mint is 10,000 DSC; 10,001 breaks HF.
        uint256 attempt = 10000 ether + 1;
        uint256 expectedHealthFactor = (10000e18 * 1e18) / attempt;

        vm.startPrank(USER);
        ERC20Mock(wethTokenAddress).approve(address(dscEngine), 10 ether);
        vm.expectRevert(
            abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorBelowThreshold.selector, expectedHealthFactor)
        );
        dscEngine.depositCollateralAndMintDsc(wethTokenAddress, 10 ether, attempt);
        vm.stopPrank();

        // Atomicity: the deposit leg is rolled back along with the failed mint.
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 0);
        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 0);
        assertEq(dsc.balanceOf(USER), 0);
    }

    function test_DepositAndMintRevertsWithoutApproval() public {
        vm.startPrank(USER);
        vm.expectRevert();
        dscEngine.depositCollateralAndMintDsc(wethTokenAddress, 10 ether, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 0);
        assertEq(dscEngine.getUserDscMinted(USER), 0);
    }

    function test_DepositAndMintSecondToken() public {
        // 10 mock-WBTC @ $1,000 = $10,000 collateral → minting 5,000 DSC is exactly 200%.
        vm.startPrank(USER);
        ERC20Mock(wbtcTokenAddress).approve(address(dscEngine), 10 ether);
        dscEngine.depositCollateralAndMintDsc(wbtcTokenAddress, 10 ether, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserCollateralBalance(USER, wbtcTokenAddress), 10 ether);
        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(USER), 5000 ether);
        assertEq(dscEngine.getHealthFactor(USER), 1e18);
    }

    /*//////////////////////////////////////////////////////////////
             REDEEM COLLATERAL TEST
             (redeemCollateral + _redeemCollateral, tested indirectly)
    //////////////////////////////////////////////////////////////*/
    function test_RedeemCollateralNoDebtWithdrawAll() public {
        _deposit(wethTokenAddress, 10 ether);

        vm.expectEmit(true, true, true, true, address(dscEngine));
        emit DSCEngine.CollateralRedeemed(USER, USER, wethTokenAddress, 10 ether);

        vm.prank(USER);
        dscEngine.redeemCollateral(wethTokenAddress, 10 ether);

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(USER), USER_STARTING_ERC20_COLLATERAL_BALANCE);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 0);
    }

    function test_RedeemCollateralPartialWithDebtKeepsHFHealthy() public {
        _deposit(wethTokenAddress, 20 ether); // $40,000 collateral
        _mint(10000 ether); // HF = 2.0

        vm.prank(USER);
        dscEngine.redeemCollateral(wethTokenAddress, 10 ether); // withdraw $20,000 worth

        // Remaining: $20,000 collateral vs $10,000 debt → HF exactly 1.0, debt untouched.
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dscEngine.getHealthFactor(USER), 1e18);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 10 ether);
    }

    function test_RedeemCollateralRevertsIfHFTooLow() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000
        _mint(10000 ether); // HF = 1.0

        // Withdrawing 1 ether leaves $18,000 collateral → adjusted $9,000 → HF 0.9 < 1.
        vm.startPrank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorBelowThreshold.selector, uint256(0.9e18))
        );
        dscEngine.redeemCollateral(wethTokenAddress, 1 ether);
        vm.stopPrank();

        // The transfer and storage deduction are rolled back.
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 10 ether);
    }

    function test_RedeemCollateralRevertsIfWithdrawAllWithDebt() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(10000 ether);

        // Withdrawing every wei of collateral with debt outstanding → HF 0.
        vm.startPrank(USER);
        vm.expectRevert(abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorBelowThreshold.selector, uint256(0)));
        dscEngine.redeemCollateral(wethTokenAddress, 10 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 10 ether);
    }

    function test_RedeemCollateralRevertsIfExceedsBalance() public {
        _deposit(wethTokenAddress, 10 ether);

        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__InsufficientCollateralBalance.selector);
        dscEngine.redeemCollateral(wethTokenAddress, 10 ether + 1);
        vm.stopPrank();

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
    }

    function test_RedeemCollateralRevertsIfZero() public {
        _deposit(wethTokenAddress, 10 ether);

        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.redeemCollateral(wethTokenAddress, 0);
        vm.stopPrank();
    }

    function test_RedeemCollateralOtherUserCannotRedeem() public {
        _deposit(wethTokenAddress, 10 ether);

        // The public wrapper always redeems from msg.sender — address(2) has deposited 0.
        vm.startPrank(address(2));
        vm.expectRevert(DSCEngine.DSCEngine__InsufficientCollateralBalance.selector);
        dscEngine.redeemCollateral(wethTokenAddress, 1 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 10 ether);
    }

    /*//////////////////////////////////////////////////////////////
             BURN DSC TEST
             (burnDsc + _burnDsc, tested indirectly)
    //////////////////////////////////////////////////////////////*/
    // Reference setup: deposit 10 ether WETH ($20,000), mint 10,000 DSC (HF = 1.0).

    function test_BurnDscPartial() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 5000 ether);

        vm.prank(USER);
        dscEngine.burnDsc(5000 ether);

        // Debt, wallet balance, and total supply all drop by 5,000; collateral untouched.
        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(USER), 5000 ether);
        assertEq(dsc.totalSupply(), 5000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
        assertEq(dscEngine.getHealthFactor(USER), 2e18);
    }

    function test_BurnDscFull() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 10000 ether);

        vm.prank(USER);
        dscEngine.burnDsc(10000 ether);

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dsc.balanceOf(USER), 0);
        assertEq(dsc.totalSupply(), 0);
        assertEq(dscEngine.getHealthFactor(USER), type(uint256).max);
    }

    function test_BurnDscRevertsIfZero() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(10000 ether);

        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.burnDsc(0);
        vm.stopPrank();
    }

    function test_BurnDscRevertsIfExceedsMintedDebt() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 10001 ether);

        // The debt-record check inside _burnDsc fires before any token transfer.
        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__InsufficientDscBalance.selector);
        dscEngine.burnDsc(10001 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
    }

    function test_BurnDscRevertsIfWalletBalanceInsufficient() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(10000 ether);

        // Spend half the DSC: wallet 5,000 but recorded debt still 10,000.
        vm.prank(USER);
        dsc.transfer(address(2), 5000 ether);
        _approveDscFor(USER, 6000 ether);

        // Burning 6,000 needs 6,000 in the wallet — only 5,000 left → transferFrom reverts.
        vm.startPrank(USER);
        vm.expectRevert();
        dscEngine.burnDsc(6000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 5000 ether);
        assertEq(dsc.totalSupply(), 10000 ether);
    }

    function test_BurnDscRevertsWithoutApproval() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(10000 ether);
        // No DSC approval given to the engine.

        vm.startPrank(USER);
        vm.expectRevert();
        dscEngine.burnDsc(5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
    }

    function test_BurnDscRevertsIfNoDebt() public {
        _deposit(wethTokenAddress, 10 ether);
        _approveDscFor(USER, 1 ether);

        // Never minted anything: recorded debt is 0, so even 1 wei cannot be burned.
        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__InsufficientDscBalance.selector);
        dscEngine.burnDsc(1 ether);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
             REDEEM COLLATERAL FOR DSC TEST
             (redeemCollateralForDsc = burnDsc + redeemCollateral in ONE call)
    //////////////////////////////////////////////////////////////*/
    // Reference setup: deposit 20 ether WETH ($40,000), mint 10,000 DSC (HF = 2.0), approve DSC.

    function test_RedeemForDscPartial() public {
        _deposit(wethTokenAddress, 20 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 5000 ether);

        vm.startPrank(USER);
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 10 ether, 5000 ether);
        vm.stopPrank();

        // Burned 5,000 (debt + wallet down), withdrew 10 ether (10 recorded, 10 back in wallet).
        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(USER), 5000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(USER), USER_STARTING_ERC20_COLLATERAL_BALANCE - 10 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 10 ether);
        // Remaining: $20,000 collateral vs $5,000 debt → HF 2.0.
        assertEq(dscEngine.getHealthFactor(USER), 2e18);
    }

    function test_RedeemForDscFullExit() public {
        _deposit(wethTokenAddress, 20 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 10000 ether);

        vm.startPrank(USER);
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 20 ether, 10000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 0);
        assertEq(dsc.balanceOf(USER), 0);
        assertEq(dsc.totalSupply(), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(USER), USER_STARTING_ERC20_COLLATERAL_BALANCE);
        assertEq(dscEngine.getHealthFactor(USER), type(uint256).max);
    }

    function test_RedeemForDscEmitsRedeemedEvent() public {
        _deposit(wethTokenAddress, 20 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 5000 ether);

        vm.expectEmit(true, true, true, true, address(dscEngine));
        emit DSCEngine.CollateralRedeemed(USER, USER, wethTokenAddress, 10 ether);

        vm.prank(USER);
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 10 ether, 5000 ether);
    }

    function test_RedeemForDscRevertsIfBurnZero() public {
        _deposit(wethTokenAddress, 20 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 10000 ether);

        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 10 ether, 0);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 20 ether);
    }

    function test_RedeemForDscRevertsIfRedeemZeroAndRollsBackBurn() public {
        _deposit(wethTokenAddress, 20 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 5000 ether);

        // burnDsc leg runs first and succeeds, then redeemCollateral(0) reverts:
        // the burn must roll back with it (atomicity of the combined call).
        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 0, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
        assertEq(dsc.totalSupply(), 10000 ether);
    }

    function test_RedeemForDscRevertsIfBurnExceedsDebt() public {
        _deposit(wethTokenAddress, 20 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 10001 ether);

        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__InsufficientDscBalance.selector);
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 10 ether, 10001 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 20 ether);
    }

    function test_RedeemForDscRevertsIfWithdrawBreaksHFAndRollsBackBurn() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000
        _mint(10000 ether); // HF = 1.0
        _approveDscFor(USER, 5000 ether);

        // Burn 5,000 (debt → 5,000), then withdraw ALL collateral → HF 0 → revert.
        vm.startPrank(USER);
        vm.expectRevert(abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorBelowThreshold.selector, uint256(0)));
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 10 ether, 5000 ether);
        vm.stopPrank();

        // Burn rolled back: debt, wallet DSC, and collateral record are all restored.
        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
        assertEq(dsc.totalSupply(), 10000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 10 ether);
    }

    function test_RedeemForDscRevertsIfWithdrawExceedsDeposited() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(10000 ether);
        _approveDscFor(USER, 5000 ether);

        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__InsufficientCollateralBalance.selector);
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 11 ether, 5000 ether);
        vm.stopPrank();

        // Burn leg rolled back as well.
        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
    }

    function test_RedeemForDscRevertsWithoutDscApproval() public {
        _deposit(wethTokenAddress, 20 ether);
        _mint(10000 ether);
        // No DSC approval: burnDsc's transferFrom reverts before anything else happens.

        vm.startPrank(USER);
        vm.expectRevert();
        dscEngine.redeemCollateralForDsc(wethTokenAddress, 10 ether, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dsc.balanceOf(USER), 10000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 20 ether);
    }

    /*//////////////////////////////////////////////////////////////
                       LIQUIDATE TEST
    //////////////////////////////////////////////////////////////*/
    // Standard bad-position recipe used by most tests below:
    //   USER deposits 7 ether WETH and mints 5,000 DSC while ETH = $2,000
    //   (collateral $14,000, HF = 1.4), then the mock ETH price drops to $1,000
    //   (collateral $7,000, ratio 140%, HF = 0.7 → liquidatable).
    //   LIQUIDATOR is funded with DSC transferred from USER and approves the engine.
    // Seizure math: tokenAmount = debtToCover / price; seized = that * 110/100 (10% bonus).

    function test_LiquidateFull() public {
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether);
        _fundLiquidatorWithDsc(5000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // ETH $2,000 → $1,000
        _approveDscFor(LIQUIDATOR, 5000 ether);
        assertEq(dscEngine.getHealthFactor(USER), 0.7e18);

        // Covering $5,000 of debt at $1,000/ETH seizes $5,000 of ETH (5 ether) + 10% bonus.
        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(dscEngine));
        emit DSCEngine.CollateralLiquidated(LIQUIDATOR, USER, wethTokenAddress, 5000 ether, 5.5 ether);

        vm.prank(LIQUIDATOR);
        dscEngine.liquidate(wethTokenAddress, USER, 5000 ether);

        // The shared _redeemCollateral does NOT emit CollateralRedeemed during liquidation.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 redeemedEventCount = 0;
        bytes32 redeemedTopic = keccak256("CollateralRedeemed(address,address,address,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == redeemedTopic) redeemedEventCount++;
        }
        assertEq(redeemedEventCount, 0);

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 1.5 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(USER), USER_STARTING_ERC20_COLLATERAL_BALANCE - 7 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(LIQUIDATOR), 5.5 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 1.5 ether);
        assertEq(dsc.totalSupply(), 0);
        assertEq(dscEngine.getHealthFactor(USER), type(uint256).max);
    }

    function test_LiquidatePartial() public {
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether);
        _fundLiquidatorWithDsc(5000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // HF → 0.7
        _approveDscFor(LIQUIDATOR, 2500 ether);

        vm.prank(LIQUIDATOR);
        dscEngine.liquidate(wethTokenAddress, USER, 2500 ether); // seizes 2.75 ether

        assertEq(dscEngine.getUserDscMinted(USER), 2500 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 4.25 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 2500 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(LIQUIDATOR), 2.75 ether);
        // Remaining $4,250 collateral vs $2,500 debt: adjusted $2,125 → HF 0.85 (still liquidatable).
        assertEq(dscEngine.getHealthFactor(USER), 0.85e18);
    }

    function test_LiquidateSequentialPartials() public {
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether);
        _fundLiquidatorWithDsc(5000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // HF → 0.7

        _approveDscFor(LIQUIDATOR, 2500 ether);
        vm.prank(LIQUIDATOR);
        dscEngine.liquidate(wethTokenAddress, USER, 2500 ether); // seizes 2.75 ether, HF → 0.85

        _approveDscFor(LIQUIDATOR, 2500 ether);
        vm.prank(LIQUIDATOR);
        dscEngine.liquidate(wethTokenAddress, USER, 2500 ether); // seizes another 2.75 ether, debt → 0

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 1.5 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 0);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(LIQUIDATOR), 5.5 ether);
        assertEq(dscEngine.getHealthFactor(USER), type(uint256).max);
    }

    function test_LiquidateRevertsIfHealthy() public {
        _deposit(wethTokenAddress, 10 ether);
        _mint(5000 ether); // HF = 2.0, healthy
        _fundLiquidatorWithDsc(1000 ether);
        _approveDscFor(LIQUIDATOR, 1000 ether);

        vm.startPrank(LIQUIDATOR);
        vm.expectRevert(DSCEngine.DSCEngine__HealthFactorOk.selector);
        dscEngine.liquidate(wethTokenAddress, USER, 1 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 1000 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(LIQUIDATOR), 0);
    }

    function test_LiquidateRevertsIfDebtToCoverZero() public {
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8);

        // The moreThanZero modifier fires before the function body.
        vm.startPrank(LIQUIDATOR);
        vm.expectRevert(DSCEngine.DSCEngine__AmountMustBeMoreThanZero.selector);
        dscEngine.liquidate(wethTokenAddress, USER, 0);
        vm.stopPrank();
    }

    function test_LiquidateRevertsIfCollateralNotAllowed() public {
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8);

        vm.startPrank(LIQUIDATOR);
        vm.expectRevert(DSCEngine.DSCEngine__TokenNotAllowedAsCollateral.selector);
        dscEngine.liquidate(address(0x1234), USER, 1000 ether);
        vm.stopPrank();
    }

    function test_LiquidateRevertsAtExactly110Percent() public {
        _deposit(wethTokenAddress, 11 ether); // $22,000 @ $2,000
        _mint(10000 ether); // HF = 1.1
        _fundLiquidatorWithDsc(5000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // collateral $11,000, HF 0.55
        _approveDscFor(LIQUIDATOR, 5000 ether);

        // Covering $5,000 seizes $5,500: leaves $5,500 vs $5,000 debt → HF still 0.55 (unchanged).
        uint256 hf055 = 550000000000000000;
        vm.startPrank(LIQUIDATOR);
        vm.expectRevert(abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorNotImproved.selector, hf055, hf055));
        dscEngine.liquidate(wethTokenAddress, USER, 5000 ether);
        vm.stopPrank();

        // Fully rolled back: liquidator keeps DSC, user keeps debt and collateral record.
        assertEq(dsc.balanceOf(LIQUIDATOR), 5000 ether);
        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 11 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(address(dscEngine)), 11 ether);
    }

    function test_LiquidateRevertsBelow110Percent() public {
        _deposit(wethTokenAddress, 10.5 ether); // $21,000 @ $2,000
        _mint(10000 ether); // HF = 1.05
        _fundLiquidatorWithDsc(5000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // collateral $10,500, HF 0.525
        _approveDscFor(LIQUIDATOR, 5000 ether);

        // Covering $5,000 seizes $5,500: leaves $5,000 vs $5,000 debt → HF 0.50 (worsened from 0.525).
        uint256 endingHf = 500000000000000000;
        uint256 startingHf = 525000000000000000;
        vm.startPrank(LIQUIDATOR);
        vm.expectRevert(
            abi.encodeWithSelector(DSCEngine.DSCEngine__HealthFactorNotImproved.selector, endingHf, startingHf)
        );
        dscEngine.liquidate(wethTokenAddress, USER, 5000 ether);
        vm.stopPrank();

        assertEq(dsc.balanceOf(LIQUIDATOR), 5000 ether);
        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10.5 ether);
    }

    function test_LiquidateRevertsIfDebtToCoverExceedsUserDebt() public {
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether); // user debt = 5,000 DSC
        _fundLiquidatorWithDsc(5000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // HF → 0.7
        _approveDscFor(LIQUIDATOR, 5000 ether + 1);

        // Covering even 1 wei more than the user's total debt → _burnDsc's debt check reverts.
        vm.startPrank(LIQUIDATOR);
        vm.expectRevert(DSCEngine.DSCEngine__InsufficientDscBalance.selector);
        dscEngine.liquidate(wethTokenAddress, USER, 5000 ether + 1);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 5000 ether);
    }

    function test_LiquidateRevertsIfSeizedExceedsUserCollateral() public {
        _deposit(wethTokenAddress, 10 ether); // $20,000 @ $2,000
        _mint(10000 ether); // HF = 1.0 at mint time
        _fundLiquidatorWithDsc(10000 ether);
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // collateral $10,000 → HF 0.5
        _approveDscFor(LIQUIDATOR, 10000 ether);

        // Covering all $10,000 debt would seize $11,000 worth (11 ether) — more than the
        // 10 ether the user deposited → _redeemCollateral reverts, rolling back the burn.
        vm.startPrank(LIQUIDATOR);
        vm.expectRevert(DSCEngine.DSCEngine__InsufficientCollateralBalance.selector);
        dscEngine.liquidate(wethTokenAddress, USER, 10000 ether);
        vm.stopPrank();

        assertEq(dsc.balanceOf(LIQUIDATOR), 10000 ether);
        assertEq(dsc.totalSupply(), 10000 ether);
        assertEq(dscEngine.getUserDscMinted(USER), 10000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 10 ether);
    }

    function test_LiquidateRevertsIfLiquidatorHasInsufficientDsc() public {
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether);
        _fundLiquidatorWithDsc(4000 ether); // liquidator holds only 4,000 DSC
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // HF → 0.7
        _approveDscFor(LIQUIDATOR, 5000 ether); // approved enough, but balance is short

        // _burnDsc's transferFrom reverts on insufficient balance.
        vm.startPrank(LIQUIDATOR);
        vm.expectRevert();
        dscEngine.liquidate(wethTokenAddress, USER, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 4000 ether);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 7 ether);
    }

    function test_LiquidateRevertsIfLiquidatorHasNoApproval() public {
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether);
        _fundLiquidatorWithDsc(5000 ether); // holds DSC but never approved the engine
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8); // HF → 0.7

        vm.startPrank(LIQUIDATOR);
        vm.expectRevert();
        dscEngine.liquidate(wethTokenAddress, USER, 5000 ether);
        vm.stopPrank();

        assertEq(dscEngine.getUserDscMinted(USER), 5000 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 5000 ether);
    }

    function test_LiquidateSucceedsEvenIfLiquidatorUnhealthy() public {
        // Liquidator has their OWN position, healthy at $2,000 (HF = 1.0), holding 10,000 DSC.
        ERC20Mock(wethTokenAddress).mint(LIQUIDATOR, USER_STARTING_ERC20_COLLATERAL_BALANCE);
        _depositFor(LIQUIDATOR, wethTokenAddress, 10 ether);
        _mintFor(LIQUIDATOR, 10000 ether);

        // USER's bad position: $14,000 collateral, $5,000 debt (HF = 1.4 at $2,000).
        _deposit(wethTokenAddress, 7 ether);
        _mint(5000 ether);

        // Price drop to $1,000: USER HF → 0.7 (liquidatable), LIQUIDATOR HF → 0.5 (unhealthy).
        MockV3Aggregator(wethUsdPriceFeedAddress).updateAnswer(1000e8);
        _approveDscFor(LIQUIDATOR, 5000 ether);
        assertEq(dscEngine.getHealthFactor(LIQUIDATOR), 0.5e18);

        // liquidate does NOT check the liquidator's own health factor, so this succeeds:
        // USER's debt is fully covered and 5.5 ether seized, despite liquidator HF = 0.5.
        vm.prank(LIQUIDATOR);
        dscEngine.liquidate(wethTokenAddress, USER, 5000 ether);

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dscEngine.getUserCollateralBalance(USER, wethTokenAddress), 1.5 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 5000 ether);
        assertEq(ERC20Mock(wethTokenAddress).balanceOf(LIQUIDATOR), 995.5 ether);
        // Liquidator's own position/debt are untouched and still unhealthy.
        assertEq(dscEngine.getUserDscMinted(LIQUIDATOR), 10000 ether);
        assertEq(dscEngine.getHealthFactor(LIQUIDATOR), 0.5e18);
    }

    function test_LiquidateSecondToken() public {
        _deposit(wbtcTokenAddress, 28 ether); // 28 mock-WBTC @ $1,000 = $28,000
        _mint(10000 ether); // HF = 1.4
        _fundLiquidatorWithDsc(10000 ether);
        MockV3Aggregator(wbtcUsdPriceFeedAddress).updateAnswer(500e8); // mock-WBTC → $500, HF 0.7
        _approveDscFor(LIQUIDATOR, 10000 ether);
        assertEq(dscEngine.getHealthFactor(USER), 0.7e18);

        // Cover $10,000 debt: $10,000 / $500 = 20 units, +10% bonus = 22 units seized.
        vm.prank(LIQUIDATOR);
        dscEngine.liquidate(wbtcTokenAddress, USER, 10000 ether);

        assertEq(dscEngine.getUserDscMinted(USER), 0);
        assertEq(dscEngine.getUserCollateralBalance(USER, wbtcTokenAddress), 6 ether);
        assertEq(dsc.balanceOf(LIQUIDATOR), 0);
        assertEq(ERC20Mock(wbtcTokenAddress).balanceOf(LIQUIDATOR), 22 ether);
        assertEq(ERC20Mock(wbtcTokenAddress).balanceOf(address(dscEngine)), 6 ether);
        assertEq(dsc.totalSupply(), 0);
        assertEq(dscEngine.getHealthFactor(USER), type(uint256).max);
    }
}
