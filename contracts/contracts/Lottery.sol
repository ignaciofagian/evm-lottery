// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {VRFConsumerBaseV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/VRFConsumerBaseV2Plus.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";

interface IRouter {
  function WETH() external view returns (address);

  function swapExactETHForTokensSupportingFeeOnTransferTokens(
    uint256 amountOutMin,
    address[] calldata path,
    address to,
    uint256 deadline
  ) external payable;
}

/// @notice Rounds of 30 tickets paid in the native coin. When a round sells out, the pot is
/// swapped for the prize token and Chainlink VRF picks three different tickets.
contract Lottery is VRFConsumerBaseV2Plus, Pausable, ReentrancyGuard {
  using SafeERC20 for IERC20;

  uint256 public constant numOfTickets = 30;
  uint256 public constant WINNERS = 3;
  uint256 public constant DRAW_TIMEOUT = 1 days;

  struct Round {
    uint256 createdAt;
    uint256 endedAt;
    uint256 ticketsSold;
    uint256 ticketPrice;
    uint256[] winnersTickets;
    address[] winners;
    address[] tickets;
  }

  uint256 public lotteryId;
  /// @notice Price for the next round. A round keeps the price it started with.
  uint256 public ticketPrice = 0.0025 ether;
  /// @notice Share of the pot for each winner, in percent. The rest stays for the next round.
  uint256[] public prizes = [50, 30, 15];
  uint256[] public lastBuyTickets;

  IERC20 public immutable token;
  IRouter public immutable router;

  uint256 public immutable subscriptionId;
  bytes32 public immutable keyHash;

  /// @notice Pending VRF request, or 0 when tickets are on sale.
  uint256 public drawRequestId;
  uint256 public drawRequestedAt;

  /// @notice Prizes whose transfer failed, waiting to be claimed.
  mapping(address => uint256) public unclaimed;
  uint256 public totalUnclaimed;

  mapping(uint256 => Round) private rounds;

  event TicketsBought(uint256 indexed id, address indexed player, uint256[] tickets);
  event TicketsCancelled(uint256 indexed id, address indexed player, uint256[] tickets);
  event DrawRequested(uint256 indexed id, uint256 requestId);
  event WinnersPicked(uint256 indexed id, address[] winners, uint256[] tickets);

  error NoTickets();
  error WrongAmount(uint256 expected);
  error TicketTaken(uint256 ticket);
  error NotYourTicket(uint256 ticket);
  error DrawInProgress();
  error DrawNotLate();
  error InvalidPrizes();
  error InvalidPrice();
  error RefundFailed();
  error NothingToClaim();
  error PrizeToken();

  constructor(
    IERC20 prizeToken,
    IRouter swapRouter,
    address vrfCoordinator,
    uint256 vrfSubscriptionId,
    bytes32 vrfKeyHash
  ) VRFConsumerBaseV2Plus(vrfCoordinator) {
    token = prizeToken;
    router = swapRouter;
    subscriptionId = vrfSubscriptionId;
    keyHash = vrfKeyHash;
    _startRound();
  }

  // --- Players ---

  function buyTickets(uint256[] calldata tickets) external payable whenNotPaused nonReentrant {
    if (drawRequestId != 0) revert DrawInProgress();
    if (tickets.length == 0) revert NoTickets();

    Round storage round = rounds[lotteryId];
    uint256 cost = round.ticketPrice * tickets.length;
    if (msg.value != cost) revert WrongAmount(cost);

    for (uint256 i = 0; i < tickets.length; i++) {
      if (round.tickets[tickets[i]] != address(0)) revert TicketTaken(tickets[i]);
      round.tickets[tickets[i]] = msg.sender;
    }
    round.ticketsSold += tickets.length;
    lastBuyTickets = tickets;
    emit TicketsBought(lotteryId, msg.sender, tickets);

    if (round.ticketsSold == numOfTickets) {
      _swap(numOfTickets * round.ticketPrice);
      _requestDraw();
    }
  }

  /// @notice Gives the tickets back and refunds them. It also works while paused.
  function cancelTickets(uint256[] calldata tickets) external nonReentrant {
    if (drawRequestId != 0) revert DrawInProgress();
    if (tickets.length == 0) revert NoTickets();

    Round storage round = rounds[lotteryId];
    for (uint256 i = 0; i < tickets.length; i++) {
      if (round.tickets[tickets[i]] != msg.sender) revert NotYourTicket(tickets[i]);
      round.tickets[tickets[i]] = address(0);
    }
    round.ticketsSold -= tickets.length;
    emit TicketsCancelled(lotteryId, msg.sender, tickets);

    (bool sent, ) = msg.sender.call{value: round.ticketPrice * tickets.length}("");
    if (!sent) revert RefundFailed();
  }

  function claim() external nonReentrant {
    uint256 amount = unclaimed[msg.sender];
    if (amount == 0) revert NothingToClaim();
    unclaimed[msg.sender] = 0;
    totalUnclaimed -= amount;
    token.safeTransfer(msg.sender, amount);
  }

  /// @notice Asks for a new random number if VRF has not answered in a day.
  function retryDraw() external {
    if (drawRequestId == 0 || block.timestamp < drawRequestedAt + DRAW_TIMEOUT) revert DrawNotLate();
    _requestDraw();
  }

  // --- Draw ---

  function _requestDraw() private {
    drawRequestedAt = block.timestamp;
    drawRequestId = s_vrfCoordinator.requestRandomWords(
      VRFV2PlusClient.RandomWordsRequest({
        keyHash: keyHash,
        subId: subscriptionId,
        requestConfirmations: 3,
        callbackGasLimit: 2_000_000,
        numWords: 1,
        extraArgs: VRFV2PlusClient._argsToBytes(VRFV2PlusClient.ExtraArgsV1({nativePayment: false}))
      })
    );
    emit DrawRequested(lotteryId, drawRequestId);
  }

  function fulfillRandomWords(uint256 requestId, uint256[] calldata words) internal override nonReentrant {
    // An answer to a request replaced by retryDraw
    if (requestId != drawRequestId) return;
    drawRequestId = 0;

    Round storage round = rounds[lotteryId];
    round.endedAt = block.timestamp;
    uint256 pot = token.balanceOf(address(this)) - totalUnclaimed;

    // Partial Fisher-Yates shuffle: three different tickets, each with the same chance
    uint256[] memory deck = new uint256[](numOfTickets);
    for (uint256 i = 0; i < numOfTickets; i++) deck[i] = i;

    for (uint256 i = 0; i < WINNERS; i++) {
      uint256 j = i + (uint256(keccak256(abi.encode(words[0], i))) % (numOfTickets - i));
      (deck[i], deck[j]) = (deck[j], deck[i]);

      address winner = round.tickets[deck[i]];
      round.winners.push(winner);
      round.winnersTickets.push(deck[i]);
      _pay(winner, (pot * prizes[i]) / 100);
    }

    emit WinnersPicked(lotteryId, round.winners, round.winnersTickets);
    _startRound();
  }

  /// @dev A failed transfer must not block the draw, so the prize is kept for the winner.
  function _pay(address winner, uint256 amount) private {
    if (amount == 0 || token.trySafeTransfer(winner, amount)) return;
    unclaimed[winner] += amount;
    totalUnclaimed += amount;
  }

  function _startRound() private {
    lotteryId++;
    Round storage round = rounds[lotteryId];
    round.createdAt = block.timestamp;
    round.ticketPrice = ticketPrice;
    round.tickets = new address[](numOfTickets);
    delete lastBuyTickets;
  }

  /// @dev No minimum output, so the swap can be front-run. See the readme.
  function _swap(uint256 amount) private {
    address[] memory path = new address[](2);
    path[0] = router.WETH();
    path[1] = address(token);
    router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: amount}(0, path, address(this), block.timestamp);
  }

  // --- Views ---

  function getLottery(
    uint256 _id
  )
    public
    view
    returns (
      uint256 id,
      uint256 createdAt,
      uint256 endedAt,
      address[] memory tickets,
      address[] memory winners,
      uint256[] memory ticketsWinners
    )
  {
    Round storage round = rounds[_id];
    return (_id, round.createdAt, round.endedAt, round.tickets, round.winners, round.winnersTickets);
  }

  function getActiveLottery()
    external
    view
    returns (
      uint256 id,
      uint256 startedAt,
      uint256 endedAt,
      address[] memory tickets,
      address[] memory winners,
      uint256[] memory ticketsWinners
    )
  {
    return getLottery(lotteryId);
  }

  function getLastBuyTickets() external view returns (uint256[] memory lastTickets) {
    return lastBuyTickets;
  }

  // --- Owner ---

  function setPrizes(uint256[] calldata newPrizes) external onlyOwner {
    if (drawRequestId != 0) revert DrawInProgress();
    if (newPrizes.length != WINNERS || newPrizes[0] + newPrizes[1] + newPrizes[2] > 100) revert InvalidPrizes();
    prizes = newPrizes;
  }

  /// @notice Applies from the next round.
  function setTicketPrice(uint256 newPrice) external onlyOwner {
    if (newPrice == 0) revert InvalidPrice();
    ticketPrice = newPrice;
  }

  /// @notice Recovers tokens sent by mistake. The prize token can't be withdrawn.
  function rescueToken(IERC20 other, address to, uint256 amount) external onlyOwner {
    if (other == token) revert PrizeToken();
    other.safeTransfer(to, amount);
  }

  function pause() external onlyOwner {
    _pause();
  }

  function unpause() external onlyOwner {
    _unpause();
  }
}
