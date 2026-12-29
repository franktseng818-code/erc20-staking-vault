# ERC-20 Staking Vault

A single-asset ERC-20 staking vault written in Solidity `^0.8.24` with OpenZeppelin Contracts and Foundry. Users deposit one ERC-20 token and earn streaming rewards, paid in either the same token or a different ERC-20. Rewards are distributed proportionally using a Synthetix-style reward-per-token accumulator.

> **Status:** Portfolio project. **Not audited.** This repository contains no deployment scripts or deployment records and does not claim any mainnet or testnet deployment.

## Features

- **Staking with a lockup:** Each stake restarts the user's lockup timer for their entire position. A lockup duration of zero allows immediate withdrawal.
- **Partial withdrawals and reward claims:** Users can withdraw part of their principal after the lockup, claim accrued rewards at any time, or withdraw everything and claim in one transaction.
- **Streaming rewards:** The owner funds rewards, which accrue linearly over a fixed-length period. Funding during an active period combines the undistributed remainder with the new amount and starts a new period.
- **Separate or shared reward token:** The staking and reward tokens are fixed at construction. When they are the same token, the vault tracks principal and reward obligations separately.
- **Pausing:** The owner can pause new stakes and reward funding. Withdrawals, claims, and exits remain available while paused, subject to the normal lockup rules.
- **Token recovery:** The owner can recover unrelated ERC-20 tokens and surplus staking or reward tokens without withdrawing recorded user principal.
- **Two-step ownership:** Ownership transfers take effect only after the pending owner calls `acceptOwnership()`.

## Architecture

```mermaid
flowchart LR
    U[Staker] -- "stake / withdraw / claimReward / exit" --> V[StakingVault]
    O[Owner] -- "fund rewards / pause / configure / recover" --> V
    V -- "pulls and returns principal" --> S[stakingToken]
    V -- "pulls and pays rewards" --> R[rewardsToken]
```

| Contract | Purpose |
|---|---|
| `src/StakingVault.sol` | Main vault. Extends OpenZeppelin `Ownable2Step`, `Pausable`, and `ReentrancyGuard`, and uses `SafeERC20` for token transfers. |
| `src/MockToken.sol` | ERC-20 with configurable decimals and unrestricted minting. For tests and local demonstrations only. |

The constructor takes `stakingToken_`, `rewardsToken_`, `owner_`, `rewardsDuration_`, and `lockupDuration_`. Tokens and the owner must be non-zero addresses, and the reward duration must be greater than zero. Both durations are in seconds. The vault does not issue a share token; balances are stored in its own mappings.

### Key functions

| Function | Caller | Behavior |
|---|---|---|
| `stake(amount)` | Any user | Pulls `amount` of the staking token after the user approves the vault, increases the user's balance, and records the stake time. |
| `withdraw(amount)` | Staker | Returns part or all of the caller's principal if the lockup has ended. Accrued rewards are saved but not paid. |
| `claimReward()` | Staker | Pays the caller's accrued rewards. Returns without transferring anything if none have accrued. Allowed during the lockup and after withdrawing all principal. |
| `exit()` | Staker | Withdraws all principal and claims rewards. Reverts if the caller has no principal or the lockup is still active. |
| `notifyRewardAmount(reward)` | Owner | Pulls approved reward tokens from the owner and starts a new reward period. Checks that the vault holds enough to cover all outstanding rewards. |
| `setRewardsDuration(newDuration)` | Owner | Changes the reward period. Allowed only after the current period ends; the new value cannot be zero. |
| `setLockupDuration(newDuration)` | Owner | Changes the global lockup duration, which applies immediately to existing and new positions. |
| `pause()` / `unpause()` | Owner | Blocks or resumes `stake` and `notifyRewardAmount`. |
| `recoverERC20(token, to, amount)` | Owner | Recovers tokens, subject to the restrictions below. |
| `earned(account)` | View | Returns the rewards currently claimable by an account. |
| `unlockTime(account)` | View | Returns `lastStakeTime[account] + lockupDuration`, or zero if the account never staked. |
| `rewardPerToken()` / `getRewardForDuration()` | View | Returns the current reward-per-token accumulator, or `rewardRate * rewardsDuration`. |

### Reward math

When the owner adds rewards at or after the end of a period:

```text
rewardRate = reward / rewardsDuration
```

If a period is still active:

```text
leftover   = (periodFinish - block.timestamp) * rewardRate
rewardRate = (reward + leftover) / rewardsDuration
```

Each funding call sets `periodFinish = block.timestamp + rewardsDuration`. The call reverts if the resulting rate is zero.

