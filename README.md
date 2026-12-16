# Tickerpress contracts

The smart contracts behind [Tickerpress](https://tickerpress.app), the first ETF launchpad on Robinhood Chain.

An ETF here is one ERC-20 token backed by a fixed mix of Robinhood stock tokens held in a vault. Anyone can press one: pick two to eight stock tokens, set weights that add to 100, set a creator fee. Anyone can mint it with the stock tokens inside it and redeem back to the same stock tokens.

These contracts have not been audited. Read them before you use them.

## Contracts

| Contract | What it does |
| --- | --- |
| `BasketVault` | One vault holds the stock tokens for every ETF, with separate books per ETF. `createBasket`, `mint`, `redeem`, `claim`. |
| `BasketToken` | The ERC-20 (18 decimals) for each ETF. Only the vault can mint or burn it. |
| `BasketRouter` | Mint with, or redeem to, a single token through an allowlisted DEX router. No swap route is set on Robinhood Chain today, so this path is not in use. |
| `BasketLens` | Read only: Chainlink prices, net asset value, and turning weights into units when an ETF is pressed. |
| `SocialLauncher` | Lets the Telegram bot press an ETF for a social account and holds its creator fee until that account links a wallet. |

## How it works

- Mint and redeem are in kind, so neither depends on a price oracle. The lens uses Chainlink feeds for display and to work out units at press time.
- `units[i]` is the raw amount of asset `i` behind one whole share (1e18). The mix is fixed when the ETF is pressed. There is no rebalancing.
- A new ETF starts at $10 a share.
- Mint rounds up and redeem rounds down, so the vault always covers every share in circulation. The fuzz tests check this.
- The owner can pause minting. Redeem and claim cannot be paused.
- Fees: protocol 0.10%, creator fee set per ETF, at most 1.00%. Both are taken on mint and on redeem. Pressing costs 0.001 ETH.
- Tickers are unique, ignoring case. The ticker of every allowlisted stock token is reserved.

## Deployment

Robinhood Chain, chain id 4663. Full list in [`deployments/robinhood.json`](deployments/robinhood.json).

| | Address |
| --- | --- |
| Vault | `0xe1c56585ae02b4b86c6c734ea3dad8d378473061` |
| Router | `0x8d33fc2c434b57b16f9068db871349ec8e294e39` |
| Lens | `0x8bd91700ec069e72319f2e7da870c44a56f3fcfb` |
| Launcher | `0x32fe2b5f5865ffd12d64491adc2bcdd749c37feb` |

## $PRESS

$PRESS is the Tickerpress token. It is live on Robinhood Chain, launched on the Pons launchpad, with a supply of 1,000,000,000.

- Contract: `0x6863EEC35a5765CF197ddDb9Da6695c68Be42947`
- Trade: https://ponsfamily.com/launchpad/0x6863eec35a5765cf197dddb9da6695c68be42947

Other tokens use the same ticker. Check the address.

## Build and test

Needs [Foundry](https://github.com/foundry-rs/foundry).

```bash
forge install foundry-rs/forge-std@v1.18.0 OpenZeppelin/openzeppelin-contracts@v5.7.0
forge test
```

The fork tests are skipped unless `ROBINHOOD_FORK_RPC` is set.

## Links

- Site: https://tickerpress.app
- Docs: https://tickerpress.app/#docs
- Telegram bot: https://t.me/tickerpress_bot
- X: https://x.com/TickerPressApp
