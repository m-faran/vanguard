// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {Hooks} from "v4-core/libraries/Hooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/types/BeforeSwapDelta.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";

interface IMsgSender {
    function msgSender() external view returns (address);
}

/// @title TokenLaunchHook - A Uniswap V4 Hook to mitigate bot activity during token launches
contract TokenLaunchHook is BaseHook {
    using LPFeeLibrary for uint24;
    using PoolIdLibrary for PoolKey;

    /*
     * CUSTOM ERRORS
     */
    error PoolNotInitialized();
    error InvalidConstructorParams();
    error DynamicFeeNotEnabled();
    error MustUseDynamicFee();

    /*
     * IMMUTABLE
     */
    uint256 public immutable phase1Duration;
    uint256 public immutable phase2Duration;
    uint256 public immutable phase1LimitBps;
    uint256 public immutable phase2LimitBps;
    uint256 public immutable phase1Cooldown;
    uint256 public immutable phase2Cooldown;
    uint256 public immutable phase1PenaltyBps;
    uint256 public immutable phase2PenaltyBps;

    /*
     * STATE VARIABLES
     */
    struct PoolState {
        uint256 currentPhase;
        uint256 lastPhaseUpdateBlock;
        uint256 launchStartBlock;
        uint256 initialLiquidity;
        mapping(address => uint256) swappedAmount;
        mapping(address => uint256) lastSwapBlock;
        mapping(address => uint256) totalSwaps;
        mapping(address => uint256) penaltyCount;
    }

    mapping(PoolId => PoolState) public poolState;

    /*
     * CONSTRUCTOR
     */
    constructor(
        IPoolManager _poolManager,
        uint256 _phase1Duration,
        uint256 _phase2Duration,
        uint256 _phase1LimitBps,
        uint256 _phase2LimitBps,
        uint256 _phase1Cooldown,
        uint256 _phase2Cooldown,
        uint256 _phase1PenaltyBps,
        uint256 _phase2PenaltyBps
    ) BaseHook(_poolManager) {
        if (_phase1Duration == 0 || _phase2Duration == 0) revert InvalidConstructorParams();
        if (
            _phase1LimitBps > 10000 || _phase2LimitBps > 10000 || _phase1PenaltyBps > 10000 || _phase2PenaltyBps > 10000
        ) revert InvalidConstructorParams();
        
        phase1Duration = _phase1Duration;
        phase2Duration = _phase2Duration;
        phase1LimitBps = _phase1LimitBps;
        phase2LimitBps = _phase2LimitBps;
        phase1Cooldown = _phase1Cooldown;
        phase2Cooldown = _phase2Cooldown;
        phase1PenaltyBps = _phase1PenaltyBps;
        phase2PenaltyBps = _phase2PenaltyBps;
    }

    /*
     * UNISWAP FUNCTIONS
     */
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _afterInitialize(address, PoolKey calldata key, uint160, int24) internal override returns (bytes4) {
        if (!key.fee.isDynamicFee()) {
            revert MustUseDynamicFee();
        }

        PoolState storage S = poolState[key.toId()];

        S.launchStartBlock = block.number;
        uint128 liquidity = StateLibrary.getLiquidity(poolManager, key.toId());
        S.initialLiquidity = uint256(liquidity);
        S.currentPhase = 1;
        S.lastPhaseUpdateBlock = block.number;

        return BaseHook.afterInitialize.selector;
    }

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolState storage S = poolState[key.toId()];

        if (S.launchStartBlock == 0) revert PoolNotInitialized();
        if (S.initialLiquidity == 0) {
            uint128 liquidity = StateLibrary.getLiquidity(poolManager, key.toId());
            S.initialLiquidity = uint256(liquidity);
        }

        uint256 blocksSinceLaunch = block.number - S.launchStartBlock;
        uint256 newPhase;

        if (blocksSinceLaunch <= phase1Duration) {
            newPhase = 1;
        } else if (blocksSinceLaunch <= phase1Duration + phase2Duration) {
            newPhase = 2;
        } else {
            newPhase = 3;
        }

        if (newPhase != S.currentPhase) {
            S.currentPhase = newPhase;
            S.lastPhaseUpdateBlock = block.number;
        }

        if (S.currentPhase == 3) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, LPFeeLibrary.OVERRIDE_FEE_FLAG);
        }

        address realUser;
        try IMsgSender(sender).msgSender() returns (address user) {
            realUser = user;
        } catch {
            revert("Must use compatible router");
        }

        if (S.lastSwapBlock[realUser] < S.lastPhaseUpdateBlock) {
            S.swappedAmount[realUser] = 0;
        }

        uint256 phaseLimitBps = S.currentPhase == 1 ? phase1LimitBps : phase2LimitBps;
        uint256 phaseCooldown = S.currentPhase == 1 ? phase1Cooldown : phase2Cooldown;
        uint256 phasePenaltyBps = S.currentPhase == 1 ? phase1PenaltyBps : phase2PenaltyBps;

        uint256 swapAmount = params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        uint256 maxSwapAmount = (S.initialLiquidity * phaseLimitBps) / 10000;
        bool applyPenalty = false;

        if (S.lastSwapBlock[realUser] > 0) {
            uint256 blocksSinceLastSwap = block.number - S.lastSwapBlock[realUser];
            if (blocksSinceLastSwap < phaseCooldown) {
                applyPenalty = true;
            }
        }

        if (!applyPenalty && S.swappedAmount[realUser] + swapAmount > maxSwapAmount) {
            applyPenalty = true;
        }

        if (params.amountSpecified < 0) {
            S.swappedAmount[realUser] += swapAmount;
            S.lastSwapBlock[realUser] = block.number;
        }

        uint24 feeOverride = 0;
        if (applyPenalty) {
            feeOverride = uint24((phasePenaltyBps * 100));
        }

        return (
            BaseHook.beforeSwap.selector,
            BeforeSwapDeltaLibrary.ZERO_DELTA,
            feeOverride | LPFeeLibrary.OVERRIDE_FEE_FLAG
        );
    }

    function _afterSwap(address sender, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        if (params.amountSpecified > 0) {
            PoolState storage S = poolState[key.toId()];
            
            address realUser;
            try IMsgSender(sender).msgSender() returns (address user) {
                realUser = user;
            } catch {
                revert("Must use compatible router");
            }

            uint256 actualInput = params.zeroForOne ? uint256(int256(-delta.amount0())) : uint256(int256(-delta.amount1()));
            
            S.swappedAmount[realUser] += actualInput;
            S.lastSwapBlock[realUser] = block.number;
        }
        return (BaseHook.afterSwap.selector, 0);
    }

    /*
     * VIEW FUNCTIONS
     */
    function getCurrentPhase(PoolKey calldata key) public view returns (uint256) {
        PoolState storage S = poolState[key.toId()];
        if (S.launchStartBlock == 0) return 0;
        
        uint256 blocksSinceLaunch = block.number - S.launchStartBlock;
        if (blocksSinceLaunch < phase1Duration) {
            return 1;
        } else if (blocksSinceLaunch < phase1Duration + phase2Duration) {
            return 2;
        } else {
            return 3;
        }
    }

    function getUserRemainingLimit(address user, PoolKey calldata key) public view returns (uint256) {
        PoolState storage S = poolState[key.toId()];
        uint256 phase = getCurrentPhase(key);
        if (phase == 3) return type(uint256).max;

        uint256 phaseLimitBps = phase == 1 ? phase1LimitBps : phase2LimitBps;
        
        uint128 currentLiquidity = StateLibrary.getLiquidity(poolManager, key.toId());
        uint256 maxSwapAmount = (uint256(currentLiquidity) * phaseLimitBps) / 10000;
        
        if (S.swappedAmount[user] >= maxSwapAmount) return 0;
        return maxSwapAmount - S.swappedAmount[user];
    }

    function getUserCooldownEnd(address user, PoolKey calldata key) public view returns (uint256) {
        PoolState storage S = poolState[key.toId()];
        uint256 phase = getCurrentPhase(key);
        if (phase == 3) return 0;

        uint256 phaseCooldown = phase == 1 ? phase1Cooldown : phase2Cooldown;
        if (S.lastSwapBlock[user] == 0) return 0;

        uint256 cooldownEnd = S.lastSwapBlock[user] + phaseCooldown;
        if (block.number >= cooldownEnd) return 0;
        return cooldownEnd;
    }

    function getPhaseConfig(uint256 phase)
        public
        view
        returns (uint256 duration, uint256 limitBps, uint256 cooldown, uint256 penaltyBps)
    {
        if (phase == 1) {
            duration = phase1Duration;
            limitBps = phase1LimitBps;
            cooldown = phase1Cooldown;
            penaltyBps = phase1PenaltyBps;
        } else if (phase == 2) {
            duration = phase2Duration;
            limitBps = phase2LimitBps;
            cooldown = phase2Cooldown;
            penaltyBps = phase2PenaltyBps;
        } else {
            duration = 0;
            limitBps = 0;
            cooldown = 0;
            penaltyBps = 0;
        }
    }
}