```text
lastTimeRewardApplicable = min(block.timestamp, periodFinish)

rewardPerToken = rewardPerTokenStored
  + (lastTimeRewardApplicable - lastUpdateTime) * rewardRate * 1e18 / totalStaked

earned(user) = balanceOf[user] * (rewardPerToken - userRewardPerTokenPaid[user]) / 1e18
  + rewards[user]
```

If `totalStaked` is zero, `rewardPerToken()` returns the stored accumulator unchanged. The `updateReward` modifier runs before `stake`, `withdraw`, `claimReward`, `exit`, and `notifyRewardAmount`. It saves the global accumulator and, for user actions, the caller's earned rewards. Updates therefore take constant time regardless of the number of stakers, and new stakers only earn rewards emitted after they join.

`outstandingRewards` increases by the amount of reward tokens the vault actually receives and decreases only when users claim. It includes rewards that have not yet been distributed.

### Token recovery rules

- Tokens that are neither the staking token nor the reward token can be recovered at any time.
- For the staking token and the reward token, recovery is allowed only when no reward period is active.
- The vault reserves `totalStaked` of the staking token and `outstandingRewards` of the reward token. If both are the same token, it reserves the sum. Only the balance above the reserve can be recovered.

## Installation and tests

Install [Foundry](https://getfoundry.sh/) and Git. No API keys or environment file are required.

```bash
git clone --recurse-submodules <repository-url> erc20-staking-vault
cd erc20-staking-vault
git submodule update --init --recursive
forge build
forge test
```

The pinned submodules are forge-std v1.18.0 and OpenZeppelin Contracts v5.7.0. Foundry downloads the Solidity compiler automatically if needed.

The suite contains 47 tests: 44 unit tests and 3 fuzz tests, with 256 runs per fuzz test by default. They cover constructor validation, staking and lockups, proportional and late-joining rewards, reward period changes, shared-token accounting, access control, pausing, and recovery.

Other useful commands:

```bash
forge test -vv                 # Show logs for failing tests
forge test --match-test Stake  # Run tests matching a name
forge test --gas-report        # Print gas usage
forge build --sizes            # Check contract sizes
forge fmt                      # Format Solidity files
```

GitHub Actions runs `forge build --sizes` and `forge test -vvv` on pushes and pull requests; see [.github/workflows/test.yml](.github/workflows/test.yml).

## Project layout

```text
src/                    Staking vault and mock token
test/                   Foundry unit and fuzz tests
lib/                    Git submodules: forge-std and OpenZeppelin Contracts
.github/workflows/      Continuous integration
foundry.toml            Foundry configuration
remappings.txt          Solidity import remappings
gas-snapshot.txt        Recorded gas measurements
```

## Security notes

**This project has not undergone a security audit. Use it only for learning and local testing unless it has been independently reviewed.**

Protections in the code:

- `stake`, `withdraw`, `claimReward`, `exit`, `notifyRewardAmount`, and `recoverERC20` use a reentrancy guard. User actions update their accounting before transferring tokens.
- Administrative functions are restricted to the owner.
- Standard Solidity arithmetic checks are enabled by the compiler version, and transfers use `SafeERC20`.

Known limitations:

- **Unsupported tokens:** Fee-on-transfer and rebasing tokens are not supported. `stake` records the requested amount without checking the amount received. `notifyRewardAmount` calculates the reward rate from the requested amount, even though it tracks the amount actually received. Malicious tokens, upgradeable tokens, and tokens with transfer restrictions or blacklists can disrupt accounting or block withdrawals and claims.
- **Pause scope:** Pausing does not stop rewards from accruing during an active period. The pause setting cannot override restrictions imposed by the underlying token.
- **Owner privileges:** The vault has no timelock. Changing `lockupDuration` immediately changes unlock times for all existing positions and has no upper bound, so the owner can extend existing lockups or re-lock positions that were already unlocked. Use a multisig as the owner and limit owner privileges before any real use.
- **Ownership renunciation:** The owner can renounce ownership through OpenZeppelin's inherited `renounceOwnership()`. After that, no one can fund new rewards or perform other owner actions.
- **Rounding and undistributed rewards:** Integer division leaves dust. Rewards emitted while `totalStaked == 0` are assigned to no one. These amounts remain included in `outstandingRewards`, so the owner cannot recover them with `recoverERC20`; they can remain permanently in the vault.
- **Direct transfers:** Reward tokens sent directly to the vault do not start or increase a reward stream. Only `notifyRewardAmount` does.
- **Fixed implementation:** The vault is not upgradeable, and its tokens cannot be changed after deployment.
- **Mock token:** Never deploy `MockToken` where anyone would treat it as a token with value.

## License

Licensed under the [MIT License](LICENSE). Dependencies retain their own licenses; see the license files in `lib/`.
