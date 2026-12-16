// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {PoolKey} from "infinity-core/src/types/PoolKey.sol";
import {PoolId} from "infinity-core/src/types/PoolId.sol";
import {Currency} from "infinity-core/src/types/Currency.sol";
import {BalanceDelta} from "infinity-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "infinity-core/src/types/BeforeSwapDelta.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {LPFeeLibrary} from "infinity-core/src/libraries/LPFeeLibrary.sol";
import {CLPoolParametersHelper} from "infinity-core/src/pool-cl/libraries/CLPoolParametersHelper.sol";
import {CLBaseHook} from "../../lib/infinity-hooks/src/pool-cl/CLBaseHook.sol";
import {ISingletonHookFactory} from "./interfaces/ISingletonHookFactory.sol";
import {AccessControlDefaultAdminRules} from "@openzeppelin/contracts/access/AccessControlDefaultAdminRules.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {Constants} from "../Constants.sol";
import {IMevxExecutor} from "../interfaces/IMevxExecutor.sol";
import {IMevxRouter} from "../interfaces/IMevxRouter.sol";
import {IProfitDistributor} from "../interfaces/IProfitDistributor.sol";
import {IMevxDynamicFeeSource} from "./interfaces/IMevxDynamicFeeSource.sol";
import {IMevxExecutorWithStatus} from "./interfaces/IMevxExecutorWithStatus.sol";

