/* Layout of Contract and Functions
    Layout of Contract:
         1. pragme solidity version
         2. imports
         3. custom errors
         4. interfaces, libraries,
         5. contracts
         5.1. Type declarations
         5.2. State variables
         5.3. Events
         5.4. Modifiers
         5.5. Functions

    Layout of Functions:
         5.5.1. constructor
         5.5.2. receive function (if exists)
         5.5.3. fallback function (if exists)
         5.5.4. external
         5.5.5. public
         5.5.6. internal
         5.5.7. private
         5.5.8. view & pure functions
*/

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;
import {DecentralizedStableCoin} from "./DecentralizedStableCoin.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/**
 * @title DSCEngine
 * @author Nitin Aggarwal
 *
 * The system is designed to be as minimal as possible, and have the tokens maintain a 1
 * token == $1 peg.
 * This stablecoin has the properties:
 * - Exogenous Collateral
 * - Dollar Pegged
 * - Algorithmically Stable
 *
 * It is similar to DAI if DAI had no governance, no fees, and was only backed by WETH and
 * WBTC.
 *
 * Our DSC system should always be over collateralized, At no point, should the value of all collateral
 * be less than the dollar backed value of all the DSC.
 * @notice This contract is the core of the DSC System. It handles all the logic for mining
 * and redeeming DSC, as well as depositing & withdrawing collateral.
 * @notice This contract is VERY loosely based on the MakerDAO DSS (DAI) system.
 */
