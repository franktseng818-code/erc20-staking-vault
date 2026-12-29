// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title StakingVault
/// @author SealedAccord
/// @notice Single-asset ERC-20 staking vault with streaming rewards, paid in the same or a
///         different ERC-20. Rewards are accounted with the Synthetix `rewardPerToken`
///         accumulator, so claiming is O(1) regardless of the number of stakers.
/// @dev Security model
///      - All token movements use {SafeERC20} and follow checks-effects-interactions.
///      - Every state-changing user entry point is protected by {ReentrancyGuard}.
///      - {stake} and reward funding are blocked while paused; withdrawals and claims stay
///        open so users can always exit.
///      - Ownership is two-step ({Ownable2Step}) to avoid accidental transfers.
///      - The owner can never withdraw principal. Reward tokens can only be recovered in
///        excess of what is still owed to stakers, and only after the reward period ends.
///      - Reward funding must be transferred in by the funder in the same transaction, so the
///        vault can never promise more rewards than it holds.
contract StakingVault is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Fixed-point scale used by the reward-per-token accumulator.
    uint256 public constant PRECISION = 1e18;

    /// @notice Token users deposit.
    IERC20 public immutable stakingToken;
    /// @notice Token paid out as rewards (may equal `stakingToken`).
    IERC20 public immutable rewardsToken;

    /// @notice Length of each reward period, in seconds.
    uint256 public rewardsDuration;
    /// @notice Timestamp at which the current reward period ends.
    uint256 public periodFinish;
    /// @notice Rewards distributed per second during the current period.
    uint256 public rewardRate;
    /// @notice Last time the global accumulator was updated.
    uint256 public lastUpdateTime;
    /// @notice Accumulated rewards per staked token, scaled by {PRECISION}.
    uint256 public rewardPerTokenStored;

    /// @notice Minimum time, in seconds, a user must wait after their latest stake before withdrawing.
    uint256 public lockupDuration;

    /// @notice Total principal currently staked.
    uint256 public totalStaked;
    /// @notice Rewards funded but not yet claimed by stakers (includes rewards still streaming).
    uint256 public outstandingRewards;

    mapping(address account => uint256) public balanceOf;
    mapping(address account => uint256) public userRewardPerTokenPaid;
    mapping(address account => uint256) public rewards;
    /// @notice Timestamp of the account's most recent stake; lockup is measured from here.
    mapping(address account => uint256) public lastStakeTime;

    event Staked(address indexed account, uint256 amount);
    event Withdrawn(address indexed account, uint256 amount);
    event RewardPaid(address indexed account, uint256 reward);
    event RewardAdded(address indexed funder, uint256 reward, uint256 periodFinish);
    event RewardsDurationUpdated(uint256 newDuration);
    event LockupDurationUpdated(uint256 newDuration);
    event Recovered(address indexed token, address indexed to, uint256 amount);

    error ZeroAmount();
    error ZeroAddress();
    error InsufficientBalance(uint256 requested, uint256 available);
    error StillLocked(uint256 unlockTime);
    error RewardPeriodActive();
    error RewardTooHigh(uint256 required, uint256 available);
    error CannotRecoverPrincipal();
    error InsufficientExcess(uint256 requested, uint256 excess);

    /// @param stakingToken_ Token users deposit.
    /// @param rewardsToken_ Token paid as rewards.
    /// @param owner_ Initial owner (reward manager).
    /// @param rewardsDuration_ Initial reward period length in seconds (must be non-zero).
    /// @param lockupDuration_ Initial lockup in seconds (0 disables lockup).
    constructor(
        IERC20 stakingToken_,
        IERC20 rewardsToken_,
        address owner_,
        uint256 rewardsDuration_,
        uint256 lockupDuration_
    ) Ownable(owner_) {
        if (address(stakingToken_) == address(0) || address(rewardsToken_) == address(0)) {
            revert ZeroAddress();
        }
        if (rewardsDuration_ == 0) revert ZeroAmount();
        stakingToken = stakingToken_;
        rewardsToken = rewardsToken_;
        rewardsDuration = rewardsDuration_;
        lockupDuration = lockupDuration_;
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Last timestamp at which rewards are counted (now, or the end of the period).
    function lastTimeRewardApplicable() public view returns (uint256) {
        return Math.min(block.timestamp, periodFinish);
    }

    /// @notice Accumulated rewards per staked token, scaled by {PRECISION}.
    function rewardPerToken() public view returns (uint256) {
        if (totalStaked == 0) return rewardPerTokenStored;
        return
            rewardPerTokenStored + ((lastTimeRewardApplicable() - lastUpdateTime) * rewardRate * PRECISION)
                / totalStaked;
    }

    /// @notice Rewards `account` can currently claim.
    function earned(address account) public view returns (uint256) {
        return
            (balanceOf[account] * (rewardPerToken() - userRewardPerTokenPaid[account])) / PRECISION + rewards[account];
    }

    /// @notice Timestamp at which `account` may withdraw. Zero if the account never staked.
    function unlockTime(address account) public view returns (uint256) {
        uint256 t = lastStakeTime[account];
        return t == 0 ? 0 : t + lockupDuration;
    }

    /// @notice Total rewards emitted over a full reward period at the current rate.
    function getRewardForDuration() external view returns (uint256) {
        return rewardRate * rewardsDuration;
    }

    // ---------------------------------------------------------------------
    // User actions
    // ---------------------------------------------------------------------

    /// @notice Stake `amount` of {stakingToken}. Restarts the caller's lockup timer.
    function stake(uint256 amount) external nonReentrant whenNotPaused updateReward(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        totalStaked += amount;
        balanceOf[msg.sender] += amount;
        lastStakeTime[msg.sender] = block.timestamp;
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    /// @notice Withdraw `amount` of staked principal. Reverts while the caller's lockup is active.
    function withdraw(uint256 amount) external nonReentrant updateReward(msg.sender) {
        _withdraw(amount);
    }

    /// @notice Claim all accrued rewards.
    function claimReward() external nonReentrant updateReward(msg.sender) {
        _claim();
    }

    /// @notice Withdraw all principal and claim all rewards in one transaction.
    function exit() external nonReentrant updateReward(msg.sender) {
        _withdraw(balanceOf[msg.sender]);
        _claim();
    }

    // ---------------------------------------------------------------------
    // Owner actions
    // ---------------------------------------------------------------------

    /// @notice Fund `reward` reward tokens, streamed linearly over {rewardsDuration}.
    /// @dev The caller must have approved this contract for `reward` tokens. If a period is
    ///      active, the undistributed remainder is rolled into the new period.
    function notifyRewardAmount(uint256 reward) external onlyOwner whenNotPaused nonReentrant updateReward(address(0)) {
        if (reward == 0) revert ZeroAmount();

        uint256 leftover;
        if (block.timestamp >= periodFinish) {
            rewardRate = reward / rewardsDuration;
        } else {
            leftover = (periodFinish - block.timestamp) * rewardRate;
            rewardRate = (reward + leftover) / rewardsDuration;
        }
        if (rewardRate == 0) revert ZeroAmount();

        uint256 balanceBefore = rewardsToken.balanceOf(address(this));
        rewardsToken.safeTransferFrom(msg.sender, address(this), reward);
        uint256 received = rewardsToken.balanceOf(address(this)) - balanceBefore;

        // Solvency: the vault must hold every reward still owed plus the newly funded amount.
        uint256 available = rewardsToken.balanceOf(address(this));
        if (stakingToken == rewardsToken) available -= totalStaked;
        uint256 required = outstandingRewards + received;
        if (required > available) revert RewardTooHigh(required, available);

        outstandingRewards += received;
        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp + rewardsDuration;
        emit RewardAdded(msg.sender, received, periodFinish);
    }

    /// @notice Change the reward period length. Only allowed once the current period has ended.
    function setRewardsDuration(uint256 newDuration) external onlyOwner {
        if (block.timestamp < periodFinish) revert RewardPeriodActive();
        if (newDuration == 0) revert ZeroAmount();
        rewardsDuration = newDuration;
        emit RewardsDurationUpdated(newDuration);
    }

    /// @notice Change the global lockup. Applies to all existing and future stakes.
    function setLockupDuration(uint256 newDuration) external onlyOwner {
        lockupDuration = newDuration;
        emit LockupDurationUpdated(newDuration);
    }

    /// @notice Pause new stakes and reward funding.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Resume new stakes and reward funding.
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Recover tokens sent to the vault by mistake.
    /// @dev Principal can never be recovered. When `token` is the reward token, only the
    ///      balance above principal (if shared) and {outstandingRewards} is recoverable, and
    ///      only after the reward period has finished.
    /// @param token Token to recover.
    /// @param to Recipient.
    /// @param amount Amount to recover.
    function recoverERC20(IERC20 token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 balance = token.balanceOf(address(this));
        bool isStaking = address(token) == address(stakingToken);
        bool isRewards = address(token) == address(rewardsToken);

        if (isStaking || isRewards) {
            if (block.timestamp < periodFinish) revert RewardPeriodActive();
            uint256 reserved;
            if (isStaking) reserved += totalStaked;
            if (isRewards) reserved += outstandingRewards;
            uint256 excess = balance > reserved ? balance - reserved : 0;
            if (amount > excess) {
                if (isStaking && !isRewards) revert CannotRecoverPrincipal();
                revert InsufficientExcess(amount, excess);
            }
        }

        token.safeTransfer(to, amount);
        emit Recovered(address(token), to, amount);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _withdraw(uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        uint256 bal = balanceOf[msg.sender];
        if (amount > bal) revert InsufficientBalance(amount, bal);
        uint256 unlock = unlockTime(msg.sender);
        if (block.timestamp < unlock) revert StillLocked(unlock);

        balanceOf[msg.sender] = bal - amount;
        totalStaked -= amount;
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _claim() internal {
        uint256 reward = rewards[msg.sender];
        if (reward == 0) return;
        rewards[msg.sender] = 0;
        outstandingRewards -= reward;
        rewardsToken.safeTransfer(msg.sender, reward);
        emit RewardPaid(msg.sender, reward);
    }

    /// @dev Snapshots the global accumulator and the account's earned rewards.
    modifier updateReward(address account) {
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();
        if (account != address(0)) {
            rewards[account] = earned(account);
            userRewardPerTokenPaid[account] = rewardPerTokenStored;
        }
        _;
    }
}