contract HomelanderPancakeInfinitySingletonHook is CLBaseHook, AccessControlDefaultAdminRules {
	using LPFeeLibrary for uint24;
	using CLPoolParametersHelper for bytes32;
	using SafeERC20 for IERC20;

	uint256 public constant MAX_CALL_GAS_BUDGET = 5_000_000;
	// gas the backrun may spend; in hard mode a swap with an arbitrage must bring it
	uint32 public constant DEFAULT_CALL_GAS_BUDGET = 1_000_000;
	uint256 public constant BPS_DENOMINATOR = 10_000;
	// 10%: cap of every LP fee the hook sets (static, per-address and dynamic)
	uint24 public constant MAX_LP_FEE = 100_000;
	// bytes32(uint256(keccak256("homelander.singletonHook.backrun")) - 1): set while runArbitrage runs the executor
	uint256 private constant _BACKRUN_SLOT = 0xe616359ca37d22c995db3bcf994700189c8d1fa1172a1c0593310f2bf012d5c2;

	// granted for one pool as poolRole(role, poolId), or for all pools as the role itself
	bytes32 public constant FEE_MANAGER_ROLE = keccak256("FEE_MANAGER_ROLE");
	bytes32 public constant POOL_ADMIN_ROLE = keccak256("POOL_ADMIN_ROLE");
	bytes32 public constant BACKRUN_SKIP_ROLE = keccak256("BACKRUN_SKIP_ROLE");
	bytes32 public constant HARD_MODE_SKIP_ROLE = keccak256("HARD_MODE_SKIP_ROLE");

	struct PoolConfig {
		bool initialized;
		uint24 staticFee;
		bool dynamicFeeEnabled;
		uint24 dynamicFeeMin;
		uint24 dynamicFeeMax;
		bool hardMode;
		uint16 lpShareBps;
		uint32 callGasBudget;
		uint16 overriddenFeeCount;
		uint16 backrunSkipCount;
		uint16 hardModeSkipCount;
	}

	IMevxExecutor public mevxExecutor;
	IMevxRouter public mevxRouter;
	IProfitDistributor public profitDistributor;

	uint24 public defaultFee;
	uint16 public defaultLpShareBps;
	uint32 public defaultCallGasBudget;
	bool public defaultHardMode;
	uint24 public defaultDynamicFeeMin;
	uint24 public defaultDynamicFeeMax;
	mapping(int24 tickSpacing => uint24 fee) public feeByTickSpacing;

	mapping(bytes32 poolId => PoolConfig) public poolConfig;
	mapping(bytes32 poolId => PoolKey) internal _poolKeys;
	// fee + 1, 0 = no override
	mapping(bytes32 poolId => mapping(address account => uint24 feePlusOne)) public feeOverridePlusOne;
	// swaps sent by these wallets (tx.origin) or through these contracts (pool manager caller) are not backrun
	mapping(bytes32 poolId => mapping(address account => bool)) public backrunSkipped;
	// hard mode never reverts swaps sent by these wallets (tx.origin) or through these contracts (pool manager caller)
	mapping(bytes32 poolId => mapping(address account => bool)) public hardModeSkipped;
	// the same three, for every pool; read on every swap after the pool's own entries
	mapping(address account => uint24 feePlusOne) public feeOverridePlusOneAllPools;
	mapping(address account => bool) public backrunSkippedAllPools;
	mapping(address account => bool) public hardModeSkippedAllPools;

	event ProfitDistributorSet(address oldProfitDistributor, address newProfitDistributor);
	event MevxExecutorSet(address oldMevxExecutor, address newMevxExecutor);
	event MevxRouterSet(address oldMevxRouter, address newMevxRouter);
	event DefaultsSet(uint24 fee, uint16 lpShareBps, uint32 callGasBudget, bool hardMode, uint24 dynamicFeeMin, uint24 dynamicFeeMax);
	event FeeForTickSpacingSet(int24 indexed tickSpacing, uint24 oldFee, uint24 newFee);
	event PoolStaticFeeSet(bytes32 indexed poolId, uint24 fee);
	event PoolDynamicFeeSet(bytes32 indexed poolId, bool enabled, uint24 minFee, uint24 maxFee);
	event FeeOverrideSet(bytes32 indexed poolId, address indexed account, uint24 feePlusOne);
	event BackrunSkipSet(bytes32 indexed poolId, address indexed account, bool skipped);
	event HardModeSkipSet(bytes32 indexed poolId, address indexed account, bool skipped);
	event FeeOverrideSetAllPools(address indexed account, uint24 feePlusOne);
	event BackrunSkipSetAllPools(address indexed account, bool skipped);
	event HardModeSkipSetAllPools(address indexed account, bool skipped);
	event PoolLpShareSet(bytes32 indexed poolId, uint16 lpShareBps);
	event PoolHardModeSet(bytes32 indexed poolId, bool enabled);
	event PoolCallGasBudgetSet(bytes32 indexed poolId, uint32 callGasBudget);
	event ProfitShared(bytes32 indexed poolId, address profitToken, uint256 donatedToLps, uint256 sentToDistributor);
	event BackrunFailed(bytes32 indexed poolId, bool reverted, bool outOfGas);

	struct Parameters {
		ICLPoolManager poolManager;
		address owner;
		address mevxRouter;
		address mevxExecutor;
		address profitDistributor;
		uint24 defaultFee;
		uint16 defaultLpShareBps;
	}

	constructor() CLBaseHook(_parameters().poolManager) AccessControlDefaultAdminRules(0, _parameters().owner) {
		Parameters memory p = _parameters();
		require(p.mevxRouter != address(0), "mevxRouter is zero address");
		require(p.mevxExecutor != address(0), "mevxExecutor is zero address");
		require(p.profitDistributor != address(0), "profitDistributor is zero address");
		require(p.defaultFee <= MAX_LP_FEE, "invalid fee");
		require(p.defaultLpShareBps <= BPS_DENOMINATOR, "lp share too high");

		mevxRouter = IMevxRouter(p.mevxRouter);
		mevxExecutor = IMevxExecutor(p.mevxExecutor);
		profitDistributor = IProfitDistributor(p.profitDistributor);
		defaultFee = p.defaultFee;
		defaultLpShareBps = p.defaultLpShareBps;
		defaultCallGasBudget = DEFAULT_CALL_GAS_BUDGET;
		defaultDynamicFeeMax = MAX_LP_FEE;

		_setFeeForTickSpacing(1, 100);
		_setFeeForTickSpacing(10, 500);
		_setFeeForTickSpacing(50, 2500);
		_setFeeForTickSpacing(60, 3000);
		_setFeeForTickSpacing(200, 10000);
	}

	receive() external payable {}

	function _parameters() private view returns (Parameters memory) {
		return abi.decode(ISingletonHookFactory(msg.sender).parameters(), (Parameters));
	}

	function getHooksRegistrationBitmap() external pure override returns (uint16) {
		return
			_hooksRegistrationBitmapFrom(
				Permissions({
					beforeInitialize: true,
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
				})
			);
	}

	// ──────────────────── Roles ────────────────────

	function poolRole(bytes32 role, bytes32 poolId) public pure returns (bytes32) {
		return keccak256(abi.encode(role, poolId));
	}

	function hasPoolRole(bytes32 role, bytes32 poolId, address account) public view returns (bool) {
		return hasRole(DEFAULT_ADMIN_ROLE, account) || hasRole(role, account) || hasRole(poolRole(role, poolId), account);
	}

	modifier onlyPoolRole(bytes32 role, bytes32 poolId) {
		require(hasPoolRole(role, poolId, msg.sender), "not authorized");
		require(poolConfig[poolId].initialized, "unknown pool");
		_;
	}

	// the role for all pools (the role itself), or the admin
	modifier onlyAllPoolsRole(bytes32 role) {
		require(hasRole(DEFAULT_ADMIN_ROLE, msg.sender) || hasRole(role, msg.sender), "not authorized");
		_;
	}

	// ──────────────────── Admin ────────────────────

	function setProfitDistributor(IProfitDistributor _profitDistributor) external onlyRole(DEFAULT_ADMIN_ROLE) {
		require(address(_profitDistributor) != address(0), "profitDistributor is zero address");
		emit ProfitDistributorSet(address(profitDistributor), address(_profitDistributor));
		profitDistributor = _profitDistributor;
	}

	function setMevxExecutor(IMevxExecutor _mevxExecutor) external onlyRole(DEFAULT_ADMIN_ROLE) {
		require(address(_mevxExecutor) != address(0), "mevxExecutor is zero address");
		emit MevxExecutorSet(address(mevxExecutor), address(_mevxExecutor));
		mevxExecutor = _mevxExecutor;
	}

	function setMevxRouter(IMevxRouter _mevxRouter) external onlyRole(DEFAULT_ADMIN_ROLE) {
		require(address(_mevxRouter) != address(0), "mevxRouter is zero address");
		emit MevxRouterSet(address(mevxRouter), address(_mevxRouter));
		mevxRouter = _mevxRouter;
	}

	function setDefaults(
		uint24 fee,
		uint16 lpShareBps,
		uint32 callGasBudget,
		bool hardMode,
		uint24 dynamicFeeMin,
		uint24 dynamicFeeMax
	) external onlyRole(DEFAULT_ADMIN_ROLE) {
		require(fee <= MAX_LP_FEE, "invalid fee");
		require(lpShareBps <= BPS_DENOMINATOR, "lp share too high");
		require(callGasBudget <= MAX_CALL_GAS_BUDGET, "callGasBudget too high");
		_checkBounds(dynamicFeeMin, dynamicFeeMax);
		defaultFee = fee;
		defaultLpShareBps = lpShareBps;
		defaultCallGasBudget = callGasBudget;
		defaultHardMode = hardMode;
		defaultDynamicFeeMin = dynamicFeeMin;
		defaultDynamicFeeMax = dynamicFeeMax;
		emit DefaultsSet(fee, lpShareBps, callGasBudget, hardMode, dynamicFeeMin, dynamicFeeMax);
	}


	function setFeeForTickSpacing(int24 tickSpacing, uint24 fee) external onlyRole(DEFAULT_ADMIN_ROLE) {
		_setFeeForTickSpacing(tickSpacing, fee);
	}

	function _setFeeForTickSpacing(int24 tickSpacing, uint24 fee) internal {
		require(fee <= MAX_LP_FEE, "invalid fee");
		emit FeeForTickSpacingSet(tickSpacing, feeByTickSpacing[tickSpacing], fee);
		feeByTickSpacing[tickSpacing] = fee;
	}

	function _checkBounds(uint24 minFee, uint24 maxFee) private pure {
		require(minFee <= maxFee && maxFee <= MAX_LP_FEE, "invalid bounds");
	}

	// ──────────────────── Fee manager ────────────────────

	function setPoolFee(bytes32 poolId, uint24 fee) external onlyPoolRole(FEE_MANAGER_ROLE, poolId) {
		require(fee <= MAX_LP_FEE, "invalid fee");
		poolConfig[poolId].staticFee = fee;
		emit PoolStaticFeeSet(poolId, fee);
	}

	function setDynamicFeeEnabled(bytes32 poolId, bool enabled) external onlyPoolRole(FEE_MANAGER_ROLE, poolId) {
		PoolConfig storage c = poolConfig[poolId];
		c.dynamicFeeEnabled = enabled;
		emit PoolDynamicFeeSet(poolId, enabled, c.dynamicFeeMin, c.dynamicFeeMax);
	}

	function setDynamicFeeBounds(bytes32 poolId, uint24 minFee, uint24 maxFee) external onlyPoolRole(FEE_MANAGER_ROLE, poolId) {
		_checkBounds(minFee, maxFee);
		PoolConfig storage c = poolConfig[poolId];
		c.dynamicFeeMin = minFee;
		c.dynamicFeeMax = maxFee;
		emit PoolDynamicFeeSet(poolId, c.dynamicFeeEnabled, minFee, maxFee);
	}

	function setFeeOverride(bytes32 poolId, address account, uint24 feePlusOne) external onlyPoolRole(FEE_MANAGER_ROLE, poolId) {
		require(feePlusOne <= MAX_LP_FEE + 1, "invalid fee");
		PoolConfig storage c = poolConfig[poolId];
		uint24 old = feeOverridePlusOne[poolId][account];
		if (old == 0 && feePlusOne != 0) c.overriddenFeeCount++;
		else if (old != 0 && feePlusOne == 0) c.overriddenFeeCount--;
		feeOverridePlusOne[poolId][account] = feePlusOne;
		emit FeeOverrideSet(poolId, account, feePlusOne);
	}

	function setFeeOverrideAllPools(address account, uint24 feePlusOne) external onlyAllPoolsRole(FEE_MANAGER_ROLE) {
		require(feePlusOne <= MAX_LP_FEE + 1, "invalid fee");
		feeOverridePlusOneAllPools[account] = feePlusOne;
		emit FeeOverrideSetAllPools(account, feePlusOne);
	}

	// ──────────────────── Pool admin ────────────────────

	function setLpShareBps(bytes32 poolId, uint16 lpShareBps) external onlyPoolRole(POOL_ADMIN_ROLE, poolId) {
		require(lpShareBps <= BPS_DENOMINATOR, "lp share too high");
		poolConfig[poolId].lpShareBps = lpShareBps;
		emit PoolLpShareSet(poolId, lpShareBps);
	}

	function setBackrunSkip(bytes32 poolId, address account, bool skipped) external onlyPoolRole(BACKRUN_SKIP_ROLE, poolId) {
		if (backrunSkipped[poolId][account] == skipped) return;
		PoolConfig storage c = poolConfig[poolId];
		if (skipped) c.backrunSkipCount++;
		else c.backrunSkipCount--;
		backrunSkipped[poolId][account] = skipped;
		emit BackrunSkipSet(poolId, account, skipped);
	}

	function setHardModeSkip(bytes32 poolId, address account, bool skipped) external onlyPoolRole(HARD_MODE_SKIP_ROLE, poolId) {
		if (hardModeSkipped[poolId][account] == skipped) return;
		PoolConfig storage c = poolConfig[poolId];
		if (skipped) c.hardModeSkipCount++;
		else c.hardModeSkipCount--;
		hardModeSkipped[poolId][account] = skipped;
		emit HardModeSkipSet(poolId, account, skipped);
	}

	function setBackrunSkipAllPools(address account, bool skipped) external onlyAllPoolsRole(BACKRUN_SKIP_ROLE) {
		backrunSkippedAllPools[account] = skipped;
		emit BackrunSkipSetAllPools(account, skipped);
	}

	function setHardModeSkipAllPools(address account, bool skipped) external onlyAllPoolsRole(HARD_MODE_SKIP_ROLE) {
		hardModeSkippedAllPools[account] = skipped;
		emit HardModeSkipSetAllPools(account, skipped);
	}

	function setHardMode(bytes32 poolId, bool enabled) external onlyPoolRole(POOL_ADMIN_ROLE, poolId) {
		poolConfig[poolId].hardMode = enabled;
		emit PoolHardModeSet(poolId, enabled);
	}

	function setCallGasBudget(bytes32 poolId, uint32 callGasBudget) external onlyPoolRole(POOL_ADMIN_ROLE, poolId) {
		require(callGasBudget <= MAX_CALL_GAS_BUDGET, "callGasBudget too high");
		poolConfig[poolId].callGasBudget = callGasBudget;
		emit PoolCallGasBudgetSet(poolId, callGasBudget);
	}


	// ──────────────────── Views ────────────────────

	function getHardMode(bytes32 poolId) external view returns (bool) {
		return poolConfig[poolId].hardMode;
	}

	function poolKeys(bytes32 poolId) external view returns (PoolKey memory) {
		return _poolKeys[poolId];
	}

	function getFee(
		bytes32 poolId,
		address sender,
		address origin,
		bool zeroForOne,
		int256 amountSpecified
	) public view returns (uint24) {
		if (sender == address(mevxExecutor) && _inBackrun()) return 0;
		PoolConfig memory c = poolConfig[poolId];

		uint24 overrideFee;
		if (c.overriddenFeeCount != 0) {
			overrideFee = feeOverridePlusOne[poolId][origin];
			if (overrideFee == 0) overrideFee = feeOverridePlusOne[poolId][sender];
		}
		if (overrideFee == 0) overrideFee = feeOverridePlusOneAllPools[origin];
		if (overrideFee == 0) overrideFee = feeOverridePlusOneAllPools[sender];
		if (overrideFee != 0) return overrideFee - 1;

		if (c.dynamicFeeEnabled) {
			(bool ok, bytes memory ret) = address(mevxRouter).staticcall{gas: c.callGasBudget}(
				abi.encodeCall(
					IMevxDynamicFeeSource.getDynamicFee,
					(poolId, sender, origin, zeroForOne, amountSpecified, c.staticFee, c.dynamicFeeMin, c.dynamicFeeMax)
				)
			);
			if (ok && ret.length == 32) {
				uint256 fee = abi.decode(ret, (uint256));
				if (fee < c.dynamicFeeMin) return c.dynamicFeeMin;
				if (fee > c.dynamicFeeMax) return c.dynamicFeeMax;
				return uint24(fee);
			}
		}

		return c.staticFee;
	}

	// ──────────────────── Hooks ────────────────────

	function _beforeInitialize(address, PoolKey calldata key, uint160) internal view override returns (bytes4) {
		require(key.fee.isDynamicLPFee(), "static fee not allowed");
		return this.beforeInitialize.selector;
	}

	function _afterInitialize(address, PoolKey calldata key, uint160, int24) internal override returns (bytes4) {
		bytes32 poolId = PoolId.unwrap(key.toId());
		_poolKeys[poolId] = key;

		int24 tickSpacing = key.parameters.getTickSpacing();
		uint24 fee = feeByTickSpacing[tickSpacing];
		uint32 budget = defaultCallGasBudget;
		poolConfig[poolId] = PoolConfig({
			initialized: true,
			staticFee: fee == 0 ? defaultFee : fee,
			dynamicFeeEnabled: false,
			dynamicFeeMin: defaultDynamicFeeMin,
			dynamicFeeMax: defaultDynamicFeeMax,
			hardMode: defaultHardMode,
			lpShareBps: defaultLpShareBps,
			callGasBudget: budget,
			overriddenFeeCount: 0,
			backrunSkipCount: 0,
			hardModeSkipCount: 0
		});

		bytes memory data = abi.encodePacked(
			Currency.unwrap(key.currency0),
			Currency.unwrap(key.currency1),
			address(key.poolManager),
			key.fee,
			tickSpacing,
			address(key.hooks),
			uint16(uint256(key.parameters))
		);
		address(mevxRouter).call{gas: budget}(
			abi.encodeCall(IMevxRouter.initializePoolExternally, (poolId, Constants.PANCAKE_INFINITY_CL_POOL_TYPE, data))
		);

		return this.afterInitialize.selector;
	}

	function _beforeSwap(
		address sender,
		PoolKey calldata key,
		ICLPoolManager.SwapParams calldata params,
		bytes calldata
	) internal view override returns (bytes4, BeforeSwapDelta, uint24) {
		uint24 fee = getFee(PoolId.unwrap(key.toId()), sender, tx.origin, params.zeroForOne, params.amountSpecified);
		return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, LPFeeLibrary.OVERRIDE_FEE_FLAG | fee);
	}

	function _afterSwap(
		address sender,
		PoolKey calldata key,
		ICLPoolManager.SwapParams calldata params,
		BalanceDelta delta,
		bytes calldata
	) internal override returns (bytes4, int128) {
		bytes32 poolId = PoolId.unwrap(key.toId());
		PoolConfig memory c = poolConfig[poolId];

		if (sender == address(mevxExecutor) && _inBackrun()) {
			address(mevxRouter).call{gas: c.callGasBudget}(
				abi.encodeCall(IMevxRouter.initialArbCheck, (poolId, !params.zeroForOne))
			);
			return (this.afterSwap.selector, 0);
		}

		if (_listed(backrunSkipped, backrunSkippedAllPools, c.backrunSkipCount, poolId, sender)) return (this.afterSwap.selector, 0);

		// a currency the caller synced and has not settled yet would be consumed or reset by the settlements of the
		// backrun and the donation: what was paid is settled to the hook here (an unpaid sync is just reset) and the
		// currency is synced again with the same unsettled amount after.
		// Both run outside runArbitrage, so a failure of the synced token reverts the swap instead of skipping the backrun
		(Currency synced, uint256 syncedPaid) = _settleCallerSync();
		uint256 gasBefore = gasleft();
		bool shortOfBudget = gasBefore - gasBefore / 64 < c.callGasBudget;
		bool insufficientGas = c.hardMode && shortOfBudget && !_hardModeSkipped(c, poolId, sender);
		(bool success, bytes memory ret) = address(this).call{gas: c.callGasBudget}(
			abi.encodeCall(this.runArbitrage, (poolId, params.zeroForOne, -delta.amount0(), -delta.amount1(), sender, insufficientGas))
		);
		_resyncCallerSync(synced, syncedPaid);

		if (!success) {
			if (insufficientGas) revert("Insufficient gas for afterSwap hook");
			emit BackrunFailed(poolId, true, shortOfBudget);
		} else if (abi.decode(ret, (bool))) {
			emit BackrunFailed(poolId, false, shortOfBudget);
		}

		return (this.afterSwap.selector, 0);
	}

	// ──────────────────── Arbitrage + LP share ────────────────────

	function runArbitrage(
		bytes32 poolId,
		bool zeroForOne,
		int128 negAmount0,
		int128 negAmount1,
		address sender,
		bool insufficientGas
	) external returns (bool failed) {
		require(msg.sender == address(this), "self only");
		IMevxRouter router = mevxRouter;

		(bool successInitialArbCheck, bytes memory returnDataInitialArbCheck) = address(router).call(
			abi.encodeCall(IMevxRouter.initialArbCheck, (poolId, !zeroForOne))
		);
		if (!successInitialArbCheck || returnDataInitialArbCheck.length != 64) {
			if (insufficientGas) revert("Insufficient gas for afterSwap hook");
			return false;
		}

		(bool isArbPossible, bytes16 arbData) = abi.decode(returnDataInitialArbCheck, (bool, bytes16));
		if (!isArbPossible) return false;
		if (insufficientGas) revert("Insufficient gas for afterSwap hook");

		address profitToken;
		address[] memory pools;
		uint256 amountIn;
		bytes memory encodedRoute;
		{
			(bool success, bytes memory returnData) = address(router).call(
				abi.encodeCall(IMevxRouter.constructArbitrageRoute, (poolId, zeroForOne, arbData, negAmount0, negAmount1))
			);
			if (!success || returnData.length < 224) return true;
			(isArbPossible, profitToken, pools, amountIn, encodedRoute) = abi.decode(
				returnData,
				(bool, address, address[], uint256, bytes)
			);
		}
		if (!isArbPossible) return false;

		uint256 balanceBefore = _selfBalance(profitToken);
		// a backrun nested in another one (a swap on a pool of this hook made by third-party code inside the route) must
		// hand the outer backrun its flag back
		bool outerBackrun = _inBackrun();
		_setBackrun(true);
		try IMevxExecutorWithStatus(address(mevxExecutor)).executeRouteWithStatus(encodedRoute, pools, amountIn, profitToken, address(this)) returns (
			bool executed,
			uint8
		) {
			_setBackrun(outerBackrun);
			if (!executed) return true;
		} catch {
			_setBackrun(outerBackrun);
			return true;
		}

		uint256 profit = _selfBalance(profitToken) - balanceBefore;
		if (profit == 0) return false;

		uint256 lpAmount = (profit * poolConfig[poolId].lpShareBps) / BPS_DENOMINATOR;
		uint256 donated = lpAmount == 0 ? 0 : _donateToPool(poolId, profitToken, lpAmount);

		uint256 rest = profit - donated;
		if (rest > 0) {
			IProfitDistributor profitDistributor_ = profitDistributor;
			if (profitToken == address(0)) {
				(bool sent, ) = address(profitDistributor_).call{value: rest}("");
				require(sent, "native transfer failed");
			} else {
				IERC20(profitToken).safeTransfer(address(profitDistributor_), rest);
			}
			try profitDistributor_.distributeProfit(poolId, profitToken, sender) {} catch {}
		}

		emit ProfitShared(poolId, profitToken, donated, rest);
	}

	function _settleCallerSync() private returns (Currency currency, uint256 paid) {
		uint256 reserve;
		(currency, reserve) = vault.getVaultReserve();
		if (currency.isNative()) return (currency, 0);
		if (currency.balanceOf(address(vault)) > reserve) paid = vault.settle();
		else vault.sync(Currency.wrap(address(0)));
	}

	function _resyncCallerSync(Currency currency, uint256 paid) private {
		if (currency.isNative()) return;
		if (paid != 0) vault.take(currency, address(this), paid);
		vault.sync(currency);
		if (paid != 0) IERC20(Currency.unwrap(currency)).safeTransfer(address(vault), paid);
	}

	function _donateToPool(bytes32 poolId, address profitToken, uint256 amount) internal returns (uint256) {
		PoolKey memory key = _poolKeys[poolId];
		bool isCurrency0 = Currency.unwrap(key.currency0) == profitToken;
		if (!isCurrency0 && Currency.unwrap(key.currency1) != profitToken) {
			return 0;
		}
		try this.donateAndSettle(key, isCurrency0 ? amount : 0, isCurrency0 ? 0 : amount) {
			return amount;
		} catch {
			return 0;
		}
	}

	function donateAndSettle(PoolKey calldata key, uint256 amount0, uint256 amount1) external {
		require(msg.sender == address(this), "self only");
		poolManager.donate(key, amount0, amount1, "");

		Currency currency = amount0 > 0 ? key.currency0 : key.currency1;
		uint256 amount = amount0 > 0 ? amount0 : amount1;
		if (currency.isNative()) {
			vault.settle{value: amount}();
		} else {
			vault.sync(currency);
			IERC20(Currency.unwrap(currency)).safeTransfer(address(vault), amount);
			require(vault.settle() == amount, "settle mismatch");
		}
	}

	function _hardModeSkipped(PoolConfig memory c, bytes32 poolId, address sender) internal view returns (bool) {
		return _listed(hardModeSkipped, hardModeSkippedAllPools, c.hardModeSkipCount, poolId, sender);
	}

	/// the wallet (tx.origin) or the pool manager caller is on the pool's list (read when the pool has entries) or on
	/// the list for all pools (always read)
	function _listed(
		mapping(bytes32 => mapping(address => bool)) storage list,
		mapping(address => bool) storage listAllPools,
		uint16 poolCount,
		bytes32 poolId,
		address sender
	) internal view returns (bool) {
		if (poolCount != 0 && (list[poolId][tx.origin] || list[poolId][sender])) return true;
		return listAllPools[tx.origin] || listAllPools[sender];
	}

	function _inBackrun() internal view returns (bool active) {
		assembly {
			active := tload(_BACKRUN_SLOT)
		}
	}

	function _setBackrun(bool active) private {
		assembly {
			tstore(_BACKRUN_SLOT, active)
		}
	}

	function _selfBalance(address token) internal view returns (uint256) {
		return token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
	}
}
