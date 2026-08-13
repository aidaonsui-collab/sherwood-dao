# pools.fun launch — SherwoodDAO ($Swood)

Dry-run already succeeds against the live PartyFactory.

| | |
|---|---|
| Name | SherwoodDAO |
| Symbol | Swood |
| Deployer / creator / fee recipient | `0xB01eB72f3a4B4CaF2696324D9F775669f081f666` |
| Predicted token | `0x061789365040e351f53A5141312c218E527e3eeb` |
| Predicted pool (WETH, 1%) | `0xcc146fa09c219C8DFe2ba830fC6765ceb53f543e` |
| Salt | `0x00…00` |
| Pair | WETH `0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73` |
| Factory | `0x626C3d09B65bF5d1D40E0D5F25e19fa49783B3D4` |

## Where to put the private key

**Do not paste the key into chat, commit it, or drop it on the Desktop.**

1. Copy the example file:

```sh
cp /Users/hex/code/sherwood-dao/launch/.env.example \
   /Users/hex/code/sherwood-dao/launch/.env
```

2. Open **only** this file and put the key on the `PRIVATE_KEY=` line:

```text
/Users/hex/code/sherwood-dao/launch/.env
```

That path is gitignored (repo `.gitignore` already covers `.env`, and `launch/.gitignore` does too).

Safer option, no plaintext key on disk:

```sh
cast wallet import sherwood-deployer --interactive
# then we can switch the script to --account sherwood-deployer
```

The key must unlock **`0xB01eB72f3a4B4CaF2696324D9F775669f081f666`**. The script checks the address before sending.

Wallet balance is ~0.018 ETH. Launch gas is ~6.5M (~0.0003 ETH at current L2 prices). Leave `DEV_BUY_ETH=0` unless you fund more.

## Send it

```sh
# simulate again (no key needed)
/Users/hex/code/sherwood-dao/launch/launch.sh

# send
# in launch/.env:
#   PRIVATE_KEY=0x...
#   BROADCAST=1
/Users/hex/code/sherwood-dao/launch/launch.sh
```

After it lands:

- Token: `https://robinhoodchain.blockscout.com/token/0x061789365040e351f53A5141312c218E527e3eeb`
- Sushi: `https://www.sushi.com/robinhood/launchpad/token/0x061789365040e351f53a5141312c218e527e3eeb`

## Socials (on-chain metadataUri)

Immutable after launch. Image is the local logo at `launch/swood.jpg`, published at:

`https://raw.githubusercontent.com/aidaonsui-collab/sherwood-dao/univ4-hook/launch/swood.jpg`

Also copied to the repo root as `swood.jpg` so a Vercel deploy can serve `https://www.sherwooddao.xyz/swood.jpg`.
