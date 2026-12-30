# EVM Lottery

A lottery on an EVM chain. Players pick from 30 tickets and pay in the native coin. When a round sells out, the contract swaps the pot for a prize token and [Chainlink VRF](https://docs.chain.link/vrf) picks three different tickets.

![Ticket board with the free and sold tickets, and the total to pay](screenshot-1.PNG)

![Winners of a round, with their tickets and addresses](screenshot-2.PNG)

> [!WARNING]
> A learning project. The contract has tests but no audit, and this version is not deployed. Don't use it with real money.

## How a round works

1. `buyTickets` assigns the tickets. The payment must match the price of the round.
2. `cancelTickets` gives them back with a refund, until the round sells out. It works while the contract is paused.
3. The last ticket triggers the swap and the request for a random number. Sales stop until it arrives.
4. The winners get 50%, 30% and 15% of the pot. The remaining 5% goes to the next round.

If the token rejects a transfer, the draw goes on and that winner can `claim` the prize later. If VRF doesn't answer in a day, anyone can call `retryDraw`.

## What changed from the first version

The 2023 contract picked the winners from `block.timestamp`, which whoever buys the last ticket or builds the block can influence. It also kept the money of cancelled tickets, and the owner could withdraw the pot.

## Known limits

- The swap has no minimum output, so it can be front-run.
- The owner can change the VRF coordinator, so players still have to trust the owner.

## Structure

- `contracts`: the Solidity contract and its tests (Hardhat 3, viem).
- `frontend`: the site (React, wagmi, Chakra UI).
- `telegram-bot`: a bot that announces purchases and winners.

## Run it

The contract tests need Node 22 or later:

```sh
cd contracts
npm install
npm test
```

For the site, copy `frontend/.env.example` to `frontend/.env`, set the address of your contract, and then:

```sh
cd frontend
npm install
npm run dev
```

After changing the contract, run `npm run build` and `npm run export-abi` in `contracts` to update the site and the bot.

## License

[MIT](LICENSE)
