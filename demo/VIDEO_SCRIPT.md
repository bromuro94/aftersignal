# Demo video script (<3 min)

1. (0:00) "This is AfterSignal: an inheritance switch that runs itself.
   No bots, no servers — just a Reactive Smart Contract."
2. (0:20) Show vault on Base Sepolia explorer: deposit 0.01 ETH,
   beneficiary set, deadline = now + 5 minutes.
3. (0:50) Show InheritanceReactive on Lasna explorer: subscriptions active,
   mirrored deadline matches the vault.
4. (1:20) "Now I do nothing. The RSC wakes on Reactive CRON ticks and
   checks the deadline by itself."
5. (1:50) Deadline passes → ReleaseRequested tx on Lasna → callback →
   Released event on Base Sepolia, beneficiary balance increases.
6. (2:30) "Heartbeat any time and the deadline moves; a stale release
   request is rejected on-chain. Set it and forget it."
