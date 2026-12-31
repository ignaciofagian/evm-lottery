import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { network } from 'hardhat';
import { getAddress, parseEther, zeroAddress } from 'viem';

const PRICE = parseEther('0.0025');
const KEY_HASH = `0x${'11'.repeat(32)}` as const;
const DAY = 24 * 60 * 60;
const range = (from: number, to: number) => Array.from({ length: to - from }, (_, i) => BigInt(from + i));

const { viem, networkHelpers } = await network.create();
const [owner, ana, beto, caro] = await viem.getWalletClients();
const client = await viem.getPublicClient();

async function deploy() {
  const token = await viem.deployContract('TokenMock');
  const router = await viem.deployContract('RouterMock');
  const vrf = await viem.deployContract('CoordinatorMock', [parseEther('0.1'), 10n ** 9n, 4n * 10n ** 15n]);
  await vrf.write.createSubscription();
  const [subId] = await vrf.read.getActiveSubscriptionIds([0n, 1n]);
  await vrf.write.fundSubscription([subId, parseEther('100000')]);
  const lottery = await viem.deployContract('Lottery', [token.address, router.address, vrf.address, subId, KEY_HASH]);
  await vrf.write.addConsumer([subId, lottery.address]);

  const buy = (tickets: bigint[], account = ana.account) =>
    lottery.write.buyTickets([tickets], { account, value: PRICE * BigInt(tickets.length) });
  const sellOut = async () => {
    await buy(range(0, 10), ana.account);
    await buy(range(10, 20), beto.account);
    await buy(range(20, 30), caro.account);
  };
  const answer = async (word: bigint) =>
    vrf.write.fulfillRandomWordsWithOverride([await lottery.read.drawRequestId(), lottery.address, [word]]);

  return { token, vrf, lottery, buy, sellOut, answer };
}

const setup = () => networkHelpers.loadFixture(deploy);

describe('buying', () => {
  it('assigns the tickets', async () => {
    const { lottery, buy } = await setup();
    await buy([3n, 7n]);
    const [, , , tickets] = await lottery.read.getActiveLottery();
    assert.equal(tickets[3], getAddress(ana.account.address));
    assert.equal(tickets[7], getAddress(ana.account.address));
    assert.equal(tickets[0], zeroAddress);
    assert.deepEqual(await lottery.read.getLastBuyTickets(), [3n, 7n]);
  });

  it('rejects a taken or repeated ticket', async () => {
    const { lottery, buy } = await setup();
    await buy([3n]);
    await viem.assertions.revertWithCustomError(buy([3n], beto.account), lottery, 'TicketTaken');
    await viem.assertions.revertWithCustomError(buy([5n, 5n]), lottery, 'TicketTaken');
  });

  it('asks for the exact amount', async () => {
    const { lottery } = await setup();
    for (const value of [PRICE - 1n, PRICE + 1n])
      await viem.assertions.revertWithCustomError(
        lottery.write.buyTickets([[1n]], { account: ana.account, value }),
        lottery,
        'WrongAmount',
      );
  });
});

describe('cancelling', () => {
  it('refunds the price of the round, even after a price change', async () => {
    const { lottery, buy } = await setup();
    await buy([1n, 2n, 3n]);
    await lottery.write.setTicketPrice([PRICE * 10n]);
    await viem.assertions.balancesHaveChanged(
      lottery.write.cancelTickets([[1n, 2n]], { account: ana.account }),
      [
        { address: ana.account.address, amount: PRICE * 2n },
        { address: lottery.address, amount: -PRICE * 2n },
      ],
    );
  });

  it('works while paused', async () => {
    const { lottery, buy } = await setup();
    await buy([1n]);
    await lottery.write.pause();
    await lottery.write.cancelTickets([[1n]], { account: ana.account });
    assert.equal(await client.getBalance({ address: lottery.address }), 0n);
  });

  it('rejects the tickets of another player, or the same one twice', async () => {
    const { lottery, buy } = await setup();
    await buy([1n]);
    await buy([2n], beto.account);
    for (const tickets of [[2n], [1n, 1n]])
      await viem.assertions.revertWithCustomError(
        lottery.write.cancelTickets([tickets], { account: ana.account }),
        lottery,
        'NotYourTicket',
      );
  });
});

