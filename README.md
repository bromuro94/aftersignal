# AfterSignal — a Reactive inheritance switch

**Set it and forget it.** Deposit ETH into a vault, name a beneficiary, and
check in once in a while. If you go silent past your deadline, the vault pays
your beneficiary automatically — no keeper bot, no server, no one watching.

Built with **Reactive Smart Contracts (RSCs)** on Reactive Network (Omni).

## How it works

```
Base Sepolia                         Reactive Lasna
┌──────────────────┐   events        ┌──────────────────────┐
│ InheritanceVault │ ──────────────► │ InheritanceReactive  │
│  deposit()       │  Heartbeat /    │  mirrors deadline    │
│  heartbeat()     │  Deposited /    │  + Cron100 ticks     │
│  withdraw()      │  Configured     │    (~every 2 min)    │
│                  │                 │                      │
│  release()       │ ◄────────────── │  deadline passed in  │
│  → beneficiary   │    callback     │  silence? request    │
└──────────────────┘   via proxy     │  release callback    │
                                     └──────────────────────┘
```

1. **Vault** (`src/InheritanceVault.sol`, Base Sepolia) holds the inheritance
   balance. `deposit()`, `heartbeat()`, `withdraw()` and `configure()` all
   prove liveness and push the deadline forward, emitting events.
2. **Reactive contract** (`src/InheritanceReactive.sol`, Reactive Lasna)
   subscribes to those vault events and mirrors the deadline on Reactive.
   It also subscribes to Reactive **CRON** ticks (Cron100, ~2 minutes), so it
   wakes up on schedule by itself.
3. When a cron tick finds the deadline passed with no heartbeat, the RSC
   requests a **callback** through the Reactive system contract. The callback
   proxy calls `vault.release(...)` on Base Sepolia and the beneficiary is paid.

### Safety properties

- `release()` is guarded by both `onlyServiceProvider` (caller is the Reactive
  callback proxy) and `onlyCallbackSender` (injected sender is our RSC), as
  required by the Reactive docs.
- The callback carries the deadline the RSC observed; the vault rejects it if
  a heartbeat moved the deadline in the meantime (**stale-callback protection**).
- Inheritance funds and callback-fee funds are accounted separately: plain ETH
  transfers fund execution fees and are never paid out as inheritance.
- The owner can withdraw or reconfigure at any time while alive; pausing the
  RSC unsubscribes everything and stops CRON billing.

## Contracts

| Contract | Chain | Role |
| --- | --- | --- |
| `InheritanceReactive` | Reactive Lasna (5318007) | RSC: mirrors deadline, cron checks, requests callback |
| `InheritanceVault` | Base Sepolia (84532) | Holds funds, heartbeats, pays beneficiary on callback |

Callback proxy on Base Sepolia: `0x476F44b11F5C942c58f4c8E3d0300E5710743585`
Reactive system contract (Lasna + mainnet): `0x8888888888888888888888888888888888888888`

## Build & test

```bash
forge build
forge test        # 12 tests: subscriptions, cron trigger, heartbeat mirror,
                  # stale-deadline rejection, auth guards, payout, pause
```

## Deploy (testnet demo, ~5-minute deadline)

You need a wallet with Base Sepolia ETH (vault + fees) and Lasna lREACT
(faucet: send Sepolia ETH to `0x9b9BB25f1A81078C544C829c5EB7822d747Cf434`,
1 ETH → 100 lREACT).

```bash
export PRIVATE_KEY=0x...
export BENEFICIARY=0x...
export INACTIVITY_PERIOD=300        # seconds; use months in production

# 1. RSC on Lasna
forge script script/Deploy.s.sol:DeployReactive --rpc-url lasna --broadcast
export REACTIVE_CONTRACT=0x...      # from step 1 output

# 2. Vault on Base Sepolia
forge script script/Deploy.s.sol:DeployVault --rpc-url base_sepolia --broadcast
export VAULT=0x... VAULT_DEADLINE=...   # from step 2 output

# 3. Link + subscribe
forge script script/Deploy.s.sol:LinkVault --rpc-url lasna --broadcast

# 4. Deposit something, then stay silent and watch it release itself
cast send $VAULT "deposit()" --value 0.01ether --rpc-url base_sepolia --private-key $PRIVATE_KEY
```

Then record: deposit tx (origin event) → `ReleaseRequested` on Lasna
(reactive tx) → `Released` on Base Sepolia (callback tx). That is the full
loop, with nobody pressing a button after the deposit.

## Why Reactive

A dead man's switch is the canonical "set it and forget it" automation, and
it is impossible with plain smart contracts: something off-chain has to watch
the clock and send the release transaction. Reactive contracts invert that —
the contract itself subscribes to events and to CRON, and acts autonomously.
The same pattern generalizes to subscription renewals, escrow timeouts,
DAO proposal execution and liquidation protection.

## Status / honesty box

- Code complete, compiles with solc 0.8.29 against `reactive-lib-omni`, 12/12
  local tests pass (mock system contract etched at the real system address).
- Not yet deployed live: needs a funded testnet wallet (see above). Contract
  addresses and full-loop tx hashes will be added here after deployment.
- Testnet demo only. A production inheritance product would need audits,
  ERC-20 support, beneficiary claim flow, and a much longer minimum period.
