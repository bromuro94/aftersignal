# DoraHacks submission draft — AfterSignal

**Track:** Set It and Forget It
**One-liner:** A dead man's switch for your ETH: check in occasionally, or your
vault pays your beneficiary automatically — driven entirely by a Reactive
Smart Contract, with no keeper bot.

## What it does
Deposit ETH on Base Sepolia, name a beneficiary, set an inactivity period.
Every heartbeat pushes the deadline forward. A Reactive contract on Lasna
mirrors the deadline from vault events and wakes up on Reactive CRON ticks;
if the deadline passes in silence it fires a callback that releases the
vault to the beneficiary.

## How Reactive is used (the actual work, not decoration)
- Event subscriptions: the RSC subscribes to Heartbeat/Deposited/Withdrawn/
  Configured/Released on the vault (Base Sepolia) and mirrors state.
- CRON subscription: Cron100 ticks give scheduled execution with no polling.
- Callback: `SYSTEM.requestCallbackV_1_0` delivers `release()` through the
  Base Sepolia callback proxy; vault authenticates proxy + RSC sender and
  rejects stale deadlines.

## Links (fill after deploy)
- Public repo: TODO
- InheritanceReactive (Lasna): TODO
- InheritanceVault (Base Sepolia): TODO
- Origin event tx (deposit): TODO
- Reactive tx (ReleaseRequested): TODO
- Callback tx (Released): TODO
- Demo video (<3 min): TODO — script in demo/VIDEO_SCRIPT.md

## Note on timing
The Reactive Omni Buildathon submissions closed 5 Dec 2026, 20:00 UTC.
This project was built after the deadline as a ready-to-deploy entry for the
next Reactive buildathon / Reactive Circuit, and as a public showcase.
