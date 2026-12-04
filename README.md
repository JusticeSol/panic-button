# Panic Button

**A cross-chain panic button that sweeps your tokens to safety on every chain, about two seconds after a thief's first move.**

Built for the Reactive Omni Buildathon, *Set It and Forget It* track.

**Live app:** https://panic-button-web.vercel.app/ (testnet; connect a browser wallet on Base Sepolia or Unichain Sepolia)

**Demo video (2:48):** https://youtu.be/WkcR1Jk4PnU

[![Panic Button demo video](https://img.youtube.com/vi/WkcR1Jk4PnU/maxresdefault.jpg)](https://youtu.be/WkcR1Jk4PnU)

You approve your tokens to a Guardian contract once on each chain and choose a safe address (a hardware or cold wallet). After that, one of two things moves every protected token on Base Sepolia **and** Unichain Sepolia to your safe:

- **You press panic** on any chain. That chain is swept in the same transaction, and Reactive Network sweeps the others.
- **A tripwire fires.** A reactive contract on Reactive Network watches your wallet and decides on its own that it has been compromised.

> **Live result:** a thief holding the user's key moved 500 dUSDC on Base. The remaining dUSDC and dWETH on Base were rescued **1 second** later and everything on Unichain **2 seconds** later (block timestamps). The thief got the one transfer they made and nothing else.

---

## Why it needs Reactive Omni

A wallet drainer empties every chain it can reach as fast as it can sign. A defence only helps if it reacts faster than the attacker moves from one chain to the next. With Omni's ~1s blocks and instant finality, the decision and both rescue callbacks land within about 2 seconds of the attacker's first transaction. On 7-second blocks the drainer would usually have reached the second chain first.

## How the reactive contract decides

[`PanicReactive`](src/PanicReactive.sol) does the actual work rather than just relaying messages. It:

1. **Mirrors each user's configuration** (safe address, threshold, protected tokens, trusted addresses, pending changes) from Guardian events on every chain.
2. **Adds subscriptions while running**: when a token is protected, `react()` subscribes to that token's `Transfer` and `Approval` events for that one user. Unrelated traffic never reaches the contract, so it isn't billed for it.
3. **Decides whether the wallet is compromised.** It trips when any of these happens on a protected token:

| Tripwire | Why it signals theft |
|---|---|
| Transfer of at least *threshold* to an address that isn't the safe or trusted | The thief moving funds out |
| Approval to a spender that isn't trusted | How most wallet drainers start |
| Approval to the Guardian dropped to 0 | The thief trying to disarm the guard, which sets off a sweep on the **other** chains |
| `panic()` on any chain | Manual |

4. **Fans out** a `rescue(user)` callback to every chain where the user is registered. A 30-second cooldown (timestamp-based) stops a burst of transfers from a drainer from turning into dozens of callbacks.

## Security model

**Anything that weakens protection waits 24 hours. Anything that strengthens it takes effect immediately.** Every timer uses `block.timestamp`, never block counts, as Base Sepolia's 200ms blocks require.

| Change | Delay |
|---|---|
| New safe address, higher threshold, unprotecting a token, trusting an address, leaving | 24h |
| Lower threshold, protecting a token, removing trust, cancelling a pending change | immediate |

A thief with your key therefore cannot redirect the safe address, raise the threshold, or trust their own address before the tripwire fires.

**Limits, stated plainly:**
- The thief's **first** transaction still goes through. Panic Button saves everything they haven't reached yet, on every chain.
- Native ETH can't be swept, because it can't be approved. Wrapped tokens such as WETH can.
- A thief who revokes approvals one by one is caught by the "Guardian revoked" tripwire, which sweeps the other chains and the other tokens on the same chain.
- Each rescue has a gas budget of 1M, so each user can protect up to 10 tokens per chain.

## Architecture

```
 Base Sepolia                     Reactive Lasna (Omni)                Unichain Sepolia
┌──────────────┐  Guardian events  ┌──────────────────────┐  events   ┌──────────────┐
│  Guardian    │ ────────────────▶ │    PanicReactive     │ ◀──────── │  Guardian    │
│  (shared)    │  token Transfer/  │ mirrors config       │           │  (shared)    │
│              │  Approval of user │ decides: tripped?    │           │              │
│  rescue() ◀──┼─── callback ───── │ requestCallback × N  │ ─ callback┼──▶ rescue()  │
└──────────────┘                   └──────────────────────┘           └──────────────┘
```

| Contract | Chain | Role |
|---|---|---|
| [`Guardian`](src/Guardian.sol) | Base Sepolia, Unichain Sepolia | One shared contract per chain. Stores settings, `panic()`, and the `rescue()` callback (only the callback proxy can call it, and only on behalf of our reactive contract). Moves `min(balance, allowance)` of each protected token to the safe address. Works with any ERC-20. |
| [`PanicReactive`](src/PanicReactive.sol) | Reactive Lasna | Subscriptions, mirrored state, tripwire decisions, callback fan-out. Built on [`reactive-lib-omni`](https://github.com/Reactive-Network/reactive-lib-omni) (`SYSTEM.subscribe`, `requestCallbackV_1_0`, `onlySystem`). |
| [`MockToken`](src/MockToken.sol) | both | Demo tokens with a public mint. The protocol doesn't depend on them. |

## Deployments

| | Chain | Address |
|---|---|---|
| PanicReactive | Reactive Lasna (5318007) | [`0x103Cd22F2E6d66FD9C06dDD468Fa13DFCaD8Fe81`](https://lasna.reactscan.net/address/0x103Cd22F2E6d66FD9C06dDD468Fa13DFCaD8Fe81) |
| Guardian | Base Sepolia (84532) | [`0xb4cd003D7fc14F277c477DA648Fc982AB19af9B0`](https://sepolia.basescan.org/address/0xb4cd003D7fc14F277c477DA648Fc982AB19af9B0) |
| Guardian | Unichain Sepolia (1301) | [`0x103Cd22F2E6d66FD9C06dDD468Fa13DFCaD8Fe81`](https://sepolia.uniscan.xyz/address/0x103Cd22F2E6d66FD9C06dDD468Fa13DFCaD8Fe81) |
| dUSDC / dWETH | Base Sepolia | `0x4EbDeCe5848c5AF7E95E76f3F1F006282d9CD62A` / `0xDc7FD7F2abdA8D59115b6522b2a54D23DF7027f6` |
| dUSDC / dWETH | Unichain Sepolia | `0x94B09D4ce0eF60Ad4B7dceD0f77A65689fAC8787` / `0x2C8e8673834B9D4547E9be91723aEBD88AEbDF67` |

The Unichain Guardian has the same address as PanicReactive only because both were the deployer's first transaction on a fresh chain. They are different contracts on different chains.

## The full loop on-chain: tripwire

| Step | Chain | Tx |
|---|---|---|
| User registers (approve + register) | Base Sepolia | [`0x831ce67c…d0ed`](https://sepolia.basescan.org/tx/0x831ce67c848332e4c6fd72652be2b3852c65939fba37eb07d19317c950b7d0ed) |
| User registers | Unichain Sepolia | [`0x57710bbb…8bef4`](https://sepolia.uniscan.xyz/tx/0x57710bbb76368c6d84a83c358de2444345c36de6ac328598ecb97efb13d8bef4) |
| **Origin:** thief transfers 500 dUSDC with the stolen key | Base Sepolia | [`0x601d7001…1693`](https://sepolia.basescan.org/tx/0x601d7001b372d6ff3a6c3023fc0a31f2e2d8f7809cbe8bc4a70d6f8822571693) |
| **Reactive:** `react()` decides *LargeTransfer*, emits `Tripped`, requests 2 callbacks | Reactive Lasna | [`0x9eda064a…80b1`](https://lasna.reactscan.net/tx/0x9eda064adfba4fa0bfd6de201cfc087bdc012dec406518bc2450a7ba2e1e80b1) |
| **Callback:** `rescue()` sweeps 500 dUSDC + 1000 dWETH (+1s) | Base Sepolia | [`0xeeaf4b2c…59fd`](https://sepolia.basescan.org/tx/0xeeaf4b2c839757f097f9d408aba9fb124731648d5c655f69b3ca1d3a45e959fd) |
| **Callback:** `rescue()` sweeps 1000 dUSDC + 1000 dWETH (+2s) | Unichain Sepolia | [`0x240491cf…6de1`](https://sepolia.uniscan.xyz/tx/0x240491cf38ccf680cc852e25fc26e2fa10e0f3df408581e59aa221d772826de1) |

## The full loop on-chain: manual panic from the web page

| Step | Chain | Tx |
|---|---|---|
| **Origin:** user presses PANIC; Base swept in the same tx | Base Sepolia | [`0x39c5c772…7649`](https://sepolia.basescan.org/tx/0x39c5c772d543a7ad12d071bb0c1e913eb43ed08b67edc3eeb5f32b2fb3cd7649) |
| **Reactive:** `react()` sees `Panic`, emits `Tripped` (*ManualPanic*), requests the Unichain callback | Reactive Lasna | [`0xb37f4846…85f5`](https://lasna.reactscan.net/tx/0xb37f484675018b82bbd411974c9273bb64123b7a88bf6ded86fccc571e3f85f5) |
| **Callback:** `rescue()` sweeps 1000 dUSDC + 1000 dWETH (+2s) | Unichain Sepolia | [`0x5a2316d1…4b79`](https://sepolia.uniscan.xyz/tx/0x5a2316d199f2671f60781f3526cc0207206b39faec963abdd8129f60c0074b79) |

## Run it yourself

Requirements: [Foundry](https://getfoundry.sh), Git Bash on Windows (or any POSIX shell), and Node for the web page.

```bash
git clone --recursive https://github.com/JusticeSol/panic-button && cd panic-button
                              # (already cloned? git submodule update --init)
forge test                    # 14 tests, including the full event → react → callback → rescue loop
cp .env.example .env          # add keys + safe address (testnet wallets only)
bash script/deploy.sh         # deploys to Lasna, Base Sepolia, Unichain Sepolia and wires them together
bash script/demo.sh setup     # mint demo tokens, approve, register on both chains
bash script/demo.sh drain     # the "thief" moves one token on Base
bash script/demo.sh status    # everything else is already in the safe, on both chains
npx serve web                 # web page: connect, protect, PANIC, live activity feed
```

**Funding.** You need lREACT on Lasna: send Base Sepolia or Sepolia ETH to the faucet contract (`request(address)`, 1 ETH = 100 lREACT; see the [docs](https://dev.reactive.network/reactive-mainnet)). Each Guardian is deployed with 0.01 ETH to pay for its callbacks. Top it up with a plain transfer followed by `coverDebt()`.

### Tests

[`test/PanicButton.t.sol`](test/PanicButton.t.sol) places a mock of the Reactive system contract at `0x8888…8888`. A relay harness then acts as the network: it delivers only the logs that match a real subscription to `react()`, and runs every requested callback through the proxy with the first argument rewritten to the reactive contract's address. That means the tests cover the exact path used on-chain: manual panic, every tripwire, the cooldown, trusted addresses, the 24h delays, and access control.
