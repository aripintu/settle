# Settle — a recurring allowance that pays itself

**Reactive Omni Buildathon · Track: Set It and Forget It**

Configure a vault once — beneficiary, amount, period — fund it once, and walk away.
A Reactive Smart Contract on **Reactive Lasna** watches the network's own clock and,
the moment a period falls due, instructs the vault on **Base Sepolia** to pay the
beneficiary. No keeper bot, no cron server, no one has to remember to click anything.

## The problem

Recurring on-chain payments (allowances, salaries, subscriptions, DCA tranches)
still need *someone* to send a transaction every period. Automation today means
running a server or paying a keeper network — infrastructure that can go down,
get hacked, or simply be forgotten. The schedule itself is simple; the babysitting
is the hard part.

## How it works

```
 BASE SEPOLIA (84532)                     REACTIVE LASNA (5318007)
 ┌──────────────────────┐                 ┌───────────────────────────┐
 │ SettleVault          │  ScheduleSet    │ SettleReactive            │
 │ · holds the funds    │ ───── event ──► │ · mirrors the schedule    │
 │ · owner configures   │                 │ · subscribed to Cron100   │
 │   (beneficiary,      │                 │   (~every 2 min, emitted  │
 │    amount, period)   │                 │    by the network itself) │
 │ · pays on release()  │ ◄── callback ── │ · when due: requests a    │
 └──────────────────────┘   via callback  │   callback release()      │
        │                  proxy          └───────────────────────────┘
        ▼
   beneficiary gets paid, exactly once per period
```

1. **Configure once.** The owner calls `SettleVault.configure(beneficiary, amount, period)`.
   The vault emits `ScheduleSet` — that event *is* the wiring.
2. **The schedule mirrors itself.** `SettleReactive` (subscribed to the vault's
   `ScheduleSet` at link time) records the schedule from the event payload.
3. **The network's clock ticks.** The reactive contract also subscribes to the
   protocol's `Cron100` event (~100 Lasna blocks ≈ 2 minutes), emitted by the
   network itself — no external trigger exists to fail or forget.
4. **Due means paid.** On a tick at/after the due time, the reactive contract
   requests a callback. The Base Sepolia callback proxy delivers `release()` to
   the vault, which pays its next unpaid period.

### Why the vault keeps the books

The reactive contract decides *when*; the vault decides *what is owed*. `release()`
takes no period argument — the vault pays its own oldest unpaid period from its own
state. Consequences:

- **Exactly once per period.** A duplicate or stray callback in the same period is
  a logged no-op (`PayoutSkipped`), never a double payment.
- **Arrears, not losses.** If the vault is underfunded at due time, the release
  skips; once topped up, the next request pays the missed period. Nothing is lost
  and nothing deadlocks.
- **No reverts on the callback path.** Not-due / inactive / insufficient outcomes
  emit `PayoutSkipped` with a reason code instead of reverting, so a mistimed
  callback stays a cheap, auditable event rather than a `CallbackFailure`.

### Authentication

- The vault's `release()` is callable **only** by the chain's Reactive callback
  proxy (`onlyServiceProvider`), and only when the proxy-injected sender equals
  the authorized reactive contract (`onlyCallbackSender`) — the standard
  `AbstractCallback` double guard from `reactive-lib-omni`.
- The reactive contract's `react()` is callable **only** by the Reactive system
  contract (`onlySystem`), so nobody can feed it fabricated logs.
- `react()` never reverts on unmatched logs (a revert would still be billed).

## Contracts

| Contract | Chain | Address |
|---|---|---|
| `SettleReactive` | Reactive Lasna (5318007) | `0x994746b0dc0a2db896ca4bb6c6ee489b759e0a10` |
| `SettleVault` | Base Sepolia (84532) | `0x4fcf7d37eb981804f394de121cb8a8108c6209c4` |

Deployer / vault owner: `0xF1E59395175Ae4Ad233586EE8670948abb73d4c8` ·
Demo beneficiary: `0xA62DCC3188B630449353c63B323514FF5216E6EB`

### Live loop proof (1 Dec 2026)

One full cycle, executed end-to-end by the network with no human transaction
after `configure`:

