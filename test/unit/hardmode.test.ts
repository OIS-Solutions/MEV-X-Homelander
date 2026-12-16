import {ethers, network} from 'hardhat';
import {expect} from 'chai';
import {loadFixture} from '@nomicfoundation/hardhat-network-helpers';
import {DEXES} from '../shared/dexes';
import {ExecutorMode, RouterMode, Stack, armArbitrage, createPool, events, fixtureFor, revertData, swap} from '../shared/stack';

const BUDGET = 2_000_000;
const AMOUNT = 10n ** 15n;

for (const dex of DEXES) {
	describe(`${dex.hookName}: hard mode`, () => {
		const setup = () => loadFixture(fixtureFor(dex));

		/// pool with an armed arbitrage and a 2M gas budget; `base` = gas of the same swap without a backrun
		async function prepare(s: Stack, opts: {hard: boolean; router?: RouterMode; executor?: ExecutorMode}) {
			const pool = await createPool(s, 10);
			const snapshot = await network.provider.send('evm_snapshot', []);
			const base = Number((await swap(s, pool, true, {amount: AMOUNT})).gasUsed);
			await network.provider.send('evm_revert', [snapshot]);
			await armArbitrage(s, pool, true, {mode: opts.executor});
			await (await s.mevxRouter.setModes(RouterMode.Normal, RouterMode.Normal, opts.router ?? RouterMode.Normal)).wait();
			await (await s.hook.setCallGasBudget(pool.poolId, BUDGET)).wait();
			await (await s.hook.setHardMode(pool.poolId, opts.hard)).wait();
			return {pool, base};
		}

		/// outcome of the user swap with gasLimit = base + share of the budget
		async function outcome(s: Stack, pool: any, base: number, share: number): Promise<'revert' | 'backrun' | 'noBackrun'> {
			const snapshot = await network.provider.send('evm_snapshot', []);
			try {
				const r = await swap(s, pool, true, {amount: AMOUNT, gasLimit: Math.floor(base + BUDGET * share)});
				return events(s.hook, r, 'ProfitShared').length ? 'backrun' : 'noBackrun';
			} catch (e: any) {
				// the pool manager wraps the hook's revert reason
				expect(String(e.data ?? e.error?.data ?? '')).to.include(revertData('Insufficient gas for afterSwap hook'));
				return 'revert';
			} finally {
				await network.provider.send('evm_revert', [snapshot]);
			}
		}

		it('backruns as in soft mode when the transaction has the gas', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true});
			for (const share of [1.05, 1.5, 3]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('backrun');
		});

		it('with an arbitrage, a swap short of the budget reverts even though the backrun would have fit in its gas', async () => {
			// the gas check comes before the route and the executor: the budget is what a swap with an arbitrage must bring
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true});
			for (const share of [0.3, 0.6, 0.9, 0.99]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('revert');
			await (await s.hook.setHardMode(pool.poolId, false)).wait();
			expect(await outcome(s, pool, base, 0.6)).to.equal('backrun'); // soft mode: the same swap is backrun
		});

		for (const [what, mode] of [
			['reverts', RouterMode.Revert],
			['burns its gas', RouterMode.BurnGas],
		] as const)
			it(`the price check ${what}: a swap short of the budget reverts, a swap with the budget goes through as "no arbitrage"`, async () => {
				const s = await setup();
				const {pool, base} = await prepare(s, {hard: true});
				await (await s.mevxRouter.setModes(RouterMode.Normal, mode, RouterMode.Normal)).wait();
				for (const share of [0.3, 0.6, 0.99]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('revert');
				for (const share of [1.05, 1.5]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('noBackrun');
				await (await s.hook.setHardMode(pool.poolId, false)).wait();
				expect(await outcome(s, pool, base, 0.6)).to.equal('noBackrun'); // soft mode: "no arbitrage" whatever the gas
			});

		it('without an arbitrage, a swap short of the budget goes through', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true});
			await (await s.mevxRouter.setArbitrage(false, '0x00000000000000000000000000000000', ethers.ZeroAddress, 0, '0x')).wait();
			for (const share of [0.05, 0.3]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('noBackrun');
			expect(await s.mevxRouter.constructCalls()).to.equal(0n);
		});

		it('a backrun that burns its gas because the transaction left it short of its budget reverts the swap', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true, router: RouterMode.BurnGas});
			for (const share of [0.3, 0.6, 0.9, 1.0]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('revert');
		});

		it('an executor that burns its gas short of the budget reverts the swap too', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true, executor: ExecutorMode.BurnGas});
			expect(await outcome(s, pool, base, 0.6)).to.equal('revert');
		});

		it('a backrun that burns its whole budget with the budget available does not revert the swap', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true, router: RouterMode.BurnGas});
			for (const share of [1.1, 1.5, 3]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('noBackrun');
		});

		it('a backrun that fails for another reason reverts the swap only while the transaction is short of the budget', async () => {
			// hard mode judges by the gas the transaction brought, not by why the backrun failed: with the budget available
			// the swap always goes through
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true, router: RouterMode.Revert});
			for (const share of [0.05, 0.3, 0.6, 1.0]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('revert');
			for (const share of [1.1, 1.5, 3]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('noBackrun');
		});

		it('soft mode: the same short swaps go through without the backrun', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: false, router: RouterMode.BurnGas});
			for (const share of [0.6, 0.9, 1.0, 1.5]) expect(await outcome(s, pool, base, share), `${share}`).to.equal('noBackrun');
		});

		it('hard mode does not apply to swaps whose wallet (tx.origin) or router (pool manager caller) is on the hard mode skip list', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true, router: RouterMode.BurnGas});
			await expect(s.hook.setHardModeSkip(pool.poolId, s.deployer.address, true)).to.emit(s.hook, 'HardModeSkipSet').withArgs(pool.poolId, s.deployer.address, true);
			expect(await outcome(s, pool, base, 0.6)).to.equal('noBackrun'); // the deployer sends the swap
			await (await s.hook.setHardModeSkip(pool.poolId, s.deployer.address, false)).wait();
			expect(await outcome(s, pool, base, 0.6)).to.equal('revert');
			await (await s.hook.setHardModeSkip(pool.poolId, s.testRouter.target, true)).wait();
			expect(await outcome(s, pool, base, 0.6)).to.equal('noBackrun');
		});

		it('the hard mode skip list for all pools covers this pool too', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: true, router: RouterMode.BurnGas});
			await expect(s.hook.setHardModeSkipAllPools(s.testRouter.target, true)).to.emit(s.hook, 'HardModeSkipSetAllPools').withArgs(s.testRouter.target, true);
			expect(await outcome(s, pool, base, 0.6)).to.equal('noBackrun');
			await (await s.hook.setHardModeSkipAllPools(s.testRouter.target, false)).wait();
			expect(await outcome(s, pool, base, 0.6)).to.equal('revert');
			await (await s.hook.setHardModeSkipAllPools(s.deployer.address, true)).wait(); // the deployer sends the swap
			expect(await outcome(s, pool, base, 0.6)).to.equal('noBackrun');
			expect((await s.hook.poolConfig(pool.poolId)).hardModeSkipCount).to.equal(0n);
		});

		it('BackrunFailed reports an out of gas the transaction caused, in soft mode where the swap goes through', async () => {
			const s = await setup();
			const {pool, base} = await prepare(s, {hard: false, executor: ExecutorMode.BurnGas});
			const short = await swap(s, pool, true, {amount: AMOUNT, gasLimit: Math.floor(base + BUDGET * 0.6)});
			const [e] = events(s.hook, short, 'BackrunFailed');
			expect([e.args.poolId, e.args.outOfGas]).to.deep.equal([pool.poolId, true]);
			const enough = await swap(s, pool, true, {amount: AMOUNT, gasLimit: Math.floor(base + BUDGET * 1.5)});
			expect(events(s.hook, enough, 'BackrunFailed').map((x) => x.args.outOfGas)).to.deep.equal([false]);
		});

		it('a reverting backrun is reported as reverted', async () => {
			const s = await setup();
			const {pool} = await prepare(s, {hard: true});
			// native profit to a distributor that rejects native currency: runArbitrage reverts on "native transfer failed"
			await armArbitrage(s, pool, true, {profitToken: ethers.ZeroAddress});
			await (await s.hook.setProfitDistributor(s.token0.target)).wait();
			const r = await swap(s, pool, true, {amount: AMOUNT});
			expect(events(s.hook, r, 'BackrunFailed').map((e) => [...e.args])).to.deep.equal([[pool.poolId, true, false]]);
		});
	});
}
