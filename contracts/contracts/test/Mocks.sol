// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {VRFCoordinatorV2_5Mock} from "@chainlink/contracts/src/v0.8/vrf/mocks/VRFCoordinatorV2_5Mock.sol";

/// @dev Can refuse transfers to one address, like tokens with a blocklist.
contract TokenMock is ERC20("Prize", "PRZ") {
  address public blocked;

  function mint(address to, uint256 amount) external {
    _mint(to, amount);
  }

  function setBlocked(address account) external {
    blocked = account;
  }

  function _update(address from, address to, uint256 value) internal override {
    require(to != blocked || to == address(0), "blocked");
    super._update(from, to, value);
  }
}

/// @dev Gives 1000 tokens for each coin.
contract RouterMock {
  address public constant WETH = address(1);

  function swapExactETHForTokensSupportingFeeOnTransferTokens(
    uint256,
    address[] calldata path,
    address to,
    uint256
  ) external payable {
    TokenMock(path[1]).mint(to, msg.value * 1000);
  }
}

/// @dev Hardhat only builds artifacts for the contracts of this project.
contract CoordinatorMock is VRFCoordinatorV2_5Mock {
  constructor(
    uint96 baseFee,
    uint96 gasPrice,
    int256 weiPerUnitLink
  ) VRFCoordinatorV2_5Mock(baseFee, gasPrice, weiPerUnitLink) {}
}
