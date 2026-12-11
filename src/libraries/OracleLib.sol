// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

/*
 * @title OracleLib
 * @author Nitin Aggarwal
 * @notice This library is used to check the Chainlink Oracle for stale data.
 * If a price is stale, functions will revert, and render the DSCEngine unusable - this is by design.
 * We want the DSCEngine to freeze if prices become stale.
 *
 * So if the Chainlink network explodes and you have a lot of money locked in the protocol... too bad.
*/
library OracleLib {
    error OracleLib__StalePriceFeed();
    /*
    ⚠️ Learning note: real Chainlink heartbeats differ per feed (ETH/USD ~1h, BTC/USD up to ~24h). A single 3h constant is a simplification — in production you'd store a per-feed timeout. For this project it's fine and documented.
    */
    uint256 private constant TIMEOUT = 3 hours;

    function staleCheckLatestRoundData(AggregatorV3Interface priceFeed)
        public
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        (roundId, answer, startedAt, updatedAt, answeredInRound) = priceFeed.latestRoundData();

        //uint256 secondsSinceLastFeedRefresh = block.timestamp - updatedAt; // current timestamp - last feed update
        /*
            Stale/invalid price checks — revert if ANY condition is true:
            1. answeredInRound < roundId : the current round was never fully answered by the oracle nodes,
                                           so the price may be incomplete or from an older round.
            2. updatedAt == 0            : the feed has never published a price (dead/uninitialized feed).
            3. block.timestamp < updatedAt : the update claims to be from the future -> broken feed/clock.
                                           (Also guards the subtraction in #4 from underflow-panicking.)
            4. age > TIMEOUT             : the last update is too old to trust (market may have moved).
                                           Checked last, after #3, so the subtraction above can never underflow.
        */
        if (
            answeredInRound < roundId || updatedAt == 0 || block.timestamp < updatedAt
                || block.timestamp - updatedAt > TIMEOUT
        ) {
            revert OracleLib__StalePriceFeed();
        }

        // if (secondsSinceLastFeedRefresh > TIMEOUT) {
        //     revert OracleLib__StalePrice();
        // }
        return (roundId, answer, startedAt, updatedAt, answeredInRound);
    }
}