describe('draw', () => {
  it('stops the sales until the random number arrives', async () => {
    const { lottery, buy, sellOut } = await setup();
    await sellOut();
    assert.notEqual(await lottery.read.drawRequestId(), 0n);
    await viem.assertions.revertWithCustomError(buy([1n]), lottery, 'DrawInProgress');
    await viem.assertions.revertWithCustomError(
      lottery.write.cancelTickets([[1n]], { account: ana.account }),
      lottery,
      'DrawInProgress',
    );
  });

  it('pays three different tickets and starts a new round', async () => {
    const { token, lottery, sellOut, answer } = await setup();
    await sellOut();
    const pot = await token.read.balanceOf([lottery.address]);
    assert.equal(pot, PRICE * 30n * 1000n);
    await answer(12345n);

    const [, , endedAt, tickets, winners, numbers] = await lottery.read.getLottery([1n]);
    assert.notEqual(endedAt, 0n);
    assert.equal(new Set(numbers).size, 3);
    numbers.forEach((n, i) => assert.equal(winners[i], tickets[Number(n)]));
    assert.equal(await token.read.balanceOf([lottery.address]), (pot * 5n) / 100n);
    assert.equal(await lottery.read.lotteryId(), 2n);
    assert.equal(await lottery.read.drawRequestId(), 0n);
  });

  it('gives every ticket a chance', async () => {
    const { lottery, sellOut, answer } = await setup();
    const seen = new Set<bigint>();
    for (let round = 1n; round <= 60n; round++) {
      await sellOut();
      await answer(round);
      const [, , , , , numbers] = await lottery.read.getLottery([round]);
      assert.equal(new Set(numbers).size, 3);
      numbers.forEach((n) => seen.add(n));
    }
    assert.equal(seen.size, 30);
  });

  it('keeps the prize of a winner who cannot receive it', async () => {
    const { token, lottery, sellOut, answer, buy } = await setup();
    await buy(range(0, 30));
    await token.write.setBlocked([ana.account.address]);
    const pot = await token.read.balanceOf([lottery.address]);
    await answer(1n);
    const owed = (pot * 95n) / 100n;
    assert.equal(await lottery.read.unclaimed([ana.account.address]), owed);

    // The next pot leaves the unclaimed prize out
    await sellOut();
    await token.write.setBlocked([zeroAddress]);
    await lottery.write.claim({ account: ana.account });
    assert.equal(await token.read.balanceOf([ana.account.address]), owed);
    assert.equal(await token.read.balanceOf([lottery.address]), pot + (pot * 5n) / 100n);
    await viem.assertions.revertWithCustomError(
      lottery.write.claim({ account: ana.account }),
      lottery,
      'NothingToClaim',
    );
  });

  it('can be asked again after a day, and ignores the late answer', async () => {
    const { vrf, lottery, sellOut, answer } = await setup();
    await sellOut();
    const late = await lottery.read.drawRequestId();
    await viem.assertions.revertWithCustomError(lottery.write.retryDraw(), lottery, 'DrawNotLate');
    await networkHelpers.time.increase(DAY);
    await lottery.write.retryDraw();
    await vrf.write.fulfillRandomWordsWithOverride([late, lottery.address, [1n]]);
    assert.equal(await lottery.read.lotteryId(), 1n);
    await answer(2n);
    assert.equal(await lottery.read.lotteryId(), 2n);
  });

  it('only accepts numbers from the coordinator', async () => {
    const { lottery, sellOut } = await setup();
    await sellOut();
    const id = await lottery.read.drawRequestId();
    await viem.assertions.revertWithCustomError(
      lottery.write.rawFulfillRandomWords([id, [1n]], { account: ana.account }),
      lottery,
      'OnlyCoordinatorCanFulfill',
    );
  });
});

describe('owner', () => {
  it('cannot withdraw the prize token', async () => {
    const { token, lottery } = await setup();
    await viem.assertions.revertWithCustomError(
      lottery.write.rescueToken([token.address, owner.account.address, 1n]),
      lottery,
      'PrizeToken',
    );
  });

  it('sets three prizes that add up to 100 or less', async () => {
    const { lottery } = await setup();
    await lottery.write.setPrizes([[60n, 30n, 10n]]);
    for (const prizes of [[60n, 30n, 11n], [50n, 50n]])
      await viem.assertions.revertWithCustomError(lottery.write.setPrizes([prizes]), lottery, 'InvalidPrizes');
  });

  it('is the only one who can change the settings', async () => {
    const { lottery } = await setup();
    const { account } = ana;
    await viem.assertions.revertWith(lottery.write.setTicketPrice([1n], { account }), 'Only callable by owner');
    await viem.assertions.revertWith(lottery.write.pause({ account }), 'Only callable by owner');
  });
});
