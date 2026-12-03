# Solana Snapshot Parser

Parses Solana snapshot data and generates `json` files for further pipeline processing.

The following CLI packages are used:

- **solana-parser-validator-cli**: Used within [.buildkite](./.buildkite/snapshot-fetch-and-parse.yml). 
  Parses the last slot snapshot of each epoch, generating information about validators and stakes.
- **solana-parser-tokens-cli**: Used within [Solana Snapshot Manager](https://github.com/marinade-finance/solana-snapshot-manager) to retrieve mSOL data,
  typically running once per day.

The pipeline parses the archive of the producer dir `SNAPSHOT_SOURCE` in
`scripts/cluster-config.bash` names (testnet: Agave's `testnet-validator0[13]`; mainnet: any).
A testnet build started with `EPOCH` set, as every automated one is, triggers a shadow build
with `SHADOW_SNAPSHOT_SOURCE=testnet-validator02` (Firedancer) once its own parse is done. That
env var skips every publishing step, and the shadow build only diffs its JSONs against the
primary build's artifacts, and only when both parsed the same snapshot archive.

## Development notes

This project uses `solana-ledger` APIs that are part of the Agave Unstable API.
The `agave-unstable-api` feature is enabled on the `solana-ledger` crate in `Cargo.toml`.
These interfaces may change or break without warning in future Agave releases.

The validator meta collection records which cached vote-account state each
SIMD-0185 field was read from, and those vintages hold for any bank frozen inside
the epoch it reports: `epoch_stakes(E)` and `epoch_stakes(E+1)` are created before
epoch E starts and agave keeps both for its whole length.
`snapshot-parser-validator-cli` therefore refuses only an archive that has crossed
into the next epoch, and warns when the bank is short of the epoch's last slot -
the leader of that slot may simply have skipped it, leaving no bank there to parse.
A bank short of the boundary reads `credits` and the collector vintage that many
slots early, and publishes the `slot` it read them at.

### The live stakes cache is rebuilt from accounts

Wherever this document says "live stakes cache at `slot`", the parser does not read
agave's in-memory stakes cache (`bank.vote_accounts()`). It rebuilds the same map from
the vote and stake program accounts at `slot`: every vote account with lamports that
is initialized and parses, at the summed `delegation_effective_stake` of the
delegations to it at the bank's epoch. The reason is that the cache is restored from
the snapshot manifest, and not every snapshot producer writes it there - Firedancer
leaves it empty - while every producer writes the accounts. One code path then serves
Agave and Firedancer snapshots alike.

Whenever the snapshot does carry a stakes cache (every Agave snapshot), the parser
compares the rebuilt map with it, vote account by vote account, stake and account
data, and fails on any difference. A snapshot with an empty cache logs a warning and
skips that comparison. SIMD-0357 admission is agave's own
`VoteAccounts::clone_and_filter_for_vat` applied to the rebuilt map, which is what
`bank.get_top_epoch_stakes()` applies to the cache.

From `epoch_stakes` the parser reads only the stake, node, commission, collectors and
BLS key of keys E and E+1, the fields Firedancer writes there as agave does; it reads
no lamports, credits or other vote state from `epoch_stakes`. One field still differs
by producer: Firedancer writes every `epoch_stakes` vote state as V4 (or V5), so
`inflation_rewards_commission_bps_is_v4` reads `true` for an account agave captured
as pre-V4. The commission in basis points is the same either way.

### Which vintage each `validators.json` field is read at

agave keys `Bank::epoch_stakes` by leader schedule epoch, so `epoch_stakes(E)`
holds vote state as captured at the first slot of `E - 1`. For a bank frozen at
the last slot of epoch E the parser reads each field from the snapshot agave
itself reads it from, and publishes the vintage beside it:

| field | source | agave |
|---|---|---|
| `inflation_rewards_collector`, `pending_delegator_rewards` | live stakes cache at `slot`, published as `collector_vintage` | `distribution_epoch_vote_accounts`, which is `epoch_stakes(E+2)` as the distribution bank snapshots it |
| `inflation_rewards_commission_bps` | `epoch_stakes(E)`, falling back to `epoch_stakes(E+1)` then to the state at `slot`, published as `commission_vintage` | `snapshot_epoch_vote_accounts.or_else(rewarded_epoch_vote_accounts)` in `get_cached_vote_accounts` |
| `block_revenue_collector`, `block_revenue_commission_bps` | `epoch_stakes(E)` only, no fallback | `deposit_or_burn_fee`, which resolves the leader there and expects it to be present |
| `credits`, `tower_credits`, `alpenglow_credits`, `epoch_credits` | live stakes cache at `slot` | the vote state `increment_credits` writes, `epoch_credits` verbatim with the migration marker |
| `epoch_stake`, `epoch_stake_rank`, `epoch_stake_bls_pubkey`, `epoch_stake_node_pubkey`, `epoch_total_stake` | `epoch_stakes(E)`, the rank only while alpenglow is active | the Alpenglow vote reward's committee and its `BLSPubkeyToRankMap` |
| `minimum_vote_account_balance_for_vat`, `vat_lamports_per_epoch`, `max_alpenglow_vote_accounts`, `epoch_inflation_account` | the bank at `slot` | the E+1 boundary filter and rewards read the next bank's values, which a feature activation can move |
| `alpenglow_epoch_type`, `alpenglow_migration_slot` | the Alpenglow genesis certificate | `get_alpenglow_genesis_certificate` |

Two counters say how many **staked** vote accounts missed the commission vintage:
`commission_vintage_next_snapshot_fallbacks` were answered by
`epoch_stakes(E+1)`, `commission_vintage_live_state_fallbacks` by neither
snapshot. Both are 0 when `commission_vintage` is the live stakes cache, since
then no snapshot was named to fall back from. The staked scope is what makes them
worth reading: once SIMD-0357 is active both snapshots hold only accounts that
were staked and admitted when captured, so every unstaked account misses them by
construction - thousands per epoch, whose commission the payout applies to nothing. Both vintages are `null` in a
`validators.json` written before they were published - absence means the file
recorded none, not that the live stakes cache was used.

A third counter, `leader_schedule_vote_accounts_absent_at_slot`, is the one thing
that ties the two output files together. The leader schedule is drawn from
`epoch_stakes(E)` while `validator_metas` is built from the live stakes cache at
`slot`, so a vote account that was staked when the schedule was fixed but closed
before the epoch ended leads slots that no row here can answer for. It is normally
0; when it is not, a `leader_schedule.vote_pubkey -> validators.vote_account` join
has that many vote accounts with no right-hand side, and the parser logs a warning
naming the count.

The live vote accounts are unfiltered while agave pays only the vote accounts
surviving SIMD-0357 filtering, so `inflation_rewards_admitted` reports how
`bank.get_top_epoch_stakes()` would rule at `slot`. `false` is narrower than that
ruling: agave re-runs the filter on the E+1 activated stakes, and of its three
criteria only the BLS key is read off the account state this bank already holds,
so a refusal is published only where that key is missing.
`null` covers the rest - the filter inactive at `slot`, or a refusal only the
E+1 stakes decide (no stake here, or the 2000-account cutoff) - and is also what
a pre-field `validators.json` records.
`inflation_rewards_unadmitted_at_slot` counts the staked `false` rows, the ones
whose commission a consumer could otherwise read as burned.

`inflation_rewards_points` is the vote account's share of what agave divides the
epoch's inflation by, summed over its delegations. It is a decimal string because
it outgrows a JSON number. `epoch_credits` is a list of
`[epoch, credits, prev_credits]` decimal strings for the same reason: its
migration marker is `u64::MAX` three times, which a double cannot hold, so parse
each value as a bigint (`BigInt` in JS, `u64` in Rust).

It is not `stake * credits`. A stake agave left unpaid - while SIMD-0357 refused
its validator, for one - keeps its `credits_observed`, and is paid for every epoch
it missed once the validator is paid again.

Every vote account gets a value, admitted or not, while agave divides by the
admitted ones alone: besides the `false` rows it can refuse a `null` one on its
E+1 stake, balance or cutoff. So the column sums to agave's divisor only for an
epoch that refused nothing; otherwise take `total_points` from the E+1
`EpochRewards` sysvar.

In the Alpenglow migration epoch it holds only the Tower points, which agave
applies to that epoch's Tower slots, and it is `null` for every epoch after.
From the migration epoch on `credits` is `null`: the Tower part stays in
`tower_credits` and the lamport delta goes to `alpenglow_credits`, so no reader
takes lamports for vote credits. Those lamports are the voter half of
each reward slot, `floor(floor(M * s_V / (N * S)) / 2)` with M and N from
`epoch_inflation_account` and S the `epoch_total_stake`, plus the leader halves
of the blocks V led, all credited to the epoch of the paying block 8 slots
later. So the file gives the exact per-slot maximum, but not a voter-only split.

`features` publishes the agave flags these vintages depend on. The two block
revenue flags are independent and neither stands in for the other:
`block_revenue_custom_collector_active` (SIMD-0232) decides whether the
collector is honoured at all, and `block_revenue_sharing_active` (SIMD-0123)
decides whether `block_revenue_commission_bps` splits anything. The inflation
flags are `Option<bool>`, reported as `Some(true)` once active and `None` while
not: agave calculates epoch E's rewards on the first bank of E+1 after that bank
has applied its own activations, so this bank can prove a flag active but never
prove one inactive.

`--output-leader-schedule` is optional and off by default. When it is given, the
parser rebuilds the epoch's leader schedule from `epoch_stakes(epoch)` and writes
one row per slot, keyed by vote account as SIMD-0180 keys it, with the node
identity from the same vote account. That is 432,000 rows for a mainnet epoch, so
the file is written as compact JSON: still a single JSON array of flat objects,
which is what `jq '.[]'` and `bq load --source_format=NEWLINE_DELIMITED_JSON`
consume, just without the indentation.

A failed leader schedule is not fatal unless `--require-leader-schedule true` says
so, in the same way `--require-jito-stake-meta` governs the Jito collection. The
mainnet pipeline passes `false` explicitly, so the epoch still publishes the three
collections the stakes ETL cannot do without and the exit code alone says whether
anything required failed.

Keying by vote account rather than identity is what SIMD-0232 requires: once a
`Fee` reward row is credited to a `block_revenue_collector` the validator may
point anywhere, the row stops naming the leader, and only the schedule does. It
is not a fix for identity multiplicity as things stand - mainnet on 2026-09-07
held 6853 vote accounts over 6467 identities, 247 of them with more than one
vote account, but **zero** with more than one *staked* vote account, and only
staked accounts enter a schedule. The 9 leaders whose identity carries an extra
unstaked vote account are ambiguous only to a resolver that also sees unstaked
accounts, which is what makes an identity-keyed join fragile rather than already
wrong.

### The leader schedule contract with the stakes ETL

The file is named `leader-schedule.json`, and the pipeline that runs the parser
for an epoch has to publish it as `<snapshot bucket>/<epoch>/leader-schedule.json` -
`$GCLOUD_SNAPSHOTS/$epoch/` here, `$GS_SNAPSHOT_BUCKET/<epoch>/` on the consuming
side, one bucket under two names - next to the `stakes.json` and
`validators.json` it already publishes there. Publishing is that pipeline's job;
the parser only writes the path it is given, so `--output-leader-schedule` has to
name that file. The
[stakes ETL](https://github.com/marinade-finance/stakes-etl) fetches exactly that
object, loads it into `mainnet_beta_stakes.leader_schedule` with
`jq '.[]' -rc | bq load --source_format=NEWLINE_DELIMITED_JSON`, and refuses a
file that carries anything else.

The document is one compact JSON array of flat objects, each of them exactly
these six keys and no others:

| key | type | BigQuery |
|---|---|---|
| `epoch` | integer | `INT64` |
| `slot` | integer | `INT64` |
| `vote_pubkey` | base58 string | `STRING(44)` |
| `node_pubkey` | base58 string | `STRING(44)` |
| `vintage_epoch_stakes_key` | integer | `INT64` |
| `vintage_captured_at_epoch` | integer | `INT64` |

The two vintage keys are `VoteStateVintage` flattened out per row, not a nested
object: the load has one column per key, and nothing outside a row survives
`jq '.[]'`, so a collection-level header would never reach BigQuery.
`vintage_epoch_stakes_key` is the `Bank::epoch_stakes` snapshot the schedule was
drawn from, which for the schedule of epoch E is E itself - the stakes ETL
refuses a schedule of epoch E whose rows say anything else, since that file
would re-attribute a whole epoch of block fees to another epoch's leaders - and
`vintage_captured_at_epoch` is the epoch at whose first slot the vote states in
that snapshot were captured, i.e. E-1. A renamed or nested key breaks the shape
test in `leader_schedule.rs` rather than a production `bq load`.
