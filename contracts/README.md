# SherwoodDAO contracts

Foundry package for the protocol. See root [PROTOCOL.md](../PROTOCOL.md) and
[UNIV4_HOOK_SPEC.md](../UNIV4_HOOK_SPEC.md) (Phase 2 v4 hook).

```sh
forge test -vv
forge test --match-contract SherwoodHookTest -vv
forge build --sizes
forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
```

## Layout

```
src/
  Authority.sol      # roles
  WOOD.sol           # reserve currency
  sWOOD.sol          # Camp share token
  Treasury.sol       # RFV reserves
  Camp.sol           # stake + 8h watches
  Heist.sol          # bonds
  Vault.sol          # borrow vs backing
  RangeBound.sol      # band skeleton
  Redeem.sol         # permissionless floor
  TaxCollector.sol   # legacy transfer-tax convert path
  SherwoodHook.sol   # v4 protocol fee (USDG) + band + TWAP oracle
  interfaces/
  oracles/
test/Sherwood.t.sol
test/SherwoodHook.t.sol
script/DeployLocal.s.sol
lib/v4-core/         # Uniswap v4 (hook dependency)
```
