# Gas: the M1 build against ticket 08's devnet table

Measured 2026-11-27 by `test/gas/Gas.t.sol` (`forge test --match-path 'test/gas/*' -vv`).

- **How the LAX figures are made:** the mock gateway charges each call exactly ticket 08's measured "gateway part", counted from its entry. A LAX figure here is therefore the house's own work on the EVM, plus 08's measured cost of the native LAX call. The devnet run (M3) replaces these with real receipts.
- **The LITHO figures** need no gateway, so they are what the EVM will charge.
- **Receipt-style:** 21,000 + calldata + execution, less the capped refund.
- **The first settle of a UTC day** pays about 17k more, because it opens that day's loss-cap slot. In the tables, "settle 1 losing bet" is such a first settle.

## LAX house

| Step | Gas | Ticket 08 (devnet) |
|---|---|---|
| bet, a player's first | 355,984 | probe: 251,768 (first bet) |
| bet, later | 338,774 | probe: 234,668; SPEC 3.7 expected about 0.25M |
| bet, Plinko × 20 rounds | 351,592 | — |
| settle, 1 losing bet (no push) | 281,293 | drand verify alone: 157,696–159,731 |
| settle, 1 win, existing holder | 459,890 | SPEC 3.7 expected about 0.4M |
| settle, 1 win, a recipient that never held LAX | 582,250 | that push alone: 332,029 |
| settle, Plinko × 20 rounds, a win | 515,549 | — |
| settle, Slots 3 lines × 7 rounds, a win | 557,880 | — |
| settle, a batch of 5 wins (one verification) | 1,414,125 | — |
| settle, 1 win, payout refused → claimable | 460,129 | failed payout: 200,847–236,460 |
| claim | 252,809 | 213,486 |
| refund | 261,570 | — |
| sync | 223,511 | balance read: 189,896 |

## LITHO house

| Step | Gas |
|---|---|
| bet, a player's first | 143,227 |
| bet, later | 126,017 |
| bet, Plinko × 20 rounds | 138,834 |
| settle, 1 losing bet (no push) | 281,293 |
| settle, 1 win | 273,141 |
| settle, Plinko × 20 rounds, a win | 328,797 |
| settle, Slots 3 lines × 7 rounds, a win | 371,130 |
| settle, a batch of 5 wins | 482,746 |
| settle, 1 win, payout refused → claimable | 301,396 |
| claim | 66,025 |
| refund | 74,811 |
| sync | 48,804 |

## Promo (LAX)

| Step | Gas | Ticket 08 (devnet) |
|---|---|---|
| claimAndBet (grant + first free bet) | 539,054 | probe free bet through a promo: 286,668 |
| placeFreeBet | 428,771 | the same |
| refundFreeBet (the house refund + restore) | 323,698 | — |
| sync | 223,290 | balance read: 189,896 |

## Against ticket 08

**Bets cost more than 08 guessed: about 0.34M for LAX, against about 0.25M.**
- 08's probe only pulled the stake.
- The real bet also stores two new 32-byte slots and the player's list entry, builds and checks the table, and works out max stake from the bankroll. That adds about 100k above the 206k pull.
- One slot was already cut: a plain `bet` writes two slots, and only a `betFor` for someone else writes the third.
- At 8.04 gwei, a bet costs about 0.0027 LITHO.

**Settling is close to 08's estimate.**
- A winning LAX settle is about 0.46M, against about 0.4M: the 158k verification, the 190k push, and about 100k of bookkeeping (stored entries and payout, the daily net, the event).
- A losing settle is about 0.28M.
- The relayer pays about 0.0037 LITHO per winning settle, or about 0.0023 per losing one.

**Batching:**
- Each bet in a batch saves only the verification.
- Every winning push still costs its 190k–308k, and needs the 350k floor before it.
- With 20 winning LAX bets, a settle would be about 5M gas. The relayer (M2) must check that against the chain's block gas limit before it batches 20.
- **M2 found the real limit (SPEC 10.15).** Chain 9005 has no block gas limit (it reports 4,294,967,295, Ethermint's sign for none), but it allows only **7 calls to stateful precompiles per transaction**, and each LAX payout is one gateway call. An 8th winner's push fails ("max calls to precompiles (7) reached"), burns the gas it was given, and the settle reverts `PayoutGasTooLow` at any gas limit. The relayer settles the LAX house 7 bets at a time. The mock gateway has no such limit, so these tests can't show it.

## On the devnet (M2, 2026-11-27)

Real gateway, real LAX v13, from `services/devnet/scenario.mjs` (`.scratch/.../devnet/results/m2-run.json`). A receipt shows at least half the gas limit, and the limit is the estimate × 1.25.

| Step | Gas used |
|---|---|
| LAX bet (Dice) | 312,137 |
| LITHO bet (Coin Flip × 3) | 104,491 |
| `claimAndBet` | 461,966 |
| `placeFreeBet` | 387,753 |
| LAX settle, 1 losing bet | 242,430 |
| LAX settle, 7 wins | 1,824,920 |
| LAX settle, 6 wins | 1,593,115 (one push is about 186k at the gateway, 232k in all) |
| LITHO settle, 20 bets (18 wins) | 1,203,301 |

**The 350k floor holds.** `test_noGasLimitDefersAPayout` sweeps every gas limit from 380k to 1.2M against the heaviest push, to a recipient that never held LAX. Each limit either pays in full or reverts `PayoutGasTooLow`; none leaves a claimable credit. That is 08's rule 5.

**Free bets cost the relayer about 0.43M.** Most of that is the house bet (0.34M). The rest is the signature check, the value-cap check through `outcomeTable`, and the nonce and credit writes.