| Step | Chain | Transaction |
|---|---|---|
| lREACT exchange (0.1 ETH → 10 lREACT) | Base Sepolia | `0xe09ee8d47413024193762f60721460e53f1dbcba18f03f878950a49fde29a6ba` |
| Deploy `SettleReactive` (3 lREACT attached) | Lasna | `0xdab002e427374eea46c558552eaf479bffdc5ec6f687f0306387591e4e0cbbb9` |
| Deploy `SettleVault` | Base Sepolia | `0xfa2b61b11c726f98b5605d16e0255af4f42f84a4a6461f395a8136348330650c` |
| `setVault` (subscribe to `ScheduleSet`) | Lasna | `0xa5ea0b41507e7e111dd848dfae0faee9a50672706bc41bd050bdff2ad74be1de` |
| Fund vault (0.05 ETH) | Base Sepolia | `0xbe1b58ed7e6df17827f821ffd4b4b5690a0ec031805bd4b87c939cb187dc7db2` |
| **Origin event** — `configure` emits `ScheduleSet` | Base Sepolia | `0xf8334238a97449f8c2b575728c14929b2e6de51c6814f2a57ec587aead12bab0` |
| Mirror — `ScheduleMirrored` in a reactive tx | Lasna | `0x5ce316507040b88337d354cfacacf72d8cb2075100d0d622f55d7b90af33a1c7` |
| **Reactive tx** — Cron100 tick → `PayoutRequested` | Lasna | `0x9f092b08c5ad20ec8273cf2c0f3872e1d367be8a37b12734f8ea2711df355fd8` |
| **Callback tx** — proxy delivers `release()`, vault emits `Paid` | Base Sepolia | `0xafdfd432c492d6df61b905a3ad383551f07fa6687185d199422f4d8444ebebce` |

Verified final state: `paidPeriods() == 1`, `payoutsRequested() == 1`, both
contracts' `nextDueAt` advanced 1796106550 → 1796106730 (+180 s), beneficiary
balance 0 → **0.005 ETH** (exactly one period). The callback tx was delivered
through the official callback proxy `0x476F44b1…3585`. The schedule keeps
ticking — subsequent periods pay out automatically while the vault is funded.

Key protocol addresses (verified on-chain):

| What | Address |
|---|---|
| Reactive system contract (Lasna + mainnet) | `0x8888888888888888888888888888888888888888` |
| Cron event emitter (legacy system contract) | `0x0000000000000000000000000000000000fffFfF` |
| Callback proxy (Base Sepolia) | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` |
| lREACT faucet exchange (Base Sepolia) | `0x2afaFD298b23b62760711756088F75B7409f5967` |

## Status

- ✅ Contracts written and unit/integration tested — **28/28 Foundry tests pass**,
  including a full-loop simulation (configure → mirror → cron tick → callback →
  paid, twice; plus the underfunded → arrears path).
- ✅ **Deployed live and loop-proven on-chain (1 Dec 2026).** `./script/deploy.sh`
  ran the full deployment unattended; the first period was paid by the network
  itself — see the Live loop proof table above. Deployment notes: cast 1.10
  parses `--create` as a subcommand (all flags must precede it), and the script
  is resumable — if the lREACT exchange already happened it is skipped and the
  Base Sepolia preflight drops to 0.06 ETH.

## Develop

```bash
forge build
forge test        # 28 tests: vault units, reactive units, full-loop integration
```

The reactive contract is tested against a `MockSystemContract` etched at the real
system-contract address, so tests exercise the exact call pattern used on Lasna.

## Deploy (live runbook)

Prerequisite: deployer holds ≥ 0.12 Base Sepolia ETH (see Status). Then:

```bash
export PRIVATE_KEY=...     # dedicated testnet wallet only
export BENEFICIARY=0x...   # allowance recipient
./script/deploy.sh
```

The script: exchanges Base Sepolia ETH → lREACT, deploys `SettleReactive` on Lasna
with `cast send --create` (its constructor subscribes through the system contract,
which cannot be simulated by `forge script`), deploys `SettleVault` on Base
Sepolia, links them, funds the vault, configures a 3-minute demo schedule, and
polls until the first period has been paid — printing the full-loop evidence
(origin `ScheduleSet` tx, Lasna reactive tx, Base Sepolia callback tx).

Demo parameters: 0.005 ETH per period, one period every 180 seconds.

## Built with

Solidity 0.8.29 · Foundry · [`reactive-lib-omni`](https://github.com/Reactive-Network/reactive-lib-omni)
(`AbstractReactive` / `AbstractCallback`) · Reactive Lasna testnet · Base Sepolia

## License

MIT
