import {ethers, network} from 'hardhat';
import {expect} from 'chai';
import {loadFixture} from '@nomicfoundation/hardhat-network-helpers';
import {DEXES} from '../shared/dexes';
import {ExecutorMode, RouterMode, Stack, armArbitrage, createPool, events, fixtureFor} from '../shared/stack';

const AMOUNT = 10n ** 15n;

/// hard mode: with an arbitrage, eth_estimateGas must land on swap + budget, that gas must execute the backrun, and the
/// same gas must still go through when the backrun fails at execution time
for (const dex of DEXES) {
	describe(`${dex.hookName}: eth_estimateGas in hard mode`, () => {
		const setup = () => loadFixture(fixtureFor(dex));

		async function pool(s: Stack, opts: {hard: boolean; budget: number; router?: RouterMode; executor?: ExecutorMode; arb?: boolean}) {
			const p = await createPool(s, 10);
			if (opts.arb !== false) await armArbitrage(s, p, true, {mode: opts.executor});
			await (await s.mevxRouter.setModes(RouterMode.Normal, RouterMode.Normal, opts.router ?? RouterMode.Normal)).wait();
			await (await s.hook.setCallGasBudget(p.poolId, opts.budget)).wait();
			await (await s.hook.setHardMode(p.poolId, opts.hard)).wait();
			return p;
		}

		const estimate = async (s: Stack, p: any) => Number(await (s.testRouter as any).swap.estimateGas(p.key, true, AMOUNT));

		/// gas of the same swap with the backrun switched off (soft mode, no arbitrage)
		async function plainSwapGas(s: Stack, p: any) {
			const snapshot = await network.provider.send('evm_snapshot', []);
			await (await s.hook.setHardMode(p.poolId, false)).wait();
			await (await s.mevxRouter.setArbitrage(false, '0x00000000000000000000000000000000', ethers.ZeroAddress, 0, '0x')).wait();
			const g = await estimate(s, p);
			await network.provider.send('evm_revert', [snapshot]);
			return g;
		}

		/// outcome of the swap at exactly `gasLimit`, state rolled back afterwards
		async function at(s: Stack, p: any, gasLimit: number): Promise<'revert' | 'backrun' | 'noBackrun'> {
			const snapshot = await network.provider.send('evm_snapshot', []);
			try {
				const r = await (await (s.testRouter as any).swap(p.key, true, AMOUNT, {gasLimit})).wait();
				return events(s.hook, r, 'ProfitShared').length ? 'backrun' : 'noBackrun';
			} catch {
				return 'revert';
			} finally {
				await network.provider.send('evm_revert', [snapshot]);
			}
		}

		for (const budget of [700_000, 1_000_000, 1_500_000, 2_000_000, 3_000_000])
			it(`budget ${budget.toLocaleString('en')}: the estimate is swap + budget, executes the backrun, 2% less reverts`, async () => {
				const s = await setup();
				const p = await pool(s, {hard: true, budget});
				const g = await estimate(s, p);
				const plain = await plainSwapGas(s, p);
				console.log(`      budget ${budget}: estimate ${g}, plain swap ${plain}, estimate - plain = ${g - plain}`);
				expect(await at(s, p, g)).to.equal('backrun');
				expect(await at(s, p, Math.floor(g * 0.98))).to.equal('revert');
				for (const k of [1.05, 1.5]) expect(await at(s, p, Math.floor(g * k)), `${k}x`).to.equal('backrun');
				// the budget is in the estimate: the hook must see 63/64 of its gas >= budget at the check (the plain swap
				// still spends some gas after that point, so the difference is a little below budget * 64/63)
				expect(g - plain).to.be.greaterThan(budget * 0.9);
				expect(g - plain).to.be.lessThan(budget * 1.1);
			});

		for (const [what, breakIt] of [
			['the executor reports the route as not executed', (s: Stack, p: any) => armArbitrage(s, p, true, {mode: ExecutorMode.NotExecuted})],
			['the executor reverts', (s: Stack, p: any) => armArbitrage(s, p, true, {mode: ExecutorMode.Revert})],
			['the executor burns the whole budget', (s: Stack, p: any) => armArbitrage(s, p, true, {mode: ExecutorMode.BurnGas})],
			['route construction reverts', (s: Stack, p: any) => s.mevxRouter.setModes(RouterMode.Normal, RouterMode.Normal, RouterMode.Revert).then((t: any) => t.wait())],
			['the arbitrage is gone', (s: Stack, p: any) => s.mevxRouter.setArbitrage(false, '0x00000000000000000000000000000000', ethers.ZeroAddress, 0, '0x').then((t: any) => t.wait())],
		] as const)
			it(`estimated with a working backrun, then ${what} at execution: the swap goes through at the estimate`, async () => {
				const s = await setup();
				const p = await pool(s, {hard: true, budget: 1_500_000});
				const g = await estimate(s, p);
				expect(await at(s, p, g)).to.equal('backrun');
				await breakIt(s, p); // the state changes between the estimate and the inclusion
				expect(await at(s, p, g)).to.equal('noBackrun');
			});

		it('estimated with a working backrun, then the gas price of the route grows: the swap still goes through at the estimate (budget available)', async () => {
			const s = await setup();
			const p = await pool(s, {hard: true, budget: 1_500_000});
			const g = await estimate(s, p);
			// a route that is far more expensive than at the estimate: the backrun burns its budget, the swap is not reverted
			await armArbitrage(s, p, true, {mode: ExecutorMode.BurnGas});
			expect(await at(s, p, g)).to.equal('noBackrun');
		});

		it('a backrun that fails at the estimate too: the estimate is swap + budget and the swap goes through without a backrun', async () => {
			const s = await setup();
			const p = await pool(s, {hard: true, budget: 1_000_000, router: RouterMode.Revert});
			const g = await estimate(s, p);
			const plain = await plainSwapGas(s, p);
			console.log(`      route construction reverts: estimate ${g}, plain swap ${plain}`);
			expect(await at(s, p, g)).to.equal('noBackrun');
			expect(await at(s, p, Math.floor(g * 0.98))).to.equal('revert');
			expect(g - plain).to.be.greaterThan(900_000);
		});

		it('no arbitrage: the estimate is a plain swap and any gas above it goes through', async () => {
			const s = await setup();
			const p = await pool(s, {hard: true, budget: 2_000_000, arb: false});
			const g = await estimate(s, p);
			console.log(`      no arbitrage: estimate ${g}`);
			expect(await at(s, p, g)).to.equal('noBackrun');
			expect(g).to.be.lessThan(400_000);
		});

		it('for comparison, soft mode: the estimate is below the budget and depends on the backrun outcome', async () => {
			const s = await setup();
			const p = await pool(s, {hard: false, budget: 2_000_000});
			const g = await estimate(s, p);
			console.log(`      soft mode: estimate ${g}: ${await at(s, p, g)}`);
			expect(g).to.be.lessThan(2_000_000);
		});
	});
}
