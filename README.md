# vUSD PSM Swap

[![CI](https://github.com/edumar111/vusd-psm-swap/actions/workflows/test.yml/badge.svg)](https://github.com/edumar111/vusd-psm-swap/actions/workflows/test.yml)

A **Peg Stability Module (PSM)** for **vUSD**, the stablecoin of [CollateralVault](https://github.com/edumar111/collateralVault) on **Arbitrum One**: swap vUSD and USDC (or USD₮0) at **exactly 1:1** minus a small fee, from reserves provided by the protocol treasury. This is the mechanism MakerDAO uses to hold DAI at $1.

> **Unaudited demo.** Extensively tested (unit, fuzz, invariant, mutation and symbolic testing, plus fork tests against Arbitrum One) but not externally audited.

## Deployment (Arbitrum One)

| Contract | Address |
|---|---|
| **VusdPsm** | [`0xF217783704cB00D3689Ea815a5923c72dd9Dd0DC`](https://arbiscan.io/address/0xF217783704cB00D3689Ea815a5923c72dd9Dd0DC#code) |
| vUSD | [`0xA07E235ed334e7ac3B1B1950496A6A45b68f780f`](https://arbiscan.io/address/0xA07E235ed334e7ac3B1B1950496A6A45b68f780f#code) |
| USDC (native, the gem) | [`0xaf88d065e77c8cC2239327C5EDb3A432268e5831`](https://arbiscan.io/address/0xaf88d065e77c8cC2239327C5EDb3A432268e5831) |
| **Owner** (2-of-3 Safe) | [`0x14aAD59c9451e179fbe1c9537655E6157424b051`](https://arbiscan.io/address/0x14aAD59c9451e179fbe1c9537655E6157424b051) |

Verified on Arbiscan; the on-chain bytecode matches this repository's build. Ownership was transferred to the Safe in two steps and accepted. Initial settings: fees 0% both ways, daily limit 100 vUSD net, guardian = deployer (can only pause). Deployment record: [`deployments/42161.json`](deployments/42161.json) (L2 block 530,553,057). The reserves are funded by the Safe.

## Where it fits

```mermaid
flowchart LR
    B[Borrower] -- "deposit ETH, borrow vUSD" --> CV[CollateralVault]
    B -- "sellVusd: vUSD -> USDC 1:1" --> PSM[VusdPsm]
    S[Staker] -- "buyVusd: USDC -> vUSD 1:1" --> PSM
    S -- "stake vUSD" --> SV[svUSD staking vault]
    T[Treasury Safe] -- "funds both reserves,<br/>sets fees and limits" --> PSM
```

| Project | Role |
|---|---|
| [CollateralVault](https://github.com/edumar111/collateralVault) | Borrow vUSD against ETH |
| [vUSD Staking Vault](https://github.com/edumar111/vusd-staking-vault) | Stake vUSD (svUSD) and earn the interest borrowers pay |
| **vUSD PSM Swap** (this repo) | Swap vUSD ↔ USDC at 1:1, closing the loop: borrowers get dollars, stakers get vUSD |

## How it works
- **`buyVusd(gemIn, minVusdOut, to)`:** pay USDC, receive the same value in vUSD minus `buyFeeBps`.
- **`sellVusd(vusdIn, minGemOut, to)`:** pay vUSD, receive the same value in USDC minus `sellFeeBps`.
- **`previewBuyVusd` / `previewSellVusd`:** exact amounts before swapping. **`sellCapacityToday`:** net vUSD the PSM can still buy today.
- **Inventory model:** vUSD can only be minted by CollateralVault, so unlike MakerDAO's PSM this one cannot mint. The treasury Safe funds **both reserves** (vUSD borrowed from CollateralVault, USDC bought with the treasury's funds) by plain transfers. Every swap is atomic, so users never leave funds in the PSM: the reserves are the protocol's own capital.

### Safety
| Risk | Defense |
|---|---|
| Decimals (vUSD 18, USDC 6) | Scaled by 10¹²; rounding always favors the PSM (fees round up, the USDC paid out rounds down). Selling less than one USDC unit's worth reverts |
| A vUSD depeg draining the USDC reserve | **Daily limit on the net vUSD** the PSM buys (sales to it minus purchases from it), so round trips cannot use it up and block others; each direction can be **paused separately** |
| Fee changes front-running a swap | `minOut` on every swap; fees capped at **1%** per direction |
| Admin powers | Owner (2-of-3 Safe): fees, daily limit, guardian, pausing and reserves. A guardian can pause but not unpause. `renounceOwnership` disabled |
| Reentrancy | Transient-storage reentrancy guard; standard tokens without hooks |

### Known risks
- **Centralized stablecoin:** Circle (USDC) or Tether (USD₮0) can freeze the PSM's reserves.
- **Fixed price:** while its USDC lasts, the PSM pays 1 USDC per vUSD even if vUSD were worth less elsewhere. The daily limit bounds how fast that can happen.
- **The vUSD reserve is debt:** the Safe borrows it from CollateralVault and must keep that position healthy.

## Tests
| Suite | Coverage |
|---|---|
| Unit and fuzz (`test/VusdPsm.t.sol`) | Every function, revert and event; exact rounding; daily limit windows; pause roles; round trips never profit; swaps never lower reserve value |
| Invariants (`test/invariant/`) | Balances match accounting, swaps never lose value, users never profit, daily limit respected (fail-on-revert) |
| Fork (`test/fork/`) | Real vUSD, native USDC, USD₮0 and the treasury Safe on Arbitrum One: deployment, acceptance, funding, swaps and withdrawals |
| Formal verification (`test/halmos/`) | Halmos proves for all inputs: owner-only admin, pause roles, fee cap, the daily limit across two sales in one day, `recoverToken` never touching reserves, ownership cannot be renounced |
| Mutation testing | Every non-equivalent mutant killed (299 of 299) |

**100% line, statement, branch and function coverage**; deep campaign of 200,000 invariant calls and 50,000 inputs per fuzz test with 0 failures; Slither 0; `forge lint` 0; manual review with no medium or high findings.

## Development
```shell
git clone --recursive https://github.com/edumar111/vusd-psm-swap.git
cd vusd-psm-swap
forge build
forge test                    # fork tests are skipped unless ARBITRUM_RPC_URL is set
```

### Deploy
```shell
GEM=USDC OWNER=<safe> DAILY_SELL_LIMIT=100 forge script script/Deploy.s.sol --rpc-url arbitrum \
  --account deployer --sender <deployer> --broadcast --verify
```
`GEM` is `USDC` (default) or `USDT0`; `OWNER` gets a two-step transfer (an address without code is refused); `GUARDIAN` defaults to the deployer; fees start at 0. The script writes `deployments/<chainId>.json` with the real L2 block.

## License
MIT.
