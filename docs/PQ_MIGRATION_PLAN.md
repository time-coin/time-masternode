# Quantum-Safe Relaunch Plan (`time-pq`)

**Status:** DRAFT — design proposal only. Nothing here is implemented. Items
marked **[old-chain consensus]** change rules on the live mainnet and need
explicit approval before any code is written.

**Decision summary (agreed):**

| Topic | Decision |
|---|---|
| Approach | New chain, quantum-safe from genesis, in a new repo **`time-pq`** |
| Balances | No automatic carry-over; holders opt in via a **burn-to-swap window** |
| Swap rate | **1:1** (1 old TIME burned → 1 new TIME) |
| Swap window | **6 weeks** on the old chain: **January 1, 2027 00:00 UTC → ~February 12, 2027** |
| TIME-PQ mainnet | **Target March 1, 2027** |
| Old chain | **Frozen** at the end of the window; stays readable for audit |
| Masternodes | Nothing carries over. Every node starts as **Free**; anyone with enough TIME (swapped or earned) can lock collateral for Bronze / Silver / Gold |
| Redemption on new chain | Open indefinitely (hash-only proof, quantum-safe) |

---

## 1. Why Relaunch

The current chain uses Ed25519 for spends, TimeVotes, block signatures and
masternode identity; ECVRF for leader selection; and X25519 for memos. All of
these are broken by a large quantum computer (Shor's algorithm). Addresses are
only 20-byte hashes. Fixing this in place means hybrid signatures, legacy code
paths kept forever, and a contentious sunset fork later.

The chain is young (genesis April 2026), so a clean relaunch is cheaper now than
it will ever be again. `time-pq` drops all elliptic-curve cryptography from
consensus.

---

## 2. The Swap: Burn-to-Swap Window

### 2.1 Swap addresses

The new wallet generates a quantum-safe `time-pq` address offline, which needs
no running new chain. From it, the wallet derives the user's personal **swap
address** on the old chain:

```
payload      = BLAKE3("TIME-PQ-SWAP-v1" ‖ new_pq_address)[..20]
swap_address = TIME1 + base58(payload ‖ checksum)   // ordinary old-chain address format
```

- The old chain treats this as a normal address. `Address::from_string`
  accepts any 20-byte payload with a valid checksum, so **the old chain needs no
  code change to receive deposits.**
- No private key exists for it. Spending would require an Ed25519 public key
  whose SHA-256 prefix matches a BLAKE3 output (a 2^160 preimage search), so the
  coins are provably burned.
- The address encodes its destination. No memo, registry or custodian is needed,
  and nobody (including the project) ever holds user funds.
- Domain separation (`"TIME-PQ-SWAP-v1"`) means a normal old-chain address can
  never be redeemed as a swap address.

### 2.2 Timeline

| Step | When | What |
|---|---|---|
| S0 | December 2026 (announced on time-coin.io 2026-12-05) | Announce dates. Release old-chain node/CLI/wallet with `getswapaddress <pq_address>` and a "Swap to time-pq" wallet flow (non-consensus). Release the `time-pq` wallet so users can create addresses. Release the **freeze height** rule (see 2.4). |
| S1 | January 1, 2027 00:00 UTC (height `W`, first block at or after that time) | Users send old TIME to their swap address. Masternode operators deregister first so their collateral unlocks, then deposit it. |
| S2 | ~February 12, 2027: freeze height `F = W + 6,048` | The old chain stops producing blocks at `F` (144 blocks/day × 42 days). |
| S3 | February 12 → March 1, 2027 (target) | Build the **swap snapshot** (2.3), publish it and let anyone verify it from the frozen chain, then launch `time-pq` mainnet with the snapshot root in genesis. |
| S4 | Forever | Users redeem on `time-pq`. |

### 2.3 Swap snapshot and redemption

The old chain can't tell which outputs are swap deposits, because swap
addresses look like any other address. So the snapshot commits to **all**
unspent outputs at height `F`:

```
leaf  = BLAKE3(address_payload(20) ‖ amount(8 LE))   // one leaf per address, amounts summed
root  = Merkle root over leaves sorted by payload
```

`root` is hard-coded into the `time-pq` genesis block, and the full leaf list is
published with the release. Anyone can rebuild it from a frozen old-chain node
and check that it matches.

**Redemption transaction** (`SwapClaim`, a special transaction on `time-pq`):
`{ new_pq_address, amount, merkle_path }`

Nodes verify:
1. `BLAKE3("TIME-PQ-SWAP-v1" ‖ new_pq_address)[..20]` is the leaf's payload.
2. `merkle_path` proves the leaf `(payload, amount)` is under the genesis root.
3. The payload has not been claimed before (a claimed-set lives in chain state).

Then `amount` is minted 1:1 to `new_pq_address`.

- **No signature is needed.** Coins can only go to the address the burn
  committed to, so anyone (a wallet, the explorer or a helper service) can
  submit the claim on the user's behalf. Everything is hash-based and therefore
  quantum-safe, so redemption can stay open indefinitely.
- **Fees:** `SwapClaim` is fee-exempt; new users have no coins yet. It is
  rate-limited by mempool policy and the claimed-set (each payload once).
- **Supply:** new supply = swapped coins + new emission. Unswapped coins are
  never minted.

### 2.4 Freezing the old chain **[old-chain consensus]**

Without an enforced halt, some nodes could keep extending the old chain after
`F`, which confuses users and exchanges. Proposed rule: from height `F`, old
nodes reject any new block (`FREEZE_HEIGHT` in `constants::fork_heights`). The
chain stays syncable and queryable up to `F - 1`. This changes block validation
on the live network, so it **needs approval**, and it must be released before
the window opens so every node enforces it.

Alternative: no enforced halt; operators simply shut down. The snapshot only
counts state at `F`, so later blocks are irrelevant to the swap, just noisy.

### 2.5 Risks and mitigations

| Risk | Mitigation |
|---|---|
| Holder misses the window | Wide announcement; in-wallet banners; explorer notice; 6 weeks |
| User mistypes or pastes the wrong swap address | Users only get swap addresses from `getswapaddress` / wallet UI, never typed by hand. The wallet confirms it can recompute the address from a PQ address it holds the keys for |
| Collateral is still locked at the freeze | Announce that operators must deregister early; the explorer shows locked collateral counts during the window |
| Snapshot built wrongly | Deterministic build tool in `time-pq`; multiple independent operators reproduce the root before launch |
| Legal: "purchase" vs swap | Burn at a fixed 1:1 rate with no custody and no payment to the project is a swap, not a sale. Confirm with counsel before announcing |

---

## 3. `time-pq` Chain Design

Start from a fork of `time-masternode`, keeping networking, storage, RPC, tiers,
TimeVote / TimeLock structure and tooling. Replace all cryptography and apply
the fixes the old chain couldn't make without breaking compatibility.

### 3.1 Cryptography

| Purpose | Old | `time-pq` |
|---|---|---|
| Spend, vote, block, registration and governance signatures | Ed25519 | **ML-DSA-44** (FIPS 204): pk 1,312 B, sig 2,420 B |
| Leader sortition | ECVRF | **Hash-chain reveal** (3.4) |
| Memo encryption | X25519 | **ML-KEM-768** (FIPS 203) + AES-256-GCM |
| P2P / RPC TLS | ECDHE | **X25519MLKEM768** hybrid group |
| Addresses | SHA-256[..20] | **BLAKE3(scheme ‖ pubkey)**, full 32 bytes |
| Hashing | BLAKE3 / SHA-256 | BLAKE3 |

**Crypto agility:** every public key, signature and address carries a 1-byte
scheme tag, so a future algorithm change is a new tag, not a new chain.

**Pinned implementation:** one ML-DSA / ML-KEM crate at one version, with NIST
ACVP test vectors in CI. Any library bump is treated as consensus-sensitive.

**Pure ML-DSA, or hybrid with Ed25519?** Hybrid only guards against a classical
break of ML-DSA. On a fresh chain, pure ML-DSA is simpler and smaller. Recommended:
pure ML-DSA-44, with the scheme tag allowing an SLH-DSA (hash-based) fallback if
lattice cryptanalysis ever advances.

### 3.2 Keys and wallets

- BIP39 seed phrase, as today. ML-DSA keys are derived deterministically
  (HKDF-BLAKE3 over the seed with a per-account path → 32-byte ML-DSA keygen seed),
  so the 12/24 words back up everything.
- A fresh change address on every send. With 32-byte hash addresses this is
  mostly hygiene, but it keeps public keys off chain until spent.
- New wallet support in `time-wallet`, `time-mobile`, `time-cli`, the explorer
  and the website, plus the swap flow on the old-chain side.

### 3.3 Size and fees

An ML-DSA input is about 3.7 KB (pk + sig + tag), against 96 B today.
- **Size-based fees are a consensus rule from genesis** (per-byte component plus
  the existing logic), so large transactions pay for their footprint.
- Block assembly cap: re-tune from 1.9 MB based on prototype benchmarks.
  Throughput at 1.9 MB is about 500 inputs per 600 s block, so expect to raise it.
- Frame and queue caps in `network/` must be resized for PQ-sized blocks and
  votes.

### 3.4 Leader sortition: hash-chain reveal

At registration, each masternode commits `C = BLAKE3^n(seed)`. In slot `s` it
reveals the next preimage `r_s` (verified by `BLAKE3(r_s) = previous reveal`).
The sortition score is `BLAKE3(prev_block_hash ‖ height ‖ r_s)`, weighted by
tier.
- **Unique:** one valid reveal per slot, so leaders can't grind outcomes.
- **Unpredictable:** nobody can compute the next reveal in advance.
- Verification costs one hash, and the scheme is quantum-safe.
- With n = 2^20 (about 20 years of slots), a re-commit transaction refreshes it.

### 3.5 Batched TimeVotes

ML-DSA votes are about 38× larger than Ed25519 votes. Per-transaction voting
would cost about 250 KB of traffic per transaction per node with 100
masternodes. Instead:
- Each masternode signs **one vote per round** over a Merkle root of
  `(txid, decision)` pairs it has validated.
- A transaction's TimeProof is a set of batch signatures plus Merkle paths.
- Equivocation stays detectable, because two batches with conflicting decisions
  for the same txid in the same slot can be proven from the signatures.
- Signature traffic drops by the batch factor.

### 3.6 Masternodes

- Genesis has no carried-over registrations. Every node starts as Free, as at the
  original launch.
- Tiers and collateral amounts are unchanged (Free 0 / Bronze 1,000 / Silver 10,000
  / Gold 100,000). Swapped coins are ordinary funds and can be locked as
  collateral immediately.
- Registration includes the ML-DSA operator key and the hash-chain commitment.
- Keep the old chain's later protections from genesis: slot uniqueness, the
  collateral ownership check, Free-tier Sybil deduplication, and chain-ID replay
  protection, with a new `CHAIN_ID`.

### 3.7 Network identity

The new chain must never be confused with the old one, even while frozen old
nodes are still running for audit:
- New `CHAIN_ID`, network magic bytes and genesis hash
- New default ports (proposed 24200 / 24201 / 24202 mainnet, 24300+ testnet;
  final numbers TBD)
- New data directory (`~/.timecoin-pq/`, `%APPDATA%\timecoin-pq\`) and binary names
  TBD (e.g. `timepqd`, `timepq-cli`)
- New peer-discovery endpoints on `time-coin.io`

### 3.8 Emission and genesis

Genesis contains the swap snapshot root, the treasury allocation (if any) and the
emission parameters. **Decision needed:** keep the old chain's emission schedule
and 30/5/65 split, or revise.

---

## 4. Work Plan

| # | Repo | Work | Consensus impact |
|---|---|---|---|
| 1 | `time-pq` | Fork codebase; crypto abstraction; ML-DSA / ML-KEM crates pinned with ACVP vectors | New chain |
| 2 | `time-pq` | 32-byte PQ addresses, tagged keys/signatures, size-based fees | New chain |
| 3 | `time-pq` | Hash-chain sortition, batched TimeVotes, PQ block signatures | New chain |
| 4 | `time-pq` | `SwapClaim` transaction + snapshot builder tool + genesis with root | New chain |
| 5 | `time-pq` | Devnet → public testnet; benchmarks (block size, vote bandwidth, verify time on a minimal VPS); external review of crypto and swap code | — |
| 6 | `time-wallet`, `time-mobile` | PQ keys from seed, new addresses, swap flow | Client only |
| 7 | `time-masternode` | `getswapaddress` RPC/CLI, wallet swap flow | Non-consensus |
| 8 | `time-masternode` | `FREEZE_HEIGHT` halt rule | **[old-chain consensus]** — needs approval |
| 9 | Explorer, website | Swap countdown, swap-address lookup, `time-pq` explorer, `config.js` version / notice updates | — |
| 10 | — | Announcement → window → freeze → snapshot verification → `time-pq` mainnet launch | — |

---

## 5. Testing

- NIST ACVP vectors for the pinned ML-DSA / ML-KEM crates.
- Swap end-to-end on testnets: burn on old testnet → freeze → snapshot → redeem
  on `time-pq` testnet; double-claim and forged-path rejection.
- Snapshot reproducibility: two independent machines build identical roots.
- Adversarial: malformed scheme tags, oversized PQ transactions, sortition
  reveal reuse or skip, vote-batch equivocation.
- Load: full PQ blocks, votes from 1,000 masternodes, verification time on a
  single-CPU VPS.
- A fresh attack-vector list for `time-pq` (PQ-size spam, sortition, swap
  claims), modelled on `docs/COMPREHENSIVE_SECURITY_AUDIT.md`.

---

## 6. Open Decisions

1. **Freeze enforcement:** add the `FREEZE_HEIGHT` halt rule to the old chain
   (old-chain consensus change), or rely on operators shutting down.
2. **Emission:** keep the old schedule and 30/5/65 split, or revise.
3. **Treasury** allocation in the `time-pq` genesis, if any.
4. **Ports, binary names, data directory** for `time-pq`.
5. ~~Window start date~~ — decided: January 1, 2027. Still to fix: exact heights `W` and `F` once the swap release ships.
6. **TLS backend:** PQ TLS in rustls needs `aws-lc-rs`; the old chain uses `ring`
   only.
7. **External review** of the crypto and swap code before mainnet launch.
