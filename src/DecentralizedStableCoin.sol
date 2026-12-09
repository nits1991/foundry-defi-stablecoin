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
import {ERC20Burnable, ERC20} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/*
    * @title DecentralizedStableCoin
    * @author Nitin Aggarwal
    * Collateral : Exogenous (ETH & BTC)
    * Minting: Algorithmic
    * Relative Stability: Pegged to USD
    * This contract is governed by DSCEngine. This contract is just the ERC20 implementation of our stablecoin system.
    * @notice A decentralized stablecoin contract.
    * @dev Contract implementation and behavior have not yet been defined.
*/
contract DecentralizedStableCoin is ERC20Burnable, Ownable {
    error DecentralizedStableCoin__AmountMustBeMoreThanZero();
    error DecentralizedStableCoin__BurnAmountExceedsBalance(uint256 balance, uint256 burnAmount);
    error DecentralizedStableCoin__MintAmountMustBeMoreThanZero();
    error DecentralizedStableCoin__MintToZeroAddress();

    constructor() ERC20("DecentralizedStableCoin", "DSC") Ownable(msg.sender) {}

    /*
        * DSCEngine is the owner of this contract.
        * DSCEngine must burn DSC on behalf of the user.
        * _amount must be greater than 0.
        * user's balance must be greater than or equal to _amount.
        * Cannot burn more than the user's balance.
    */
    function burn(uint256 _amount) public override onlyOwner {
        uint256 balance = balanceOf(msg.sender);
        if (_amount <= 0) {
            revert DecentralizedStableCoin__AmountMustBeMoreThanZero();
        }
        if (balance < _amount) {
            revert DecentralizedStableCoin__BurnAmountExceedsBalance(balance, _amount);
        }
        super.burn(_amount);
    }

    function mint(address _to, uint256 _amount) external onlyOwner returns (bool) {
        if (_to == address(0)) {
            revert DecentralizedStableCoin__MintToZeroAddress();
        }
        if (_amount <= 0) {
            revert DecentralizedStableCoin__MintAmountMustBeMoreThanZero();
        }
        _mint(_to, _amount);
        return true;
    }
}
