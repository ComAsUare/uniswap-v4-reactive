# Voiceover script — uniswap-v4-arbitrage (hackathon intro video)

~370 words, 5 slides. Voice: Samantha (en_US) — swap for ElevenLabs in the final cut.

---

## Slide 1 — Title / What it does

In a perfect market, the same token trades at the same price everywhere. In reality, prices drift apart across chains — and that gap is money left on the table. uniswap-v4-arbitrage closes that gap automatically, running a single reactive contract on the Reactive Network that watches two chains at once: Ethereum Sepolia, an L1, and Unichain Sepolia, an L2.

## Slide 2 — Flowchart / How it works

It listens to Uniswap V4 Swap events on both chains. The moment the price spread crosses a threshold, the contract fires two callbacks — it buys on the cheaper chain and sells on the more expensive one, executing real V4 swaps through a callback proxy. Then it mirrors both legs' order state and inventory back on-chain, closing the loop. Signal, decision, execution, and settlement — all as reactive on-chain logic.

## Slide 3 — Technical highlights

Three things make it robust. First, threshold calculation: an off-chain script reads live gas prices, Reactive-network fees, callback-proxy pricing, and bridge and risk costs, and converts them into a minimum spread in basis points. On-chain, the contract keeps only the square-root price and computes the spread in constant time, so a trade fires only when it truly covers its costs. Second, idempotency: cross-chain delivery is at-least-once, so we defend in three layers — a source-event hash that drops replayed logs, a cooldown that blocks re-triggering before the receipt returns, and a replay guard in the callback that marks an order executed before the swap runs. Third, single-leg recovery: the two legs aren't atomic, so if one leg reverts, we record a partial state, then a lazy timeout retries the failed leg, and if needed reverses the successful leg to restore balance.

## Slide 4 — Test results

The result: thirty-eight tests cover the unit logic and fork scenarios, and a live measurement ran the full loop end to end. On the L2, the callback leg completed in about two seconds — versus thirteen seconds on the L1, an eleven-second gap.

## Slide 5 — Summary

uniswap-v4-arbitrage is a complete, working cross-chain arbitrage system — signal, decision, execution, and recovery — all on-chain. Thank you.
