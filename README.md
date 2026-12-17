# Hand Warmer Miner

A version of Hand Warmer that does useful work: it warms the phone by mining
[Duino-Coin](https://duinocoin.com) on the CPU instead of running pointless math.

- **Low / Medium / High**: mine on half the CPU cores, all cores, or all cores plus a GPU burner for extra heat (the GPU doesn't mine).
- Each mining thread has its own connection to the pool and uses the same DUCO-S1 protocol as the official miner, at `LOW` difficulty.
- Shows hashrate, accepted and rejected shares, and your wallet balance.
- Stops automatically when iOS reports critical temperature, and when the app goes to the background.

## Setup

1. Make a free account at duinocoin.com.
2. Enter that username in the app. If you set a mining key on your account, enter it too.
3. Tap Start and keep the app open.

## Notes

- Earnings are tiny: a phone makes fractions of a cent a day.
- Apple doesn't allow on-device mining in the App Store, so install this on your own phone from Xcode.
- The app shows up as "Warmer Miner" (`com.theodoreei.HandWarmerMiner`), so it can sit next to the original Hand Warmer.
