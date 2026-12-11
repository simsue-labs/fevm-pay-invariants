# The harness on a Calibration fork

Recorded 2026-12-11 10:13 KST against Calibration head **4,320,839** (chain id 314159,
`https://api.calibration.node.glif.io/rpc/v1`).

```
CALIBNET_RPC_URL=https://api.calibration.node.glif.io/rpc/v1 \
  forge test --match-path 'test/fork/*'
```

```
[PASS] test_aRailSettlesAtCalibrationsEpochScale() (gas: 766294)
[PASS] test_terminationUsesCalibrationsHeight() (gas: 706190)
[PASS] test_theForkCarriesCalibrationsHeight() (gas: 4377)
Suite result: ok. 3 passed; 0 failed; 0 skipped
```

Three things are established at that height that the unit suite cannot establish on its own
fresh chain:

* the contract deploys and the harness reads state at an epoch in the millions — the unit
  suite starts at 1,000, where an off-by-one in an epoch comparison is easy to miss;
* a rail opened at the chain's height settles for exactly `rate × elapsed epochs`;
* `terminateRail` derives `end_epoch` from the chain's own settled lockup plus the period.

## What this is not

Filecoin Pay is not deployed on Calibration by this work, so the suite deploys its own instance
of `FilecoinPayV1` on the fork and uses a mock ERC-20. The native FIL path (`FVMPay`, the fee
auction's `block.timestamp` behaviour) needs a tFIL-funded deployer and is M3's work. The fork
also cannot show how the contract behaves under Filecoin's actor-level failure modes — it shows
that the arithmetic and the epoch scale survive a real chain's state.

The suite skips itself when `CALIBNET_RPC_URL` is unset (that is why the campaign record counts
one skipped entry), and CI runs it in a job of its own with the public RPC.
