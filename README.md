# rex_zec

A custom [Superlogical Rex](https://www.superlogical.com/rex) pane built with [RexKit](https://github.com/ZBGC/rexkit) showing live **ZEC** price, multi-timeframe changes, a 7-day sparkline, **Zcash** network activity, recent blocks, and shielded pool metrics.

![Zcash (ZEC) Rex pane overview](screenshots/overview.png)

## Screenshots

### Wide Overview (`120×40`)
![Zcash (ZEC) wide dashboard](screenshots/wide.png)

### Blocks & Mempool (`2`)
![Zcash recent blocks and mempool](screenshots/blocks.png)

### Shielded Pools & Node Clients (`3`)
![Zcash shielded pools breakdown](screenshots/pools.png)

## Features

- **Overview tab (`1`)**: Spot price (USD & BTC), 1h / 24h / 7d / 30d changes, 24h range bar, market cap & 24h volume, 7-day SVG area sparkline, key network metrics, shielded pool bar, and recent blocks preview. Responsive across wide, default, and narrow/phone pane sizes.
- **Blocks tab (`2`)**: Mempool & 24h chain summary plus a live table of the latest 8 blocks (height, age, txs, size, shielded Δ, fee, miner).
- **Pools tab (`3`)**: Total shielded supply, shielded market cap, shielded TX share, lockbox balance, per-pool breakdown (Ironwood, Orchard, Sapling, Sprout) with recent net flows, and node client distribution.
- **Click or keyboard**: Switch tabs with header buttons or `1` / `2` / `3` / `Tab`, refresh immediately with the Refresh button or `r`.
- **Self-contained**: All data-fetching Python (stdlib-only) scripts live inside `block.lua` so `rexkit install` and `rexkit share` work cleanly.
- **Programmatic access**: Query the current state via `rex block call -b <BLOCK_ID> snapshot`.

## Data Sources

- **Market price & 7d sparkline** (every 30s): CoinGecko Markets API with automatic fallback to Kraken Ticker + hourly OHLC.
- **Network stats & recent blocks** (every 45s): Blockchair Zcash stats and blocks endpoints.
- **Shielded pool metrics & node counts** (every 5m): ZecHub public Zcash dataset on GitHub.

## Keybindings & Methods

| Key | Method | Action |
| --- | --- | --- |
| `1` | `overview` | Switch to Overview tab |
| `2` | `blocks` | Switch to Blocks tab |
| `3` | `pools` | Switch to Shielded Pools tab |
| `Tab` | `next_tab` | Cycle tabs |
| `r` | `refresh` | Refresh all data sources immediately |
| — | `snapshot` | Return current market, network, and shielded JSON |

## Usage

### Requirements

- [Superlogical Rex](https://www.superlogical.com/rex) `1.1.0-preview.4` or later
- Python 3 (stdlib only)
- [`rexkit`](https://github.com/zmanian/rexkit) (Perl-free fork of [`ZBGC/rexkit`](https://github.com/ZBGC/rexkit) with safe Rust `plugin-proxy`; `rexkit.lua` v9 in this repo targets `plugin-proxy` for canvas rendering)

```bash
# Validate and test in an isolated hidden Rex server
rexkit check
rexkit try wait:6 picture:preview.png

# Live-reload while editing block.lua
rexkit dev

# Install into your Rex config and open a pane
rexkit install
rex block new -b "$REX_BLOCK" --split right local.rex-zec.block
```