contract DSCEngine is ReentrancyGuard {
    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/
    error DSCEngine__AmountMustBeMoreThanZero();
    error DSCEngine__TokenAndPriceFeedLengthMismatch();
    error DSCEngine__TokenNotAllowedAsCollateral();
    error DSCEngine__TransferFailed();
    error DSCEngine__PriceFeedNegative();
    error DSCEngine__UnsupportedDecimals();
    error DSCEngine__HealthFactorBelowThreshold(uint256 healthFactor);
    error DSCEngine__MintFailed();

    /*//////////////////////////////////////////////////////////////
                           STATE VARIABLES
    //////////////////////////////////////////////////////////////*/
    // Target decimals of every USD value this contract returns. USD values are DSC-denominated,
    // and DSC uses 18 decimals, so $1 is represented as 1e18.
    uint256 private constant USD_DECIMALS = 18;
    // Upper bound accepted for a collateral token's or price feed's decimals at deployment.
    // Keeps the runtime scaling exponents (see getRealTimeUsdValueOfCollateral) small and bounded.
    uint256 private constant MAX_SUPPORTED_DECIMALS = 18;
    // Only 50/100 (50%) of a user's collateral value counts towards their health factor.
    // healthFactor >= 1 therefore requires collateralValue >= 2 * minted DSC, i.e. the
    // position must be at least 200% collateralized (see _healthFactor).
    uint256 private constant LIQUIDATION_THRESHOLD = 50;
    uint256 private constant LIQUIDATION_PRECISION = 100;
    uint256 private constant PRECISION = 1e18;
    uint256 private constant MIN_HEALTH_FACTOR = 1e18;
    mapping(address token => address priceFeed) private s_collateralTokenToPriceFeedAddress;
    // Decimals of each collateral token (e.g. WETH = 18, WBTC = 8), read once in the constructor.
    mapping(address token => uint256 collateralDecimals) private s_tokenDecimals;
    // Decimals of each token's Chainlink price feed (e.g. ETH/USD = 8), read once in the constructor.
    mapping(address token => uint256 priceFeedDecimals) private s_priceFeedDecimals;
    mapping(address user => mapping(address token => uint256 amount)) private s_userCollateralByToken;
    mapping(address user => uint256 amountDscMinted) private s_userDscMinted;
    address[] private s_collateralTokens;

    DecentralizedStableCoin private immutable i_dscToken;

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/
    event CollateralDeposited(address indexed user, address indexed token, uint256 indexed amount);

    /*//////////////////////////////////////////////////////////////
                              MODIFIERS
    //////////////////////////////////////////////////////////////*/
    modifier moreThanZero(uint256 amount) {
        if (amount == 0) revert DSCEngine__AmountMustBeMoreThanZero();
        _;
    }

    modifier isAllowedCollateralToken(address token) {
        if (s_collateralTokenToPriceFeedAddress[token] == address(0)) revert DSCEngine__TokenNotAllowedAsCollateral();
        _;
    }

    /*//////////////////////////////////////////////////////////////
                                FUNCTIONS
    //////////////////////////////////////////////////////////////*/
    constructor(address[] memory tokenAddresses, address[] memory priceFeedAddresses, address dscTokenAddress) {
        // Each collateral token must be paired with exactly one USD price feed.
        if (tokenAddresses.length != priceFeedAddresses.length) revert DSCEngine__TokenAndPriceFeedLengthMismatch();
        // Set up every allowed collateral token, its price feed, and both of their decimals.
        // The decimals are queried ONCE here (they are effectively immutable for a token/feed)
        // and stored, so later USD conversions never need to call decimals() again — this also
        // means a token/feed without decimals() fails fast at deployment instead of at runtime.
        for (uint256 i = 0; i < tokenAddresses.length; i++) {
            address token = tokenAddresses[i];
            address priceFeedAddress = priceFeedAddresses[i];

            // Note: `decimals()` is NOT part of the core IERC20 interface — it lives in
            // IERC20Metadata, hence the different cast used for this one call.
            uint256 tokenDecimals = IERC20Metadata(token).decimals();
            uint256 feedDecimals = AggregatorV3Interface(priceFeedAddress).decimals();
            // Reject exotic decimals up front: the conversion math assumes each side
            // has at most MAX_SUPPORTED_DECIMALS decimals (covers WETH 18, WBTC/USDC 8/6,
            // and Chainlink feeds at 8 or 18).
            if (tokenDecimals > MAX_SUPPORTED_DECIMALS || feedDecimals > MAX_SUPPORTED_DECIMALS) {
                revert DSCEngine__UnsupportedDecimals();
            }

            s_collateralTokenToPriceFeedAddress[token] = priceFeedAddress;
            s_tokenDecimals[token] = tokenDecimals;
            s_priceFeedDecimals[token] = feedDecimals;
            s_collateralTokens.push(token);
            // ⚠️ Note: your test mocks must implement decimals() (OpenZeppelin's ERC20Mock does; Chainlink's MockV3Aggregator takes decimals in its constructor).
        }

        // set up the DSC token
        i_dscToken = DecentralizedStableCoin(dscTokenAddress);
    }

    ///////////////////////////////////////////////////
    // External Functions
    ///////////////////////////////////////////////////

    /**
     * @notice Deposits collateral and mints DSC in return in one transaction.
     * @dev Combines `depositCollateral` and `mintDsc`. The caller must have
     * approved this contract to spend `amountCollateral` of the collateral token,
     * and the resulting position must remain over-collateralized (health factor >= 1).
     * @param tokenCollateralAddress The address of the collateral token (e.g. WETH or WBTC).
     * @param amountCollateral The amount of collateral to deposit.
     * @param amountDscToMint The amount of DSC to mint.
     */
    function depositCollateralAndMintDsc(
        address tokenCollateralAddress,
        uint256 amountCollateral,
        uint256 amountDscToMint
    ) external {}

    /**
     * @notice Submits (burns) DSC and redeems collateral back in one transaction.
     * @dev Combines `burnDsc` and `redeemCollateral`. The caller must have approved
     * this contract to spend `amountDscToBurn` of DSC, and the remaining position
     * must remain healthy (health factor >= 1) after the redemption.
     * @param tokenCollateralAddress The address of the collateral token (e.g. WETH or WBTC).
     * @param amountCollateral The amount of collateral to withdraw.
     * @param amountDscToBurn The amount of DSC to burn (repay).
     */
    function redeemCollateralForDsc(address tokenCollateralAddress, uint256 amountCollateral, uint256 amountDscToBurn)
        external {}

    /**
     * @notice Liquidates an unhealthy user position.
     * @dev Can only be called when the user's health factor is < 1 (e.g. collateral
     * value below the 150% threshold relative to minted DSC). Burns `debtToCover`
     * DSC from the liquidator, seizes the equivalent value of collateral from the
     * user (plus a liquidation bonus), and gives it to the liquidator, so the
     * system returns to being over-collateralized.
     * @param collateral The address of the collateral token to seize (e.g. WETH or WBTC).
     * @param user The address of the user to be liquidated.
     * @param debtToCover The amount of DSC debt to cover (burn) on behalf of `user`.
     */
    function liquidate(address collateral, address user, uint256 debtToCover) external {}

    ///////////////////////////////////////////////////
    // Public Functions
    ///////////////////////////////////////////////////

    /**
     * @notice Deposits collateral only, without minting any DSC.
     * @dev Transfers `amountCollateral` of the collateral token from the caller
     * into this contract and credits it to the caller's deposited balance.
     * The caller must have approved this contract to spend the tokens.
     * This function calls the collateral token's `transferFrom` function to move the tokens
     * from the caller to this contract. The caller must approve this contract to spend
     * their tokens first. The contract uses `nonReentrant` because it interacts with an
     * external contract. Once transferred, the collateral is held by this contract in the
     * token contract's records.
     * @param tokenCollateralAddress The address of the collateral token (e.g. WETH or WBTC).
     * @param amountCollateral The amount of collateral to deposit. Should be greater than 0.
     *
     */
    function depositCollateral(address tokenCollateralAddress, uint256 amountCollateral)
        public
        nonReentrant
        moreThanZero(amountCollateral)
        isAllowedCollateralToken(tokenCollateralAddress)
    {
        // Increase the caller's deposited collateral balance for that particular token
        s_userCollateralByToken[msg.sender][tokenCollateralAddress] += amountCollateral;
        emit CollateralDeposited(msg.sender, tokenCollateralAddress, amountCollateral);
        bool success = IERC20(tokenCollateralAddress).transferFrom(msg.sender, address(this), amountCollateral);
        if (!success) revert DSCEngine__TransferFailed();
    }

    /**
     * @notice Redeems (withdraws) collateral only, without burning any DSC.
     * @dev Reduces the caller's deposited balance and transfers the collateral
     * back to them. Reverts if the withdrawal would make the caller's health
     * factor < 1.
     * @param tokenCollateralAddress The address of the collateral token (e.g. WETH or WBTC).
     * @param amountCollateral The amount of collateral to withdraw.
     */
    function redeemCollateral(address tokenCollateralAddress, uint256 amountCollateral) public {}

    /**
     * @notice Mints DSC only, against collateral the caller has already deposited.
     * Must have more collatral value than minimum threshold 2x times more collateral than DSC,
     * we will keep track of how much DSC has anyone minted so far.
     * @dev Reverts if the minted amount would make the caller's health factor < 1,
     * i.e. their collateral value must stay at or above the required threshold
     * (for example 150% of the DSC minted).
     * @param amountDscToMint The amount of DSC stablecoin to mint to the caller.
     */
    function mintDsc(uint256 amountDscToMint) public nonReentrant moreThanZero(amountDscToMint) {
        s_userDscMinted[msg.sender] += amountDscToMint;
        // if they minted too much($150DSC for 100$ETH)
        // 1. Get the values based on price feeds
        _revertIfHealthFactorIsBelowThreshold(msg.sender);
        bool success = i_dscToken.mint(msg.sender, amountDscToMint);
        if (!success) revert DSCEngine__MintFailed();
    }

    /**
     * @notice Burns DSC only, reducing the caller's DSC debt.
     * @dev Unconditional helper (used internally by `redeemCollateralForDsc` and
     * `liquidate`): pulls `amountDscToBurn` DSC from the caller, burns it, and
     * reduces their minted DSC balance. The caller must have approved this
     * contract to spend the DSC.
     * @param amountDscToBurn The amount of DSC to burn from the caller.
     */
    function burnDsc(uint256 amountDscToBurn) public {}

    /**
     * @notice Converts an amount of a collateral token into its current USD value.
     * @dev How it works, step by step:
     *      1. Look up the Chainlink price feed for `token` in
     *         `s_collateralTokenToPriceFeedAddress` and cast the stored address to
     *         `AggregatorV3Interface` (the same idea as casting to `IERC20` earlier:
     *         the interface only describes the ABI, the feed contract at that address
     *         executes `latestRoundData()`).
     *      2. `latestRoundData()` returns
     *         `(roundId, answer, startedAt, updatedAt, answeredInRound)`. We only need
     *         `answer` (named `price` here), so the other values are discarded with commas.
     *         The answer is scaled by the FEED's own decimals (stored at construction in
     *         `s_priceFeedDecimals`). For the common 8-decimal Chainlink USD feeds, a price
     *         of $2,543.21 comes back as `2543.21e8 = 254_321_000_000`, i.e. `2543.21000000`.
     *      3. The price is signed (`int256`), so we first revert with
     *         `DSCEngine__PriceFeedNegative` if it is zero or negative — such a price would
     *         be meaningless for valuing collateral (and casting a negative value to
     *         `uint256` would produce a huge number).
     *      4. Decimal-aware scaling — the three quantities can each have DIFFERENT decimals:
     *           - `price` .............. `feedDecimals` decimals (from Chainlink; read from the
     *             feed in the constructor and stored in `s_priceFeedDecimals`)
     *           - `collateralAmount` ... `tokenDecimals` decimals (the token's smallest unit:
     *             wei for WETH, satoshi for WBTC; read from the token in the constructor via
     *             `IERC20Metadata(token).decimals()` — note the core `IERC20` interface does
     *             not declare `decimals()` — and stored in `s_tokenDecimals`)
     *           - return value ......... `USD_DECIMALS` (18) decimals (USD, matching DSC's 18
     *             decimals, so it can be compared directly with minted DSC: $1 == 1e18)
     *         General formula (each scaled integer is `real_value × 10^decimals`, so plain
     *         multiplication ADDS the scales — `10^tokenDecimals × 10^feedDecimals` — while
     *         the result must be scaled by `10^USD_DECIMALS` only):
     *           value18 = collateralAmount × price × 10^(USD_DECIMALS − tokenDecimals − feedDecimals)
     *         Let `combinedDecimals = tokenDecimals + feedDecimals`:
     *           - combined > 18 → divide by `10^(combined − 18)`. E.g. WETH (18) + ETH/USD feed (8)
     *             = 26, so divide by 10^8 — this is exactly the old fixed formula's net effect
     *             (`× 1e10` to lift the price to 18 decimals, then `÷ 1e18` to cancel the amount's
     *             18; combined: `/ 1e8`), now derived per token instead of hardcoded.
     *           - combined < 18 → multiply by `10^(18 − combined)`. E.g. WBTC (8) + BTC/USD feed (8)
     *             = 16, so multiply by 10^2 = 100. Without this, WBTC was undervalued by 1e10.
     *           - combined = 18 → no adjustment (factor/denominator is 10^0 = 1).
     *         The multiply/divide is done with `Math.mulDiv`, which computes the full 512-bit
     *         intermediate product before dividing — so it reverts only if the FINAL result
     *         exceeds `uint256`, unlike plain `*`/`/` where a huge intermediate can overflow
     *         (and revert) even when the final value would have fit. The final division (when
     *         combined > 18) truncates toward zero, discarding < 1 unit of 1e18-scaled USD —
     *         negligible, and conservative (collateral is never rounded UP).
     *
     *         IMPORTANT — why adjust by combined decimals at all, if DSC has 18 decimals?
     *         Because the DSC 18 is the scale the RESULT must keep, not a factor to remove.
     *         The adjustment purely reconciles the INPUT scales (token + feed) down/up to the
     *         single output scale of 18. E.g. for WETH the inputs are jointly scaled by 10^26,
     *         so we divide by 10^8 to leave exactly 10^18 — the DSC scale — on the USD result:
     *           (1000e8 × 2e18) / 1e8 = 2000e18  →  $2,000 with 18 decimals ✓
     *         Without that adjustment the result would still carry the inputs' combined scale
     *         and every health-factor/mint check against `s_userDscMinted` would be off by
     *         that factor.
     *
     *         Worked examples:
     *           WETH (tokenDecimals 18, feedDecimals 8, combined 26 → divide by 1e8):
     *             - `price`            = 1000e8  = 100_000_000_000   ($1000.00000000)
     *             - `collateralAmount` = 2e18                        (2 ETH in wei)
     *             - value              = mulDiv(1000e8, 2e18, 1e8) = 2000e18  →  $2,000 ✓
     *           WBTC (tokenDecimals 8, feedDecimals 8, combined 16 → multiply by 10^(18−16) = 100):
     *             - `price`            = 60000e8 = 6_000_000_000_000  ($60000.00000000)
     *             - `collateralAmount` = 1e8                          (1 BTC in satoshi)
     *             - value              = (60000e8 × 1e8) × 100 = 60000e18  →  $60,000 ✓
     *
     * @dev Decimals handling: token and feed decimals are NOT hardcoded here. The constructor
     *      reads each token's decimals via `IERC20Metadata(token).decimals()` and each feed's
     *      via `AggregatorV3Interface(feed).decimals()` ONCE, rejects values above
     *      `MAX_SUPPORTED_DECIMALS` (18) with `DSCEngine__UnsupportedDecimals`, and stores them
     *      in `s_tokenDecimals` / `s_priceFeedDecimals`. This assumes token/feed decimals are
     *      immutable (true for standard ERC20s and Chainlink feeds) and bounds the `10 ** n`
     *      exponents used below. It is what makes 8-decimal WBTC (and 6-decimal USDC-like
     *      tokens) value correctly instead of being off by a power of 10.
     * @dev This function is a `view` helper: it reads the live Chainlink price but changes no
     *      state, and — thanks to the constructor-stored decimals — makes no `decimals()` calls.
     *      It is used per-token by `getAccountCollateralValueInUsd` to total up a user's
     *      collateral value, which in turn feeds the health factor.
     * @param token The collateral token address (e.g. WETH or WBTC). Must be an allowed
     *        collateral token configured in the constructor (enforced by the
     *        `isAllowedCollateralToken` modifier).
     * @param collateralAmount The amount of the token in its smallest unit, whatever that
     *        token's decimals are (e.g. for WETH: 2 ETH is `2e18`, 1 wei is `1`; for WBTC:
     *        1 BTC is `1e8`, 1 satoshi is `1`).
     * @return The USD value of `collateralAmount` tokens, scaled by 1e18 to match DSC
     *         (e.g. $2,000 is returned as `2000e18`).
     */
    function getRealTimeUsdValueOfCollateral(address token, uint256 collateralAmount)
        public
        view
        isAllowedCollateralToken(token)
        returns (uint256)
    {
        // Step 1: resolve this token's Chainlink feed address from the mapping set in
        // the constructor, then cast it to the AggregatorV3Interface so we can call
        // `latestRoundData()` on it. The cast creates no new contract — it only tells
        // the compiler the ABI of the contract already living at that address.
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_collateralTokenToPriceFeedAddress[token]);

        // Step 2: fetch the latest round data and keep only `answer` as `price`.
        // The empty slots (commas) discard roundId, startedAt, updatedAt, answeredInRound.
        // `price` is an int256 scaled by the FEED's decimals (stored in s_priceFeedDecimals,
        // read in the constructor) — with a common 8-decimal feed, $2,543.21 arrives as
        // 254_321_000_000 (2543.21000000).
        (, int256 price,,,) = priceFeed.latestRoundData();

        // Step 3: a zero or negative answer can never be a valid USD price, so reject it
        // before casting to uint256 (which would turn -1 into a gigantic number). After this
        // check the cast is safe: every remaining int256 value fits in uint256.
        if (price <= 0) {
            revert DSCEngine__PriceFeedNegative();
        }

        // Step 4: convert `collateralAmount` (scaled by tokenDecimals) at `price`
        // (scaled by feedDecimals) into USD scaled by USD_DECIMALS (18, DSC's scale):
        //   value = collateralAmount × price × 10^(18 − tokenDecimals − feedDecimals)
        // The decimals come from storage (read once in the constructor), so this function
        // makes no decimals() calls. combinedDecimals is the inputs' joint scale.
        uint256 priceInUsd = uint256(price);
        uint256 tokenDecimals = s_tokenDecimals[token];
        uint256 feedDecimals = s_priceFeedDecimals[token];
        uint256 combinedDecimals = tokenDecimals + feedDecimals;

        // Inputs are jointly scaled by LESS than 18 decimals, so scale UP by the difference.
        // E.g. WBTC: tokenDecimals 8 + feedDecimals 8 = 16 → multiply by 10^(18−16) = 100.
        // Math.mulDiv computes x × y with a 512-bit intermediate before dividing, so these
        // multiplications cannot overflow the way plain `*` could — the result reverts only
        // if the true final value itself exceeds uint256.
        if (combinedDecimals <= USD_DECIMALS) {
            uint256 scalingFactor = 10 ** (USD_DECIMALS - combinedDecimals);
            return Math.mulDiv(Math.mulDiv(priceInUsd, collateralAmount, 1), scalingFactor, 1);
        }

        // Inputs are jointly scaled by MORE than 18 decimals, so scale DOWN by the difference.
        // E.g. WETH: tokenDecimals 18 + feedDecimals 8 = 26 → divide by 10^(26−18) = 1e8,
        // leaving the result at exactly 18 decimals: mulDiv(1000e8, 2e18, 1e8) = 2000e18.
        // The division truncates toward zero (< 1 unit of 1e18-scaled USD lost) — negligible
        // and conservative, since collateral is never valued upward by rounding.
        uint256 denominator = 10 ** (combinedDecimals - USD_DECIMALS);
        return Math.mulDiv(priceInUsd, collateralAmount, denominator);
    }

    ///////////////////////////////////////////////////
    // Internal Functions
    ///////////////////////////////////////////////////

    function _revertIfHealthFactorIsBelowThreshold(address user) internal view {
        // 1. check health factor of user based on threshhol
        uint256 userHealthFactor = _healthFactor(user);
        if (userHealthFactor < MIN_HEALTH_FACTOR) {
            revert DSCEngine__HealthFactorBelowThreshold(userHealthFactor);
        }
    }

    ///////////////////////////////////////////////////
    // Private Functions
    ///////////////////////////////////////////////////

    /**
     * @notice Returns how close to liquidation a user's DSC position is.
     * @dev Maths (all USD/DSC amounts below are scaled by 1e18):
     *        collateralAdjustedForThreshold = collateralValueInUsd * LIQUIDATION_THRESHOLD
     *                                         / LIQUIDATION_PRECISION
     *        healthFactor = collateralAdjustedForThreshold * PRECISION / totalDscMinted
     *      With LIQUIDATION_THRESHOLD = 50 and LIQUIDATION_PRECISION = 100, only 50% of the
     *      collateral value counts. So `healthFactor >= PRECISION` (1e18, i.e. 1.0) is exactly
     *      equivalent to `collateralValueInUsd >= 2 * totalDscMinted`: the position must be at
     *      least 200% collateralized. Below 1.0 the position can be liquidated.
     *
     *      Overflow/underflow: both steps use `Math.mulDiv`, which computes the full 512-bit
     *      intermediate product before dividing, so they revert only if the FINAL result exceeds
     *      `uint256` — unlike plain `*` followed by `/`, where a large intermediate can overflow
     *      (and revert) even though the final quotient would have fit. There is no subtraction
     *      anywhere in this function, so underflow is impossible. Division truncates toward
     *      zero, which is conservative (collateral is never rounded up); the healthy/unhealthy
     *      boundary is unaffected, since `floor(collateral / 2) >= debt` holds exactly when
     *      `collateral >= 2 * debt`.
     *
     *      Examples (collateral value vs. DSC minted, both in whole dollars):
     *        1) Boundary, healthy: collateral $2,000, debt $1,000 (exactly 200%).
     *           adjusted = 2000e18 * 50 / 100 = 1000e18
     *           healthFactor = 1000e18 * 1e18 / 1000e18 = 1e18 = 1.0 → healthy, minting allowed.
     *        2) Price drop to 150%, liquidatable: collateral $1,500, debt $1,000.
     *           adjusted = 1500e18 * 50 / 100 = 750e18
     *           healthFactor = 750e18 * 1e18 / 1000e18 = 0.75e18 = 0.75 < 1 → liquidatable,
     *           even though collateral is still 150% of the debt (below the 200% requirement).
     *        3) Comfortably healthy: collateral $3,000, debt $1,000 (300%).
     *           adjusted = 3000e18 * 50 / 100 = 1500e18
     *           healthFactor = 1500e18 * 1e18 / 1000e18 = 1.5e18 = 1.5 → healthy.
     *
     *      A user who has minted 0 DSC has no debt to liquidate, so their health factor is
     *      `type(uint256).max` (effectively infinite) — this also avoids a division by zero.
     * @param user The address to check the health factor for.
     * @return healthFactor The user's health factor scaled by 1e18 (1e18 == 1.0), or
     *         `type(uint256).max` if `totalDscMinted == 0`.
     */
    function _healthFactor(address user) private view returns (uint256) {
        // Step 1: fetch the user's total DSC debt and total collateral value (both 1e18-scaled USD).
        (uint256 totalDscMinted, uint256 collateralValueInUsd) = _getAccountInformation(user);

        // Step 2: no debt → nothing to liquidate. Return "infinite" health instead of
        // dividing by zero in Step 4 (Solidity would panic-revert on `x / 0`).
        if (totalDscMinted == 0) {
            return type(uint256).max;
        }

        // Step 3: adjust the collateral value by the liquidation threshold — only
        // LIQUIDATION_THRESHOLD / LIQUIDATION_PRECISION (50/100 = 50%) of it counts.
        // Math.mulDiv keeps the intermediate product in 512 bits, avoiding overflow.
        uint256 collateralAdjustedForThreshold =
            Math.mulDiv(collateralValueInUsd, LIQUIDATION_THRESHOLD, LIQUIDATION_PRECISION);

        // Step 4: scale by PRECISION (1e18) so the result is a fixed-point ratio:
        // healthFactor >= 1e18 (1.0) means collateral >= 2 * debt (at least 200% collateralized).
        return Math.mulDiv(collateralAdjustedForThreshold, PRECISION, totalDscMinted);
    }

    /*
    *
    */
    function _getAccountInformation(address user)
        private
        view
        returns (uint256 totalDscMinted, uint256 collateralValueInUsd)
    {
        totalDscMinted = s_userDscMinted[user];
        collateralValueInUsd = getAccountCollateralValueInUsd(user);
    }

    ///////////////////////////////////////////////////
    // View Functions
    ///////////////////////////////////////////////////

    /**
     * @notice Returns how healthy a user's DSC position is.
     * @dev Delegates to `_healthFactor`. Health factor >= 1 is healthy (at least 200%
     * collateralized with the current 50/100 liquidation threshold); < 1 means the position
     * can be liquidated. Users with zero minted DSC have an infinite health factor
     * (effectively `type(uint256).max`).
     * @param user The address to check the health factor for.
     * @return healthFactor The user's health factor (scaled by 1e18, e.g. 1e18 == 1.0).
     */
    function getHealthFactor(address user) public view returns (uint256) {
        return _healthFactor(user);
    }

    function getAccountCollateralValueInUsd(address user) public view returns (uint256 totalCollateralValueInUsd) {
        // 1. loop through each collateral token,
        // get the amount , like 10 eth , 20btc
        // get the total actual value deposited in USD via chainlink Price feeds
        for (uint256 i = 0; i < s_collateralTokens.length; i++) {
            address token = s_collateralTokens[i];
            uint256 amount = s_userCollateralByToken[user][token];
            totalCollateralValueInUsd += getRealTimeUsdValueOfCollateral(token, amount);
        }
        return totalCollateralValueInUsd;
    }
}
