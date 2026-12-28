# ERC-20 Staking Vault

A Synthetix-style, reward-per-token ERC-20 staking vault written in Solidity `^0.8.24` and tested with Foundry.

Stakers deposit an ERC-20 and earn a streaming reward (the same token or a different one), distributed linearly over configurable reward periods. Reward accounting is O(1) per user no matter how many stakers there are.

> Portfolio project. Not audited. Review and audit before using with real funds.

## Architecture

```mermaid
flowchart LR
    U[Staker] -- "stake(amount)" --> V[StakingVault]
    V -- "withdraw / exit" --> U
    V -- "claimReward" --> U
    O[Owner - Ownable2Step] -- "notifyRewardAmount" --> V
    O -- "pause / unpause / setLockupDuration / setRewardsDuration" --> V
    O -- "recoverERC20 (excess only)" --> V
    V -- "pulls principal" --> S[(stakingToken)]
    V -- "pulls and pays rewards" --> R[(rewardsToken)]
```

| Contract | Purpose |
|---|---|
| `src/StakingVault.sol` | Staking, lockup, streaming rewards, pause, rescue |
| `src/MockToken.sol` | Mintable ERC-20 for tests and local demos |

### Reward math

```
rewardPerToken = rewardPerTokenStored
               + (lastTimeRewardApplicable - lastUpdateTime) * rewardRate * 1e18 / totalStaked

earned(user)   = balanceOf[user] * (rewardPerToken - userRewardPerTokenPaid[user]) / 1e18
               + rewards[user]
```

Every state change first snapshots the global accumulator and the user's earned rewards (`updateReward` modifier), so later changes to balances or rates never rewrite history.

## Features

- **Stake / withdraw / claim / exit** with a per-user **lockup** measured from the user's latest stake.
- **Streaming rewards** via `notifyRewardAmount`; topping up mid-period rolls the undistributed remainder into the new period.
- **Shared-token mode**: staking and reward token may be the same; principal and reward reserves are tracked separately.
- **Pause** stops new stakes and reward funding, while withdrawals and claims stay open so users can always exit.
- **Emergency rescue** (`recoverERC20`): unrelated tokens can be recovered; principal can never be recovered; reward tokens only in excess of what is still owed, and only after the reward period ends.
- **Two-step ownership** transfer.

## Security properties

| Property | How it is enforced |
|---|---|
| Reentrancy | `ReentrancyGuard` on every state-changing external function; checks-effects-interactions |
| Safe token transfers | OpenZeppelin `SafeERC20` (handles non-standard tokens that return no value) |
| Access control | `Ownable2Step`; owner cannot touch user principal |
| Solvency of rewards | `notifyRewardAmount` pulls tokens from the funder and reverts if the vault would owe more than it holds |
| No trapped users | `withdraw`, `claimReward`, `exit` are not pausable |
| Lockup | Withdrawals revert with `StillLocked(unlockTime)` before the lockup expires |
| Custom errors | All reverts use custom errors (cheaper, easier to test) |

Known limitations: fee-on-transfer and rebasing staking tokens are not supported. Rewards emitted while `totalStaked == 0` are not distributed to anyone and remain recoverable as excess after the period ends.

## Tests

```
forge test
```

```
Ran 47 tests for test/StakingVault.t.sol:StakingVaultTest
Suite result: ok. 47 passed; 0 failed; 0 skipped
```

The suite covers deployment validation, staking, lockup enforcement and restart, withdrawals while paused, proportional reward splits, late joiners, period expiry, mid-period top-ups, shared-token mode, admin functions, two-step ownership, rescue limits, and three fuzz tests (256 runs each): stake/withdraw round trip, rewards never exceeding the funded amount, and proportional distribution.

### Gas (from `forge test --gas-report`)

| Function | Min | Avg | Max |
|---|---|---|---|
| `stake` | 29,314 | 135,637 | 160,791 |
| `withdraw` | 49,340 | 78,295 | 78,765 |
| `claimReward` | 44,204 | 130,655 | 152,268 |
| `exit` | 54,110 | 129,355 | 181,578 |
| `notifyRewardAmount` | 24,340 | 171,890 | 174,932 |
| `recoverERC20` | 25,420 | 46,641 | 72,502 |

Deployed size of `StakingVault`: 10,028 bytes runtime (limit 24,576).

## Quickstart

```bash
# install Foundry: https://getfoundry.sh
curl -L https://foundry.paradigm.xyz | bash && foundryup

git clone https://github.com/franktseng818-code/erc20-staking-vault
cd erc20-staking-vault
git submodule update --init --recursive   # forge-std and OpenZeppelin v5.7.0
forge build
forge test -vv
forge test --gas-report
```

## Layout

```
src/
  StakingVault.sol
  MockToken.sol
test/
  StakingVault.t.sol
lib/
  forge-std/
  openzeppelin-contracts/   (v5.7.0)
```

## License

MIT
