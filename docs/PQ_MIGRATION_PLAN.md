# Post-Quantum Migration Plan

**Status:** DRAFT — design proposal only. Nothing here is implemented. Every phase
marked *hard fork* changes consensus and requires explicit approval plus a
coordinated network upgrade before any code is written.

**Goal:** Make TIME Coin secure against an adversary with a cryptographically
relevant quantum computer (CRQC), without breaking existing nodes before each
coordinated activation height, and without stranding user funds.

---

## 1. Threat Model

A CRQC running Shor's algorithm recovers a private key from any elliptic-curve
public key. Grover's algorithm only halves the security of hashes and symmetric
ciphers.

| Component | Today | Quantum status | Where |
|---|---|---|---|
| UTXO spend signatures | Ed25519, `script_sig = pubkey(32) ‖ sig(64)` | **Broken** | `consensus.rs` `verify_input_signature` |
| TimeVote signatures | Ed25519 | **Broken** — votes forgeable, finality forgeable | `types.rs` `TimeVote` |
| Block producer signature | Ed25519 | **Broken** | `BlockHeader::producer_signature` |
| Leader sortition | ECVRF over Ed25519 keys | **Broken** — leader proofs forgeable | `crypto/ecvrf.rs`, `block/vrf.rs` |
| Masternode registration / dereg / payout | Ed25519 (hex strings) | **Broken** | `SpecialTransactionData` |
| Governance proposals / votes | Ed25519, fixed `[u8; 64]` signature | **Broken** | `governance.rs` |
| P2P signed messages / handshake | Ed25519 | **Broken** | `network/signed_message.rs` |
| Encrypted memos | X25519 ECDH | **Broken retroactively** (harvest-now-decrypt-later) | `memo.rs` |
| P2P / RPC TLS key exchange | rustls ECDHE (ring) | **Broken retroactively** | `network/tls.rs`, `rpc/server.rs` |
| Address | first 20 bytes of SHA-256(pubkey) | Weak: ~80-bit classical collision, ~53-bit quantum (BHT) | `address.rs:99` |
| Block / tx hashing | BLAKE3, SHA-256 | OK (128-bit quantum) | — |
| Wallet file encryption | AES-256-GCM + Argon2 | OK | `wallet.rs` |

**Funds exposure today:** an address's public key is only revealed when it
spends (it appears in `script_sig`). Unspent-from addresses are protected by the
hash; addresses that have ever spent, and every masternode operator key, are
fully exposed.

**Timing:** no CRQC exists today. Mainstream estimates put one 5–15 years out.
The cost of migrating grows with chain age, user count and exchange
integrations, so TIME Coin's youth (genesis April 2026) is the cheapest moment
it will ever have. Memos and TLS traffic are already at risk from
record-now-decrypt-later.

---

## 2. Design Principles

1. **Crypto agility first.** Every signature on chain carries a scheme tag so the
   next migration is a parameter change, not a redesign.
2. **No struct layout changes where avoidable.** `TxInput::script_sig`,
   `TxOutput::script_pubkey`, `TimeVote::signature` and
   `BlockHeader::producer_signature` are already `Vec<u8>`. New formats go
   *inside* those bytes, gated by fork heights in `constants::fork_heights`,
   exactly like `REPLAY_PROTECTION_ACTIVATION_HEIGHT`. Bincode layout stays the
   same, and only validation rules change.
3. **Hybrid during transition.** New keys are Ed25519 + ML-DSA, and both
   signatures must verify. This protects against a classical break of the young
   PQ schemes while the classical half still has value. The Ed25519 half can be
   dropped by a later fork once ML-DSA has matured.
4. **One pinned implementation.** Two nodes using different ML-DSA libraries
   that disagree on an edge-case signature would split the chain. Pin a single
   crate version, commit to the FIPS 204 / NIST ACVP test vectors in CI, and treat
   any library upgrade as consensus-sensitive.
5. **Standardized primitives only:** FIPS 203 (ML-KEM), FIPS 204 (ML-DSA),
   FIPS 205 (SLH-DSA).

---

## 3. Primitive Selection

| Scheme | Public key | Signature | Notes |
|---|---|---|---|
| Ed25519 (today) | 32 B | 64 B | Classical |
| **ML-DSA-44** (FIPS 204) | 1,312 B | 2,420 B | Lattice-based, fast verify, NIST category 2. **Recommended primary.** |
| ML-DSA-65 | 1,952 B | 3,309 B | Category 3; larger |
| FN-DSA-512 (Falcon) | 897 B | ~666 B | Smallest, but FIPS 206 not final; constant-time signing is hard (floating point) |
| SLH-DSA-128s (FIPS 205) | 32 B | 7,856 B | Hash-based, most conservative assumptions; huge signatures |
| **Hybrid Ed25519 + ML-DSA-44** | 1,344 B | 2,484 B | **Recommended for phases 1–2** |

