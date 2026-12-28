// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {StakingVault} from "../src/StakingVault.sol";
import {MockToken} from "../src/MockToken.sol";

contract StakingVaultTest is Test {
    StakingVault vault;
    MockToken stake;
    MockToken reward;

    address owner = makeAddr("owner");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    uint256 constant DURATION = 7 days;
    uint256 constant LOCKUP = 1 days;
    uint256 constant REWARD = 700_000e18;

    event Staked(address indexed account, uint256 amount);
    event Withdrawn(address indexed account, uint256 amount);
    event RewardPaid(address indexed account, uint256 reward);

    function setUp() public {
        stake = new MockToken("Stake", "STK", 18);
        reward = new MockToken("Reward", "RWD", 18);
        vault = new StakingVault(IERC20(address(stake)), IERC20(address(reward)), owner, DURATION, LOCKUP);

        for (uint256 i; i < 3; i++) {
            address u = [alice, bob, carol][i];
            stake.mint(u, 1_000_000e18);
            vm.prank(u);
            stake.approve(address(vault), type(uint256).max);
        }
        reward.mint(owner, 100_000_000e18);
        vm.prank(owner);
        reward.approve(address(vault), type(uint256).max);
    }

    function _fund(uint256 amount) internal {
        vm.prank(owner);
        vault.notifyRewardAmount(amount);
    }

    function _stake(address u, uint256 amount) internal {
        vm.prank(u);
        vault.stake(amount);
    }

    // ---------------------------------------------------------------- deployment

    function test_InitialState() public view {
        assertEq(address(vault.stakingToken()), address(stake));
        assertEq(address(vault.rewardsToken()), address(reward));
        assertEq(vault.owner(), owner);
        assertEq(vault.rewardsDuration(), DURATION);
        assertEq(vault.lockupDuration(), LOCKUP);
        assertEq(vault.totalStaked(), 0);
    }

    function test_RevertWhen_ConstructorZeroAddress() public {
        vm.expectRevert(StakingVault.ZeroAddress.selector);
        new StakingVault(IERC20(address(0)), IERC20(address(reward)), owner, DURATION, 0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new StakingVault(IERC20(address(stake)), IERC20(address(reward)), address(0), DURATION, 0);
    }

    function test_RevertWhen_ConstructorZeroDuration() public {
        vm.expectRevert(StakingVault.ZeroAmount.selector);
        new StakingVault(IERC20(address(stake)), IERC20(address(reward)), owner, 0, 0);
    }

    // ---------------------------------------------------------------- staking

    function test_Stake() public {
        vm.expectEmit(true, false, false, true);
        emit Staked(alice, 100e18);
        _stake(alice, 100e18);
        assertEq(vault.balanceOf(alice), 100e18);
        assertEq(vault.totalStaked(), 100e18);
        assertEq(stake.balanceOf(address(vault)), 100e18);
        assertEq(vault.lastStakeTime(alice), block.timestamp);
    }

    function test_RevertWhen_StakeZero() public {
        vm.prank(alice);
        vm.expectRevert(StakingVault.ZeroAmount.selector);
        vault.stake(0);
    }

    function test_RevertWhen_StakeWhilePaused() public {
        vm.prank(owner);
        vault.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.stake(1e18);
    }

    function test_WithdrawAfterLockup() public {
        _stake(alice, 100e18);
        vm.warp(block.timestamp + LOCKUP);
        vm.expectEmit(true, false, false, true);
        emit Withdrawn(alice, 40e18);
        vm.prank(alice);
        vault.withdraw(40e18);
        assertEq(vault.balanceOf(alice), 60e18);
        assertEq(stake.balanceOf(alice), 1_000_000e18 - 60e18);
    }

    function test_RevertWhen_WithdrawDuringLockup() public {
        _stake(alice, 100e18);
        uint256 unlock = block.timestamp + LOCKUP;
        vm.warp(unlock - 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StakingVault.StillLocked.selector, unlock));
        vault.withdraw(1e18);
    }

    function test_StakeAgainRestartsLockup() public {
        _stake(alice, 100e18);
        vm.warp(block.timestamp + LOCKUP);
        _stake(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StakingVault.StillLocked.selector, block.timestamp + LOCKUP));
        vault.withdraw(1e18);
    }

    function test_RevertWhen_WithdrawMoreThanBalance() public {
        _stake(alice, 10e18);
        vm.warp(block.timestamp + LOCKUP);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StakingVault.InsufficientBalance.selector, 11e18, 10e18));
        vault.withdraw(11e18);
    }

    function test_RevertWhen_WithdrawZero() public {
        _stake(alice, 10e18);
        vm.warp(block.timestamp + LOCKUP);
        vm.prank(alice);
        vm.expectRevert(StakingVault.ZeroAmount.selector);
        vault.withdraw(0);
    }

    function test_WithdrawWorksWhilePaused() public {
        _stake(alice, 10e18);
        vm.prank(owner);
        vault.pause();
        vm.warp(block.timestamp + LOCKUP);
        vm.prank(alice);
        vault.withdraw(10e18);
        assertEq(vault.balanceOf(alice), 0);
    }

    function test_ZeroLockupAllowsImmediateWithdraw() public {
        StakingVault v = new StakingVault(IERC20(address(stake)), IERC20(address(reward)), owner, DURATION, 0);
        vm.startPrank(alice);
        stake.approve(address(v), 5e18);
        v.stake(5e18);
        v.withdraw(5e18);
        vm.stopPrank();
        assertEq(v.balanceOf(alice), 0);
    }

    // ---------------------------------------------------------------- rewards

    function test_NotifyRewardAmountSetsRate() public {
        _fund(REWARD);
        assertEq(vault.rewardRate(), REWARD / DURATION);
        assertEq(vault.periodFinish(), block.timestamp + DURATION);
        assertEq(vault.outstandingRewards(), REWARD);
        assertEq(reward.balanceOf(address(vault)), REWARD);
        assertEq(vault.getRewardForDuration(), (REWARD / DURATION) * DURATION);
    }

    function test_RevertWhen_NotifyByNonOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.notifyRewardAmount(REWARD);
    }

    function test_RevertWhen_NotifyZero() public {
        vm.prank(owner);
        vm.expectRevert(StakingVault.ZeroAmount.selector);
        vault.notifyRewardAmount(0);
    }

    function test_RevertWhen_NotifyWhilePaused() public {
        vm.prank(owner);
        vault.pause();
        vm.prank(owner);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.notifyRewardAmount(REWARD);
    }

    function test_SingleStakerEarnsFullReward() public {
        _stake(alice, 100e18);
        _fund(REWARD);
        vm.warp(block.timestamp + DURATION);
        assertApproxEqAbs(vault.earned(alice), REWARD, DURATION); // rounding dust < 1 wei/sec
        vm.prank(alice);
        vault.claimReward();
        assertApproxEqAbs(reward.balanceOf(alice), REWARD, DURATION);
        assertEq(vault.earned(alice), 0);
    }

    function test_RewardsSplitProportionally() public {
        _stake(alice, 100e18);
        _stake(bob, 300e18);
        _fund(REWARD);
        vm.warp(block.timestamp + DURATION);
        assertApproxEqRel(vault.earned(alice), REWARD / 4, 1e12);
        assertApproxEqRel(vault.earned(bob), (REWARD * 3) / 4, 1e12);
    }

    function test_LateStakerEarnsOnlyFromJoinTime() public {
        _stake(alice, 100e18);
        _fund(REWARD);
        vm.warp(block.timestamp + DURATION / 2);
        _stake(bob, 100e18);
        vm.warp(block.timestamp + DURATION / 2);
        // Alice: half alone + quarter shared = 3/4; Bob: quarter.
        assertApproxEqRel(vault.earned(alice), (REWARD * 3) / 4, 1e12);
        assertApproxEqRel(vault.earned(bob), REWARD / 4, 1e12);
    }

    function test_NoRewardsAccrueAfterPeriodFinish() public {
        _stake(alice, 100e18);
        _fund(REWARD);
        vm.warp(block.timestamp + DURATION);
        uint256 e = vault.earned(alice);
        vm.warp(block.timestamp + 365 days);
        assertEq(vault.earned(alice), e);
    }

    function test_RewardsAccrueWhileNoStakersAreNotDistributed() public {
        _fund(REWARD);
        vm.warp(block.timestamp + DURATION / 2);
        assertEq(vault.rewardPerToken(), 0);
        _stake(alice, 100e18);
        vm.warp(block.timestamp + DURATION / 2);
        assertApproxEqRel(vault.earned(alice), REWARD / 2, 1e12);
    }

    function test_ClaimPaysAndEmits() public {
        _stake(alice, 100e18);
        _fund(REWARD);
        vm.warp(block.timestamp + 1 days);
        uint256 expected = vault.earned(alice);
        vm.expectEmit(true, false, false, true);
        emit RewardPaid(alice, expected);
        vm.prank(alice);
        vault.claimReward();
        assertEq(reward.balanceOf(alice), expected);
        assertEq(vault.outstandingRewards(), REWARD - expected);
    }

    function test_ClaimWithNothingEarnedIsNoop() public {
        vm.prank(alice);
        vault.claimReward();
        assertEq(reward.balanceOf(alice), 0);
    }

    function test_ClaimWorksWhilePaused() public {
        _stake(alice, 100e18);
        _fund(REWARD);
        vm.prank(owner);
        vault.pause();
        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        vault.claimReward();
        assertGt(reward.balanceOf(alice), 0);
    }

    function test_ExitReturnsPrincipalAndRewards() public {
        _stake(alice, 100e18);
        _fund(REWARD);
        vm.warp(block.timestamp + DURATION);
        vm.prank(alice);
        vault.exit();
        assertEq(vault.balanceOf(alice), 0);
        assertEq(stake.balanceOf(alice), 1_000_000e18);
        assertApproxEqAbs(reward.balanceOf(alice), REWARD, DURATION);
    }

    function test_RevertWhen_ExitDuringLockup() public {
        _stake(alice, 100e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StakingVault.StillLocked.selector, block.timestamp + LOCKUP));
        vault.exit();
    }

    function test_TopUpMidPeriodRollsLeftover() public {
        _stake(alice, 100e18);
        _fund(REWARD);
        vm.warp(block.timestamp + DURATION / 2);
        _fund(REWARD);
        uint256 leftover = (DURATION / 2) * (REWARD / DURATION);
        assertEq(vault.rewardRate(), (REWARD + leftover) / DURATION);
        assertEq(vault.periodFinish(), block.timestamp + DURATION);
        assertEq(vault.outstandingRewards(), 2 * REWARD);
    }

    function test_SharedTokenKeepsPrincipalSeparate() public {
        StakingVault v = new StakingVault(IERC20(address(stake)), IERC20(address(stake)), owner, DURATION, 0);
        stake.mint(owner, REWARD);
        vm.startPrank(owner);
        stake.approve(address(v), REWARD);
        v.notifyRewardAmount(REWARD);
        vm.stopPrank();

        vm.startPrank(alice);
        stake.approve(address(v), 100e18);
        v.stake(100e18);
        vm.stopPrank();

        vm.warp(block.timestamp + DURATION);
        vm.prank(alice);
        v.exit();
        assertApproxEqAbs(stake.balanceOf(alice), 1_000_000e18 + REWARD, DURATION);
        assertEq(v.totalStaked(), 0);
    }

    // ---------------------------------------------------------------- admin

    function test_SetRewardsDuration() public {
        vm.prank(owner);
        vault.setRewardsDuration(14 days);
        assertEq(vault.rewardsDuration(), 14 days);
    }

    function test_RevertWhen_SetRewardsDurationDuringPeriod() public {
        _fund(REWARD);
        vm.prank(owner);
        vm.expectRevert(StakingVault.RewardPeriodActive.selector);
        vault.setRewardsDuration(14 days);
    }

    function test_RevertWhen_SetRewardsDurationZero() public {
        vm.prank(owner);
        vm.expectRevert(StakingVault.ZeroAmount.selector);
        vault.setRewardsDuration(0);
    }

    function test_SetLockupDuration() public {
        vm.prank(owner);
        vault.setLockupDuration(2 days);
        assertEq(vault.lockupDuration(), 2 days);
        _stake(alice, 1e18);
        assertEq(vault.unlockTime(alice), block.timestamp + 2 days);
    }

    function test_UnlockTimeZeroForNeverStaked() public view {
        assertEq(vault.unlockTime(carol), 0);
    }

    function test_PauseUnpause() public {
        vm.startPrank(owner);
        vault.pause();
        assertTrue(vault.paused());
        vault.unpause();
        assertFalse(vault.paused());
        vm.stopPrank();
    }

    function test_RevertWhen_PauseByNonOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.pause();
    }

    function test_TwoStepOwnership() public {
        vm.prank(owner);
        vault.transferOwnership(alice);
        assertEq(vault.owner(), owner);
        vm.prank(alice);
        vault.acceptOwnership();
        assertEq(vault.owner(), alice);
    }

    // ---------------------------------------------------------------- rescue

    function test_RecoverUnrelatedToken() public {
        MockToken stray = new MockToken("Stray", "STR", 6);
        stray.mint(address(vault), 500e6);
        vm.prank(owner);
        vault.recoverERC20(IERC20(address(stray)), owner, 500e6);
        assertEq(stray.balanceOf(owner), 500e6);
    }

    function test_RevertWhen_RecoverPrincipal() public {
        _stake(alice, 100e18);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StakingVault.CannotRecoverPrincipal.selector));
        vault.recoverERC20(IERC20(address(stake)), owner, 1);
    }

    function test_RecoverStrayStakingTokenAbovePrincipal() public {
        _stake(alice, 100e18);
        stake.mint(address(vault), 7e18);
        vm.prank(owner);
        vault.recoverERC20(IERC20(address(stake)), owner, 7e18);
        assertEq(stake.balanceOf(address(vault)), 100e18);
    }

    function test_RevertWhen_RecoverRewardsDuringPeriod() public {
        _fund(REWARD);
        vm.prank(owner);
        vm.expectRevert(StakingVault.RewardPeriodActive.selector);
        vault.recoverERC20(IERC20(address(reward)), owner, 1);
    }

    function test_RecoverExcessRewardAfterPeriodButNotOwedRewards() public {
        _stake(alice, 100e18);
        _fund(REWARD);
        reward.mint(address(vault), 5e18); // stray transfer
        vm.warp(block.timestamp + DURATION + 1);
        uint256 owed = vault.outstandingRewards();
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StakingVault.InsufficientExcess.selector, 6e18, 5e18));
        vault.recoverERC20(IERC20(address(reward)), owner, 6e18);

        vm.prank(owner);
        vault.recoverERC20(IERC20(address(reward)), owner, 5e18);
        assertEq(reward.balanceOf(address(vault)), owed);

        // Alice can still claim everything she is owed.
        vm.prank(alice);
        vault.claimReward();
        assertApproxEqAbs(reward.balanceOf(alice), REWARD, DURATION);
    }

    function test_RevertWhen_RecoverByNonOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.recoverERC20(IERC20(address(stake)), alice, 1);
    }

    function test_RevertWhen_RecoverToZeroAddress() public {
        vm.prank(owner);
        vm.expectRevert(StakingVault.ZeroAddress.selector);
        vault.recoverERC20(IERC20(address(stake)), address(0), 1);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_StakeWithdrawRoundTrip(uint96 amount) public {
        amount = uint96(bound(amount, 1, 1_000_000e18));
        _stake(alice, amount);
        vm.warp(block.timestamp + LOCKUP);
        vm.prank(alice);
        vault.withdraw(amount);
        assertEq(stake.balanceOf(alice), 1_000_000e18);
        assertEq(vault.totalStaked(), 0);
    }

    function testFuzz_RewardsNeverExceedFunded(uint96 a, uint96 b, uint32 dt) public {
        a = uint96(bound(a, 1e18, 1_000_000e18));
        b = uint96(bound(b, 1e18, 1_000_000e18));
        dt = uint32(bound(dt, 1, 30 days));
        _stake(alice, a);
        _stake(bob, b);
        _fund(REWARD);
        vm.warp(block.timestamp + dt);
        assertLe(vault.earned(alice) + vault.earned(bob), REWARD);
    }

    function testFuzz_ProportionalSplit(uint96 a, uint96 b) public {
        a = uint96(bound(a, 1e18, 1_000_000e18));
        b = uint96(bound(b, 1e18, 1_000_000e18));
        _stake(alice, a);
        _stake(bob, b);
        _fund(REWARD);
        vm.warp(block.timestamp + DURATION);
        uint256 ea = vault.earned(alice);
        uint256 eb = vault.earned(bob);
        // ea / eb ~= a / b
        assertApproxEqRel(ea * b, eb * a, 1e12);
    }
}
