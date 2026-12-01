# Curve Gauge Lister

Lets anyone add a Curve gauge to the GaugeController without a per-gauge DAO vote, by pre-funding 10,000 crvUSD of vote incentives for it.

The fee is not spent at once. It is paid out to Votium and VoteMarket in four weekly tranches, so the DAO always has a week to kill a bad gauge before any of its fee is spent. If a gauge is killed, whatever is still held goes to veCRV holders through the crvUSD FeeDistributor.

Not deployed.

## How it works

| Call | Who | What it does |
| --- | --- | --- |
| `list(gauge)` | anyone | Takes 10,000 crvUSD and adds the gauge to the controller as type 0 at zero weight. The gauge must pass the DAO's GaugeValidator, report `is_killed() == false`, and be new to the controller. |
| `settle(gauge)` | anyone | Pays every matured tranche (2,500 crvUSD per week since listing) to Votium and VoteMarket. If the gauge is killed, or 12 weeks have passed since listing, sends the remainder to the FeeDistributor instead. |
| `pending(gauge)` | view | The amount due for release or forfeiture. Settlement also depends on the receiving contracts being available. |

`settle` is payable: VoteMarket campaigns are created on Arbitrum through a bridge, and the caller pays its fee in ETH. Unused ETH comes straight back, so over-sending is safe. The fee was under 0.002 ETH at the pinned test block.

The lister has no owner, no settings and no pause. Its fee, schedule, venues and split are fixed at deployment.

## Contracts

- `contracts/CurveGaugeLister.sol`: the fee escrow described above.
- `contracts/GaugeControllerAdmin.sol`: a router that becomes the GaugeController's admin, because the controller only lets its admin add gauges. The DAO keeps every admin power by sending calls through `execute(bytes)`. Contracts it approves with `setAdder` can call `addGauge(gauge)`, which only ever adds a type 0 gauge with no weight.
- `contracts/Interfaces.sol`: the parts of each mainnet dependency the two contracts call.

## Deployment

1. Deploy `GaugeControllerAdmin(controller, dao)`.
2. Deploy `CurveGaugeLister` with the addresses below, the Votium share in basis points, and a campaign manager.
3. One DAO vote: `controller.commit_transfer_ownership(router)`, `controller.apply_transfer_ownership()`, `router.setAdder(lister, true)`.

From then on, DAO votes that administer the controller send their calldata through `router.execute`.

To stop new listings, the DAO calls `router.setAdder(lister, false)`; existing listings still settle. To remove the router, the DAO sends `commit_transfer_ownership` and `apply_transfer_ownership` through `execute`.

| Dependency | Mainnet address |
| --- | --- |
| GaugeController | `0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB` |
| Curve DAO | `0x40907540d8a6C65c637785e8f8B742ae6b0b9968` |
| crvUSD | `0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E` |
| crvUSD FeeDistributor | `0xD16d5eC345Dd86Fb63C6a9C43c517210F1027914` |
| GaugeValidator | `0x888888c34a46d0b2A34e9204e5273208E670e784` |
| Votium | `0x63942E31E98f1833A234077f47880A66136a2D1e` |
| VoteMarket CampaignRemoteManager | `0x53aD4Cd1F1e52DD02aa9FC4A8250A1b74F351CA2` |
| VoteMarket (Arbitrum) | `0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9` |

The campaign manager is the Arbitrum address that manages the VoteMarket campaigns and can reclaim rewards they do not spend. It should be one the DAO controls on Arbitrum. The fork tests pass the mainnet DAO address only as a placeholder.

## Things to know

- The validator decides what can be listed. It is owned by the DAO and its policies can change. Passing it says a gauge came from a trusted factory, not that its pool is safe.
- After listing, a kill only counts if someone successfully settles while the gauge is killed.
- If an incentive venue is down, the fee stays in escrow. At week 12, the remainder becomes due to the FeeDistributor.
- Forfeiture requires a live crvUSD FeeDistributor with public checkpoints enabled. Its allocator covers 20 weekly buckets starting with the week of its last checkpoint. If that window has elapsed, the fee stays in escrow until the distributor is checkpointed and someone retries settlement. A permanently killed distributor leaves the fee in escrow.
- Settlement checkpoints the forfeiture immediately when eligible. During the distributor's one-day cooldown, it transfers the crvUSD for allocation at the next checkpoint. That checkpoint still needs to happen within the allocator's window.
- VoteMarket delivery is asynchronous. A successful `settle` means the reward was bridged, not that the campaign is live on Arbitrum.
- Votium takes its platform fee out of each deposit.

## Tests

No dependencies to install.

```sh
forge test
FOUNDRY_PROFILE=fork forge test
```

The first runs the unit tests against mocks. The second runs the whole system against the real mainnet contracts at a pinned block and needs `MAINNET_RPC_URL` set to an archive node.