**Key exchange (memos, TLS):** hybrid X25519 + ML-KEM-768 (the
`X25519MLKEM768` group that browsers and rustls already support).

**Hashing:** keep BLAKE3 / SHA-256. Upgrade address payloads from 20 to 32 bytes.

---

## 4. Phases

### Phase 0 — Preparation (no consensus change, ship any time)

0.1 **Signature abstraction.** Add `crypto::sig` with a `SigScheme` enum
(`Ed25519 = 0x01`, `MlDsa44 = 0x02`, `HybridEd25519MlDsa44 = 0x03`, ...) and
`PublicKey` / `Signature` / `SigningKeyPair` wrappers. Route every direct use of
`ed25519_dalek` in consensus code paths through it. Behavior must be identical
(Ed25519 only), and the whole test suite must pass unchanged.
Files touched: `consensus.rs`, `types.rs`, `block/*`, `timelock.rs`,
`finality_proof.rs`, `masternode_registry.rs`, `governance.rs`,
`network/signed_message.rs`, `network/message_handler/*`, `rpc/handler.rs`.

0.2 **Exposure metrics (RPC).** Add `getquantumexposure`, which reports the
UTXO count and value at addresses whose public key has appeared on chain versus
never-spent addresses. This sizes the problem and later tracks migration
progress.

0.3 **Wallet hygiene.** Wallets (`time-wallet`, `time-mobile`, the node wallet)
send change to fresh addresses instead of reusing the spending address, so that
fewer funds sit behind exposed keys.

0.4 **Hybrid PQ TLS.** Enable `X25519MLKEM768` for P2P and RPC TLS. Constraint:
rustls' PQ key exchange is provided by the `aws-lc-rs` backend, and this repo
deliberately uses `ring` only (`Cargo.toml:75`). Options: (a) accept
`aws-lc-rs` for TLS only, or (b) wrap the TLS session key in an
application-layer ML-KEM exchange. **Decision needed.** Because peers negotiate
the group, this is a non-consensus change.

0.5 **P2P message authentication.** Same as 0.1 for `signed_message.rs`, with
the scheme negotiated in the handshake. A node advertises PQ support; peers
fall back to Ed25519 until the Phase 2 fork.

0.6 **Library selection and test vectors.** Evaluate ML-DSA / ML-KEM crates for
audit status, `no_std`, constant time and deterministic keygen from a seed.
Candidates: RustCrypto `ml-dsa` / `ml-kem`, `fips204` / `fips203`. Add ACVP
vectors to CI.

---

### Phase 1 — PQ Addresses, Opt-In (hard fork A: `PQ_ADDRESS_ACTIVATION_HEIGHT`)

Users can move funds to quantum-safe addresses. Legacy addresses continue to
work unchanged.

**New address format**
- Payload: `BLAKE3(scheme_id ‖ pubkey)`, all **32 bytes** (not truncated).
- Distinct human-readable prefix so that it can't be confused with legacy
  addresses (e.g. `TIMEQ1…` mainnet / `TIMEQ0…` testnet; final prefix TBD).
- `script_pubkey` continues to hold the address string bytes, as today.

**New `script_sig` encoding** (same `Vec<u8>` field, no struct change):
```
legacy (unchanged): pubkey(32) ‖ ed25519_sig(64)            — exactly 96 bytes
tagged:             scheme(1) ‖ pubkey(var) ‖ sig(var)       — length implied by scheme
```
A 96-byte `script_sig` remains legacy, so there is no ambiguity. At or above the
activation height, an input spending a PQ address must carry a tagged
`script_sig` whose `BLAKE3(scheme ‖ pubkey)` equals the address payload and
whose signature(s) verify over the existing v2 signing message
(`CHAIN_ID ‖ txid ‖ input_index ‖ outputs_hash`), prefixed with a scheme
domain separator.

**Consensus rules added**
- Outputs paying to `TIMEQ…` addresses are valid only at or above the activation
  height (before then, they would be unspendable on old nodes).
- Tagged `script_sig` is validated as above. Unknown scheme tags are invalid.
- Hybrid scheme: Ed25519 **and** ML-DSA must both verify.

**Size and fee impact.** A hybrid input is about 3.8 KB, compared with 96 B
today. With `MAX_BLOCK_ASSEMBLY_SIZE = 1.9 MB` and 600 s blocks, that's about
500 PQ inputs per block (~0.8 inputs/s). Required follow-ups:
- A size-based fee component (per-byte or per-KB), otherwise large PQ
  transactions are underpriced spam vectors. **Decision needed** (consensus if
  enforced in block validation; policy if mempool-only).
- Revisit `MAX_BLOCK_ASSEMBLY_SIZE` and the producer cap. `MAX_BLOCK_SIZE`
  (4 MB) already leaves headroom for validation.
- Confirm the `MAX_FRAME_SIZE` and per-peer queue caps from the recent network
  hardening still fit PQ-sized blocks and transactions.

**Wallets.** `time-wallet` (BIP39 + SLIP-0010), `time-mobile`, `time-cli`, the
block explorer, and the website/explorer address validators must all understand
the new address type. Derive ML-DSA keys deterministically from the existing
BIP39 seed (HKDF-BLAKE3 with a dedicated domain/path → 32-byte ML-DSA keygen
seed `ξ`), so the existing seed phrase backs up both key types and no new backup
is needed.

---

### Phase 2 — PQ Consensus Keys (hard fork B: `PQ_CONSENSUS_ACTIVATION_HEIGHT`)

Finality, block production and masternode identity become quantum-safe. Phase 2
can be combined with Phase 1 into a single fork if preferred.

**2.1 Masternode key rotation.** Add a new `SpecialTransactionData` variant
`MasternodeKeyRotation { node_address, slot_id, old_pubkey, new_pubkey,
old_sig, new_sig }`. It is signed by **both** the current Ed25519 key and the
new PQ key over `"MNROTATE:{node_address}:{slot_id}:{new_pubkey}"`, which keeps
the slot, tier and collateral. Appending an enum variant changes bincode for new
blocks only; old blocks still decode. It is part of this fork.
`MasternodeRegistration`, `Deregistration` and `PayoutUpdate` accept tagged PQ
pubkeys/signatures (hex strings, so the field type is unchanged). Relax the
64-hex-char check in `validate_fields` at the fork height.

**2.2 TimeVote bandwidth.** ML-DSA votes are about 38× larger than Ed25519
votes. With N masternodes, every transaction produces N votes, so for 100
masternodes that's ~250 KB of vote traffic per transaction per node, against
about 6 KB today. Recommended change: **batched votes.** Each masternode signs
one vote per round over a Merkle root of `(txid, decision)` pairs, and the
TimeProof for a transaction becomes the batch signature plus a Merkle path. This
cuts signature traffic by the batch factor, keeps equivocation detection (the
decision stays committed), and is also the biggest scalability win available
today. It changes the TimeVote wire format and signing message (protocol §8.1),
so it is consensus-critical. Whether TimeProofs are persisted anywhere beyond
the block participant bitmap needs confirming during design.

**2.3 Leader sortition (replacing ECVRF).** There is no standardized PQ VRF.
Options:
- **(a) Hash-chain reveal (recommended).** At registration or rotation, a
  masternode commits `C = H^n(seed)`. In each slot it reveals the next preimage.
  Sortition uses `H(prev_block_hash ‖ height ‖ reveal)`. Outputs are unique and
  unpredictable, the scheme is hash-only and PQ-secure, and verification is one
  hash. The chain must be refreshed via a rotation transaction before it runs
  out (n = 2^20 ≈ 20 years of slots).
- (b) A PQ signature over the slot input, used as randomness. ML-DSA signatures
  are not unique, so a leader can grind many signatures to pick a favorable
  output. Not acceptable without extra machinery.
- (c) Deterministic `H(prev_hash ‖ height ‖ mn_id)` with no secret. Simple, but
  leaders are predictable in advance, which enables targeted DoS.

**2.4 Block producer signature.** Tagged PQ signature in
`producer_signature` (the field is already `Vec<u8>`). Header size grows by
about 2.5 KB per block, which is negligible.

**2.5 Governance.** `GovernanceProposal::submitter_signature` is a fixed
`[u8; 64]`, so a PQ signature needs a versioned proposal/vote type. Governance
is sled/gossip state rather than block data, but execution affects emission
(`new_satoshis_per_block`), so treat it as consensus-sensitive.

**2.6 Encrypted memos.** Hybrid X25519 + ML-KEM-768 encapsulation adds about
1.1 KB per memo. The recipient's ML-KEM public key can't be discovered from
`script_sig` as X25519 keys are today. Options: publish it in the PQ address's
first spend, or add a key-announcement special transaction. Memos are opaque
`Option<Vec<u8>>` and excluded from `txid`, so the format change itself is not
consensus-relevant. **Decision needed** on key discovery.

**2.7 Deadline for masternodes.** After `PQ_CONSENSUS_ACTIVATION_HEIGHT +
grace`, votes, blocks and registrations signed only with Ed25519 are rejected.
Masternodes that haven't rotated drop out of the active set but keep their
collateral, and they can rotate later to rejoin.

---

### Phase 3 — Legacy Sunset (hard fork C: `LEGACY_SPEND_SUNSET_HEIGHT`)

This is the hardest phase and is a policy decision, not just an engineering
one. Once a CRQC is plausible, any legacy Ed25519 spend can be forged by
whoever holds the computer. Options, which can be combined:

- **(A) Freeze exposed keys.** After the sunset height, legacy spends from
  addresses whose public key is already on chain are invalid. This protects
  holders from theft but strands funds whose owners never migrated.
- **(B) Commit-delay-reveal for never-exposed keys.** The owner first publishes
  `H(ed25519_pubkey ‖ destination_PQ_address ‖ nonce)` in a small transaction
  (fees paid from any PQ address), waits K blocks, then reveals the legacy spend.
  Consensus only accepts a legacy spend that matches a commitment at least K
  blocks old, so a quantum attacker who sees the reveal can't back-date a
  competing commitment. Needs only hashes; no ZK.
- **(C) Seed-knowledge proof for exposed keys.** BIP39 / SLIP-0010 derivation is
  hash-based, so an owner can prove in zero knowledge (a STARK, which is PQ-safe)
  that they know the seed that derives the exposed pubkey. This rescues funds
  even after a CRQC exists, but it is research-grade: large proofs and a new
  verifier in consensus. Treat it as a later, optional upgrade.
- **Masternode collateral:** covered by 2.1 if the collateral address migrates
  via a `CollateralMigration` special transaction that atomically moves locked
  collateral to a PQ address while keeping the slot. Otherwise, operators must
  deregister, move the funds and re-register.

Recommendation: ship (B) with Phase 3, apply (A) to exposed keys after a long,
pre-announced grace period, and keep (C) as a possible later rescue path.

---

## 5. Suggested Timeline

Blocks are every 600 s (144/day; 2,016 ≈ 2 weeks, matching the existing
fork-height convention).

| Phase | Content | Earliest | Activation lead time |
|---|---|---|---|
| 0 | Abstraction, metrics, PQ TLS, library choice | Now | No fork |
| 1 | PQ / hybrid addresses, size-based fees | After 0 + testnet soak | ≥ 4 weeks after release |
| 2 | Key rotation, batched PQ TimeVotes, hash-chain sortition, PQ block signatures | After 1 is stable | ≥ 4 weeks after release |
| 3 | Legacy sunset (commit-delay-reveal + freeze) | When a CRQC is credibly within ~3 years, or a fixed date | ≥ 6–12 months notice |

Every fork must be run first on testnet (24100) from genesis replay to confirm
that pre-fork blocks still validate identically.

---

## 6. Testing Requirements

- FIPS 204 / 203 ACVP vectors in CI for the pinned crates.
- Replay mainnet and testnet from genesis with new binaries. Every
  pre-activation block must validate byte-identically.
- Mixed-version network tests (`tests/multi_node_consensus.rs`): old and new
  nodes agree up to the activation height, and old nodes are cleanly rejected
  after it via `MIN_PEER_COMMIT_VERSION`.
- Adversarial tests (`tests/consensus_security.rs`): malformed tagged
  `script_sig`, wrong scheme tag, hybrid with only one valid half, oversized
  PQ transactions, vote-batch equivocation, hash-chain reveal reuse or skip.
- Load test: blocks full of PQ inputs, votes for 1,000 masternodes, and
  verification time per block on a minimal VPS.
- Add new attack vectors (e.g. PQ-size spam, sortition grinding) to
  `docs/COMPREHENSIVE_SECURITY_AUDIT.md` Section 15.

---

## 7. Open Decisions

1. **Scheme:** hybrid Ed25519 + ML-DSA-44 (recommended), pure ML-DSA-44, or
   another parameter set.
2. **Fork bundling:** Phases 1 and 2 as one fork or two.
3. **Fees:** add a size-based fee component, and whether it is consensus or
   mempool policy.
4. **TLS backend:** allow `aws-lc-rs` for PQ TLS, or app-layer ML-KEM over
   `ring`.
5. **Sortition:** hash-chain reveal (recommended) vs alternatives.
6. **Vote batching:** adopt batched TimeVotes in Phase 2 (recommended), or
   accept the bandwidth growth.
7. **Memo key discovery:** first-spend publication vs key-announcement
   transaction.
8. **Sunset policy:** freeze exposed keys? Grace period length? Pursue the
   seed-proof rescue path?
9. **Address prefix** for PQ addresses.
