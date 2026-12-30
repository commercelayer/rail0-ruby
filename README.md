# rail0-ruby

Ruby SDK for the [RAIL0](https://github.com/commercelayer/rail0) stablecoin payment gateway.

RAIL0 is an immutable smart contract that brings the authorize → capture → refund
lifecycle of card networks to stablecoin (USDC / EIP-3009) payments — no
intermediaries, no protocol fees, no permission required. This SDK is a REST client
for the RAIL0 gateway that sits in front of the contract, covering the full payment
lifecycle plus account, wallet, catalog, and webhook management. It mirrors the
[rail0-go](https://github.com/commercelayer/rail0-go) and
[rail0-ts](https://github.com/commercelayer/rail0-ts) SDKs.

## Requirements

- Ruby ≥ 3.0
- For SIWE login and off-chain signing: `eth` (`~> 0.5`) and `siwe-rb` (`~> 0.2`)

The core HTTP client needs only the Ruby stdlib plus the `logger` gem (a declared
dependency, since it is no longer a default gem from Ruby 4.0). The `eth`
and `siwe-rb` gems are loaded lazily — `require "rail0"` works without them, and
they are needed only when you call `client.auth.login` or `Rail0::Signing`.

## Installation

```bash
gem install rail0-sdk
```

Or, in a Gemfile:

```ruby
gem "rail0-sdk"

# Only if you use SIWE login or off-chain signing:
gem "eth",     "~> 0.5"
gem "siwe-rb", "~> 0.2"
```

Without Bundler, require `rail0` before anything else that loads `openssl`: Ruby 4 ships a
newer `openssl` than `eth` accepts, and `rail0` picks the right one when it is loaded first.

The gem is **`rail0-sdk`**; the require path is **`rail0`**:

```ruby
require "rail0"   # canonical
require "rail0-sdk" # also works, for whoever reaches for the installed name
```

RubyGems has one global namespace and no scopes, so the gem is the SDK's name rather than
the protocol's — while `Rail0` stays the module every caller already uses.

## Gateways and API reference

| Gateway | Base URL | Network |
| --- | --- | --- |
| Test | `https://api.stg.rail0.xyz` | Arc Testnet (`5042002`), test funds only. Its data may be reset |
| Production | `https://api.rail0.xyz` | Arc (`5042`). **Not open yet**: the address does not answer |

The examples below use the production address. To run them today, use the test one, for the
base URL and for the sign-in `domain` (`api.stg.rail0.xyz`), with chain id `5042002`; USDC has
the same address on both networks. Test USDC, which also pays the network fees on Arc, comes
from [Circle's faucet](https://faucet.circle.com).

Every gateway publishes its full API reference, an OpenAPI 3 schema with all the routes, fields
and error codes, at `/openapi.json`
([test gateway](https://api.stg.rail0.xyz/openapi.json)): open it in any OpenAPI viewer.

## Quick start

A full authorize → capture flow. Every on-chain operation is two-phase: a
`*_prepare` call returns an unsigned transaction, which you sign locally with
`Rail0::Signing.sign_transaction`, then the matching submit call broadcasts it.

**The whole `/payments` surface is authenticated**, and `create` requires the
caller to be the payer — so sign in first (see
[Authentication](#authentication-siwe)).

```ruby
require "rail0"
require "rail0/signing"

GATEWAY = "https://api.rail0.xyz"

CHAIN   = 5042                                         # Arc; Arc Testnet is 5042002
USDC    = "0x3600000000000000000000000000000000000000" # USDC on Arc

# 0. Each party signs in with its own key: only the payer may create the payment, only the
#    payee may authorize and capture it.
def session_for(private_key)
  auth = Rail0::Client.new(base_url: GATEWAY).auth.login(private_key: private_key, domain: "api.rail0.xyz")
  Rail0::Client.new(base_url: GATEWAY, headers: { "Authorization" => "Bearer #{auth[:token]}" })
end
buyer    = session_for(BUYER_PRIVATE_KEY)
merchant = session_for(MERCHANT_PRIVATE_KEY)

# 1. Payer creates the payment — response embeds the EIP-3009 signing payload.
payment = buyer.payments.create(
  chain_id: CHAIN,
  mode:     "authorize",
  amount:   "50.00",          # human decimals, NOT base units
  token:    USDC,
  payer:    "0xBuyer…",
  payee:    "0xMerchant…"
)
rail0_id = payment[:rail0_id]

# 2. Payer signs the EIP-3009 payload off-chain and deposits the signature.
#    payment: and amount: are what the authorization is CHECKED against before the key
#    signs it (see "What sign_signing_payload verifies"). Pass YOUR chain, token and amount,
#    not the ones the response repeats.
terms = payment.merge(chain_id: CHAIN, token: USDC)
sig   = Rail0::Signing.sign_signing_payload(payment[:signing_payload], BUYER_PRIVATE_KEY,
                                            payment: terms, amount: "50.00")
buyer.payments.sign(rail0_id, { signature: sig.to_hex })

# 3. Payee prepares + broadcasts the on-chain authorize tx (signs it locally).
#    payment:/operation: are what the gateway's transaction is CHECKED against before
#    the key signs it (see "Payment lifecycle"); `payment` is the record read from the gateway.
payment = merchant.payments.get(rail0_id)
prep    = merchant.payments.authorize_prepare(rail0_id)
raw     = Rail0::Signing.sign_transaction(prep[:unsigned_transaction], MERCHANT_PRIVATE_KEY,
                                          payment: payment, operation: "authorize")
merchant.payments.authorize(rail0_id, { signed_transaction: raw })   # HTTP 202 (async)

# 4. Wait until nothing is in flight, then read the outcome: settled is not success.
state = merchant.payments.wait_until_settled(rail0_id)
raise "authorize failed: #{state[:last_error_code]}" unless state[:status] == "authorized"

# 5. Payee captures the escrowed funds (partial capture is supported).
cap = merchant.payments.capture_prepare(rail0_id, "50.00")
raw = Rail0::Signing.sign_transaction(cap[:unsigned_transaction], MERCHANT_PRIVATE_KEY,
                                      payment: payment, operation: "capture", amount: "50.00")
merchant.payments.capture(rail0_id, { signed_transaction: raw })
```

All methods return a `Hash` with symbol keys (or raise `Rail0::ApiError`). A
payment id argument accepts either the payment UUID or its `rail0_id` (bytes32).

## Payment lifecycle

Each on-chain operation is a `prepare` → `submit` pair:

1. **prepare** — `client.payments.<op>_prepare(...)` returns a transaction whose
   `unsigned_transaction` is the EIP-1559 field-set to sign.
2. **sign** — `Rail0::Signing.sign_transaction(unsigned, private_key, payment:, operation:, amount:)`
   verifies the transaction against the payment record, then returns the signed raw tx.
3. **submit** — `client.payments.<op>(id, { signed_transaction: raw })` broadcasts
   it. The gateway acknowledges with HTTP 202 and confirms asynchronously — poll
   `client.payments.get(id)` until the status settles.

**What `sign_transaction` verifies, and why.** The gateway builds the EIP-1559
transaction and your key signs it, so a compromised or misconfigured endpoint could
otherwise have that key sign anything — an `approve(spender, MAX)` on the token, a
`capture` answered to a `void` prepare, a capture for more than you asked. Given
`payment:` (the record from `payments.get`) and `operation:`, `sign_transaction` checks
the transaction **before** the key touches it, against data you already hold (no extra
request): `value` is zero (every RAIL0 operation is value-0), `chain_id` is the
payment's chain, `from` is your key's address, `to` is an address and is the payment's
`rail0_contract` (an empty or missing `to` — which would sign a contract creation — is
always refused, even by the deprecated blind form),
the 4-byte selector is the RAIL0 function for `operation:` (the selectors are derived
from the contract's function signatures, `Rail0::TxVerify::SELECTORS`, and pinned
against its ABI in the spec suite), the first calldata word is the payment's `rail0_id`,
and — for `capture` and `refund` — the amount word equals `amount:` scaled by the
payment's `decimals`. The first mismatch raises `Rail0::TxVerify::RefusedSignature`
("refusing to sign: …", naming the field) and no signature is produced. It fails closed:
a capture/refund with no `amount:`, or a payment with no `rail0_contract` or unknown
`decimals`, is refused rather than skipped. `to` is a consistency check only — the address comes from the same
gateway — which is why the calldata binding to this payment's id and operation is what
closes a swapped transaction. Calling `sign_transaction` without `payment:` still signs
blindly and is **deprecated** (a `:deprecated`-category warning; shown with
`-W:deprecated`). `Rail0::TxVerify.verify` runs the check on its own, for a signer that
is not a local key.

**What `sign_signing_payload` verifies, and why.** The EIP-3009 authorization the payer
signs after `create` (and the payee signs in refund phase 1) is the more dangerous of the
two artifacts: the **token** honours it on its own, with no RAIL0 involvement, for up to
its `value` — so an endpoint that answered with `{from: you, to: attacker, value: your
whole balance}` used to get exactly that signed. `sign_signing_payload(signing_payload,
key, payment:, amount: nil)` checks it first. The typed-data envelope: `primaryType` is
`ReceiveWithAuthorization` (authorize/charge on v1.4.0+ deployments, and every refund) or
`TransferWithAuthorization` (authorize/charge on v1.1.0–v1.3.x); `types[primaryType]` is
**exactly** the EIP-3009 struct — `address from, address to, uint256 value, uint256
validAfter, uint256 validBefore, bytes32 nonce`, same names, types and order;
`types.EIP712Domain`, when present, is exactly `string name, string version, uint256
chainId, address verifyingContract`; and `types` defines nothing else (a local key hashes
with fixed typehashes, but a browser wallet hashes whatever `types` says, so this is what
lets `PayloadVerify.verify` guard an `eth_signTypedData_v4` call). Then, against data you
already hold: `message.from` is your key's address, `domain.chainId` the payment's `chain_id`,
`domain.verifyingContract` the payment's `token`, `message.to` its `rail0_contract`, and
`message.value` **exactly** the amount — `amount:` scaled by the payment's `decimals` when
you pass one (a refund), otherwise the payment's own base-unit `amount` (a created
payment). The first mismatch raises `Rail0::TxVerify::RefusedSignature` ("refusing to
sign: …", naming the field) and nothing is signed. It fails closed: a payment record
missing `chain_id`, `token`, `rail0_contract` or an amount to compare is refused, and so
are unknown `decimals` and an amount finer than the token's. The payload is still signed
verbatim (typehash from its own `primaryType`). Not checked, as in the CLI: the validity
window and `message.nonce` (recomputing it needs the deployment's `VERSION()`, which no
payment response carries), and `to` and the decimals come from the same gateway. The
residual is an authorization for the right token, chain and signer, for exactly the
amount you asked. `sign_payload(key, signing_payload)` without `payment:` still signs
blindly and is **deprecated** (`:deprecated`-category warning); with `payment:` it is
`sign_signing_payload`. `Rail0::PayloadVerify.verify(signing_payload, payment:, signer:,
amount: nil)` runs the check on its own.

Wallets that sign **and** broadcast in one step (e.g. MetaMask via
`eth_sendTransaction`) skip steps 2–3 and report the hash instead:

```ruby
client.payments.submit_by_hash(rail0_id, "capture", { transaction_hash: "0x…" })
```

| Operation | Caller | What it does |
|-----------|--------|--------------|
| `authorize_prepare` + `authorize` | payee | Broadcast the authorize tx; funds move to escrow |
| `charge_prepare` + `charge` | payee | One-shot authorize + capture; no escrow window |
| `capture_prepare` + `capture` | payee | Move escrowed funds to the merchant (partial supported) |
| `void_prepare` + `void` | payee | Cancel the hold, return funds to the payer (only before any capture) |
| `release_prepare` + `release` | payer or payee | Return uncaptured escrow to the payer |
| `refund_prepare` (phase 1+2) + `refund` | payee | Return captured funds to the payer via EIP-3009 |
| `dispute_prepare(id, reason: nil)` + `dispute` | payer | Open a dispute (signal-only; reason optional) |
| `close_dispute_prepare(id, reason: nil)` + `close_dispute` | payer | Close an open dispute (reason optional) |
| `dispute_submit_by_hash` / `close_dispute_submit_by_hash` | payer | Report a dispute tx the wallet already broadcast |

`release` is the one merchant-side operation either participant may send: the contract
accepts only the payer or the payee as its sender, and anyone else is refused with 422
`release_submitter_not_a_party`. `release_prepare(id, from: "0x…")` builds the transaction
for that sender; omitted, `from` is the signed-in caller.

**Payment statuses:** `unsigned`, `signed`, `authorized`, `charged`, `captured`,
`partially_captured`, `voided`, `released`, `refunded`, `expired` — plus
`partially_refunded`, which is no longer produced (a partial refund deliberately leaves
the status alone) but is still a legal value on historical rows, so don't write an
exhaustive `case` that raises on it.

`expired` is a never-captured authorization whose window lapsed. It is **not** terminal:
the escrow is still on-chain and `release` still works from it (closing the payment as
`released`), so treating it as closed leaves the buyer's funds where they are.

How a `release` settles depends on the balances it leaves, not on the order operations
arrived in: a total release from `authorized` or `expired` closes the payment as
`released`; a release that leaves **both** `capturable_amount` and `refundable_amount` at
zero (say capture 40 → refund 40 → release 60) closes it as `refunded`; any other release
returns the escrow but leaves the status unchanged, so a captured residual stays
refundable and disputable.
**Transaction statuses:** `pending`, `submitting`, `submitted`, `confirmed`, `failed`.

## Authentication (SIWE)

Sign-In With Ethereum gates **the entire `/payments` sub-tree** (create, sign,
every prepare/submit, reads and list) plus wallet management, webhooks, disputes
and analytics. The public surface is small: `chains`, `tokens`, `health` and
`payment_methods` (buyer-facing discovery). `login` runs the full handshake; pass
the returned token to the client via `headers`.

Two role rules are worth knowing before the first call, because both surface as a
403 rather than a validation error:

- `payments.create` requires the caller to **be the payer** (`payer_must_be_caller`);
- the merchant operations (authorize, capture, charge, void, refund) and their prepare
  steps are **payee-only**; `release` — prepare and submit — is the one that accepts
  either participant; and `dispute`/`close_dispute` submits are **payer-only**.

A wallet that signs *and broadcasts* in one step (MetaMask) reports the result by hash
instead of handing over a signed transaction: `submit_by_hash` covers the merchant
operations, and the two dispute paths have their own payer-only methods
(`dispute_submit_by_hash`, `close_dispute_submit_by_hash`) because `dispute/close` is two
path segments and does not fit the generic shape.

```ruby
auth = client.auth.login(private_key: "0x…", domain: "api.rail0.xyz")
# => { token:, address:, account_id:, name:, expires_at:, admin: }
# admin is always a boolean (verify too): true only for an account holding the
# operator grant, false otherwise (visibility only). account_id/name are nil for an
# account-less session.
# login embeds chain_id 1 by default; the gateway also accepts the id of any chain it
# has active (GET /blockchains), e.g. login(private_key:, domain:, chain_id: 5042002).

authed = Rail0::Client.new(
  base_url: "https://api.rail0.xyz",
  headers:  { "Authorization" => "Bearer #{auth[:token]}" }
)
```

For a long-lived process, pass a **callable** instead of a fixed header so one
shared client survives a token refresh — it is resolved per request:

```ruby
client = Rail0::Client.new(base_url: GATEWAY, token: -> { Current.rail0_jwt })
```

A String `token:` works for the simple case, and an explicit `Authorization` in
`headers` still takes precedence.

Lower-level building blocks are also available:

```ruby
nonce   = client.auth.nonce                                  # POST /auth/nonces
session = client.auth.verify(message: siwe_msg, signature: sig)  # POST /auth — same hash as login
client.auth.logout                                           # POST /auth/logout
client.auth.revoke_all(private_key: "0x...", domain: "api.rail0.xyz")  # POST /auth/revoke_all
client.auth.revoke(token: other_jwt)                         # POST /auth/revoke
```

`logout` revokes **the token this client carries**, not every session for the address —
signing out one process leaves the others signed in. Read the answer: the gateway's
denylist **fails open** by design (a store outage must not sign out the whole platform),
so `{ revoked: false }` means the token is *still usable* until it expires, and the
caller should treat its own copy as compromised rather than assume the session is gone.

`revoke_all` is the other question, and `logout` cannot answer it: an address with five
live sessions would need five tokens you do not have. This is per **address** and reaches
the ones you never saw — including any an attacker is holding — which makes it the call
for a key you no longer trust. The gateway records a cutoff **instant** rather than
enumerating tokens, so a session minted a moment before the call is refused by its own
`iat`; that is what makes it durable where a denylist is not.

It is authorized by a **fresh SIWE proof** of the address, not by the session — whoever
is reacting to a leaked key holds the wallet, not the stolen token — so it takes the
private key and domain (and optional `chain_id:`, default 1) exactly like `login`, and
needs the same optional `eth`/`siwe-rb` gems. The proof carries its own statement
(`"Sign out of RAIL0 everywhere"`), so a login signature cannot be replayed here. It is
self-revoking: any token you hold dies too, so sign in again afterwards. It returns
`{ revoked_all: true, cutoff_at: "<ISO-8601>" }`; `cutoff_at` is the field worth
logging — it says exactly which sessions died, which `revoked_all: true` cannot.

`revoke(token:)` is for a token this client does **not** carry — one kept by a script, a
backend, another machine, or found in a log — like Commerce Layer's `POST /oauth/revoke`
(RFC 7009). The token itself is the proof, so no session is needed. The effect is a logout
with that token (`401 token_revoked` from then on; a write-mode token also ends the session
it was minted from). It returns `nil` for an expired, malformed, foreign or already-revoked
token too, so it cannot be used to probe which tokens are live; the error to handle is
`503 token_store_unavailable` (`Rail0::ApiError`), which means the token is still valid —
retry.

### Sign-up

```ruby
client.auth.signup(name: "Acme", email: "ops@acme.test", address: "0xMerchantWallet…")
# => { status: "check_your_email" }   the same whether or not the email has an account

# The emailed link carries a token. The wallet named above claims the account with it:
session = client.auth.claim_with_key(token: link_token, private_key: MERCHANT_PRIVATE_KEY,
                                     domain: "api.rail0.xyz", terms_version: "2026-12")
authed  = Rail0::Client.new(base_url: GATEWAY, token: session[:token])
```

`claim_with_key` does what `login` does (nonce, SIWE message, signature) with the statement
`"Claim this RAIL0 merchant account with this wallet"`; when the wallet signs elsewhere, build
the message yourself and call `claim(token:, message:, signature:, terms_version:)`. Both
return a session, which the client does not keep, as after `login`. `terms_version` is the
version of the terms the merchant accepted.

The wallet is the one in the request: another one cannot claim the link. Both calls are sent
without an `Authorization` header, even by a client that has one. Where the gateway has
sign-up switched off, `signup` is a 404.

## Catalog (public)

```ruby
client.chains.list                                    # GET /blockchains (each chain's :contract is the active RAIL0 deployment, :settlement its measured confirm time)
client.chains.list(network_type: "testnet", symbol: "ETH")
Rail0::Resources::Chains.resolve(client.chains.list(network_type: "testnet"), "arc")  # by slug (case-insensitive) or chain id; raises on no match / an ambiguous slug
client.tokens.list                                    # GET /tokens — every token, retired ones included
client.tokens.list(chain_id: 84532, symbol: "USDC")
client.tokens.list(active: true)                      # what a NEW payment may use
```

Each chain carries a `slug` (e.g. `"arc"`, shared by its testnet and mainnet, unique per
`network_type`) and `public_rpc_urls` (keyless RPC endpoints the gateway publishes for
clients). `Chains.resolve(chains, ref)` picks one by chain id or slug without a request; a
slug matching both networks in the list raises, so filter with `network_type:` or pass the id.

Each chain's `settlement` is how long an operation on it has taken to confirm **on this
gateway**, end to end (the chain's finality lag plus the gateway/indexer pipeline):
`{ p50_seconds:, p90_seconds:, sample_size:, window_days: }`, percentiles of broadcast →
confirmation over the trailing `window_days`, in whole seconds rounded up. It is always
present, but the percentiles are `nil` below the gateway's minimum sample (20), so size a
polling deadline from it with a fixed fallback:

```ruby
FALLBACK = 15 * 60 # seconds
chain    = client.chains.list.find { |c| c[:chain_id] == 84532 }
p90      = chain.dig(:settlement, :p90_seconds)
deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + (p90 ? [3 * p90, FALLBACK].max : FALLBACK)
```

It is a trailing-window measurement (a capacity figure, cached by the gateway for 10
minutes), not a promise, so treat it as a hint and never as a timeout that fails a payment.

`tokens.list` without `active:` is the **historical** catalogue — a payment references its
token forever, so a retired one must still resolve. A checkout picker should pass
`active: true`: `payments.create` answers 422 `unknown_token` for a retired token.

## Health

```ruby
client.health.get   # GET /health → { status:, api_version:, contract_version:, db:, … }
```

## Pagination

Paginated calls return `{ data:, meta: }`. `meta` is `{ page:, per_page:, total:, total_pages:, links:, next_cursor: }`.

`page` is 1-based and bounded to 1..1,000,000 — a value outside is a 400, not an empty
page. `per_page` defaults to 25 and is capped at 100.

`total_pages` is **zero** for an empty collection — "no pages" is what there are, so a pager rendered off it renders none. `links` comes from the `Link` header: `:first` and `:last` are always present, `:prev` and `:next` only where they exist, and the hash is empty when the collection is. The URIs are **relative** (path + query) and resolve against the URL you requested — the gateway emits them that way so they cannot advertise the wrong scheme through a TLS-terminating proxy.

```ruby
page = client.payments.list(per_page: 100)
while page[:meta][:links][:next]
  page = client.payments.list(page: page[:meta][:page] + 1, per_page: 100)
end
```

To read every row, `list_all` walks the pages for you. It exists on `payments`, `payouts` and
`events`, takes the filters of `list`, and returns an `Enumerator` when no block is given;
pages are fetched as they are reached:

```ruby
client.payouts.list_all(status: "failed").each { |payout| puts payout[:id] }
client.payments.list_all.first(10)        # stops after the first page
client.events.list_all(after: last_id).each { |event| handle(event) }   # until caught up
```

It pages by **cursor**, which `payments.list` and `payouts.list` also take directly: pass
`after: ""` for the first page and follow `meta[:next_cursor]` until it is `nil`. Without
`after:` the gateway pages by number and sends no cursor. The walk is newest first, at a
constant cost per page, and carries no total (`total` reads 0); `page:` or a sort other than
`-created_at` beside `after:` is 422 `invalid_cursor` (`list_all` raises `ArgumentError` on
`page:`). `next_cursor` comes from the `x-next-cursor` header, or the Link `next`'s `after`
when the header is missing.

```ruby
cursor = ""
while cursor
  page = client.payouts.list(per_page: 100, after: cursor)
  page[:data].each { |payout| puts payout[:id] }
  cursor = page[:meta][:next_cursor]
end
```

### Idempotent prepares

Every `*_prepare` takes an optional `idempotency_key:`. Without one, a retry that arrives after the first transaction was signed and broadcast opens a **second** one — right for a genuine sequential partial capture, wrong for a retry, and only the caller can tell those apart. Replaying a key returns the first transaction; the same key with different terms is refused `422 idempotency_key_reused`.

```ruby
client.payments.capture_prepare(rail0_id, "50.00", idempotency_key: order_id)
```

`get_transaction(id, transaction_id)` reads one of a payment's transactions — the lookup for an action id, so a caller holding one resolves it directly instead of listing and scanning.

## Payment methods (public discovery)

Buyer-facing discovery of a merchant's accepted wallets/tokens — no JWT. Provide
**exactly one** of `account_id` or `address`.

```ruby
client.payment_methods.list(account_id: "018e…")   # all the merchant's wallets
client.payment_methods.list(address: "0xMerchant…") # just that wallet
# => [{ address: "0xMerchant…", label: "Main", active: true,
#       tokens: [{ token: { chain_id: …, symbol: "USDC", address: "0x…", decimals: 6 }, active: true, default: true }] }]
```

Each entry is the buyer's view (`PaymentMethodWallet`): `address`, `label`, `active`,
`tokens` — **no wallet `id`** and no `deactivated_by`. A payment names its payee by address,
so pay the wallet's `address` as `payee` on the holding's token `chain_id` and `address`.
A merchant reading its own wallets (with ids) uses `client.wallets.list`.

## Wallets (account-scoped, JWT)

Wallets live under `/accounts/{account_id}/wallets`; every method takes the
account id first. `id_or_address` accepts the wallet UUID or its 0x address.

```ruby
client.wallets.list(account_id, chain_id: 84532, active: true)
# => { data: [ { id:, address:, label:, active:, tokens: [...] } ], meta: { page:, per_page:, total: } }
# chain_id / token_symbol / default / token_active narrow the NESTED holdings, never the wallets.
client.wallets.list(account_id, token_active: true)

client.wallets.get(account_id, id_or_address)
client.wallets.update(account_id, id_or_address, label: "Renamed", active: false)
client.wallets.update(account_id, id_or_address, active: true)      # back on (see below)
client.wallets.delete(account_id, id_or_address)                    # 204
client.wallets.balances(account_id, id_or_address, chain_id: 84532) # live on-chain balances
```

`delete` only deactivates (the same as `update(active: false)`; payments name the
address, so the row stays). Either way the account's **only active wallet** is
refused with 422 `last_active_wallet` — login resolves the account from a wallet,
so an account with none could neither act nor add one back. Another wallet must
be active first.

**Switching a wallet back on.** Every switch-off records who did it in the wallet's
`deactivated_by`: `"owner"` (a session signed in with that wallet) or `"operator"`
(an operator session); `nil` while active, and on a switch-off older than the record.
A deactivated wallet's session is read-only (403 `wallet_deactivated`) except for one
write: `update(account_id, id, active: true)` on its **own** wallet, which switches it
back on when its owner switched it off. A wallet an operator switched off (or with
`deactivated_by: nil`) raises 403 `wallet_deactivated_by_operator`: an operator's
switch-off revokes the key, so only an operator lifts it. The flip side: a wallet its
owner switched off can be switched back on by whoever holds its key, so a definitive
revocation (a leaked key) must come from an operator.

**A session is bound to the wallet it signed in with.** Reads (`list`, `get`,
`balances`) are account-wide, but `update`, `delete` and the token-holding methods
act only on the session's own wallet: another wallet of the same account is
refused with 403 `not_your_wallet`. An operator session is exempt.

> **Adding a wallet is currently unavailable.** The gateway answers every
> `wallets.create` with 403 `wallet_add_unavailable`. It returns with the merchant
> wallet-management section, which keeps the request shape and the proof below.

**Registering a wallet needs a SIWE proof-of-ownership of the address being
added**, not merely the session JWT. `auth.prove_address` runs that handshake and
returns the `message` + `signature` to splat into `create`. Sign with **the added
wallet's own key**, not the session key: the gateway rejects a signature that does
not recover to `address` (422), and an address already registered anywhere (409 —
addresses are globally unique). This is what lets one account control several
payee wallets.

```ruby
proof = client.auth.prove_address(private_key: added_wallet_key, domain: "api.rail0.xyz")
client.wallets.create(account_id, address: "0x…", **proof, label: "Treasury")
```

The proof is **purpose-bound**, and a login proof will not do — the gateway pins
each endpoint to one statement and refuses the others with 422
`siwe_purpose_mismatch`:

| Endpoint | Statement | Constant |
|---|---|---|
| `POST /auth` | `Sign in to RAIL0` | `Rail0::Resources::Auth::LOGIN_STATEMENT` |
| `POST /accounts/:id/wallets` | `Add this wallet to your RAIL0 account` | `Rail0::Resources::Auth::WALLET_LINK_STATEMENT` |
| `POST /auth/revoke_all` | `Sign out of RAIL0 everywhere` | `Rail0::Resources::Auth::REVOKE_ALL_STATEMENT` |

That is a security boundary rather than a label: a login signature is handed out
on every sign-in, so a wallet-link endpoint that accepted one would let anyone
holding a captured login proof bind that address to their **own** account.

Which tokens a wallet accepts — this is what `payment_methods` then exposes to
buyers, so it is the last step of merchant onboarding:

```ruby
holding = client.wallets.add_token(account_id, id_or_address, chain_id: 84532, token: "0x…", default: true)
client.wallets.enable_token(account_id, id_or_address, holding[:token_id])
client.wallets.disable_token(account_id, id_or_address, holding[:token_id])  # keeps the holding
client.wallets.remove_token(account_id, id_or_address, holding[:token_id])   # 204, soft delete
```

`add_token` is idempotent by (wallet, chain, token): re-adding an existing holding
re-enables it and answers 200 instead of creating a second row. The id passed to
the other three is the **token's** UUID (`token_id` on the holding), not an id of the
holding row and not the token address — the gateway looks the holding up by (wallet, token).

While the wallet accepts other tokens, its active **default** holding cannot be disabled or
removed — that would leave it with no preferred payment method — and the gateway answers
422 `default_payment_method`. Make another token the default first
(`add_token(..., default: true)` demotes the old one in the same transaction), then disable
or remove it. The **last** active holding can be disabled even as the default: the wallet
then accepts nothing, and the next holding enabled becomes the default.

## Payments

```ruby
client.payments.create(params, idempotency_key: nil)  # or keyword fields
# Reusing a key for DIFFERENT terms raises Rail0::ApiError with code
# "idempotency_key_reused" (422) instead of returning the first payment.
client.payments.get(id)
client.payments.update(id, description: "Order #42")  # → the payment, same shape as get
client.payments.update(id, description: nil)          # nil (or "") clears it
# The payee's own fields (the payer gets 403 not_the_payee): an internal note never shown
# to the payer, and the payment's identifier in the merchant's system. Only what you pass
# is sent.
client.payments.update(id, merchant_note: "refund agreed by email")
client.payments.update(id, reference: "ORD-1042", reference_origin: "commercelayer")
# The description is the only editable field: off-chain, so any status, settled included.
# Payer or payee only (a non-participant gets 404); over 255 characters is a 422.
client.payments.list(status: "authorized", disputed: false, chain_id: 84532, sort: "-created_at")
client.payments.list(status: %w[authorized expired])  # any of several states → ?status=authorized,expired
client.payments.list(operation: "refund")            # payments with at least one refund transaction
# The operator's cross-account list (admin only, 403 otherwise): every payment on the
# gateway, same filters, plus three that exist only there — the payee account, whether a
# last_error_code is set, and authorized payments whose hold lapses within N SECONDS.
client.payments.list(scope: "all", has_error: true)
client.payments.list(scope: "all", expiring_within: 24 * 3600)
client.payments.list(scope: "all", account_id: "019f…")
client.payments.transactions(id, operation: "capture")
client.payments.transactions(id, status: %w[submitting submitted])  # on its way to the chain
# `operation` on both takes Payments::TRANSACTION_OPERATIONS — dispute and close_dispute included.
client.payments.redrive(id, transaction_id)           # re-enqueue a stuck broadcast (payee, or an operator)
# Offer `redrive` on the row's `redrivable` flag — the same predicate the gateway guards
# the route with — and not on `status == "pending"`: a pending row holding no signed
# transaction is not redrivable, and there the next step is submitting the signature, not
# retrying a send that never happened.
# Each row carries the on-chain gas data (gas_used, effective_gas_price, gas_cost) and
# `sender`: the address the gateway RECOVERED from the signature at submit. Null for a
# report-by-hash submit, where the wallet broadcast it itself and the gateway held no
# signature — which is why a `release` (payer OR payee) is only counted as the merchant's
# gas when that field names one of its wallets.
client.payments.sign(id, { signature: "0x…" })
client.payments.disputes(id, status: "open")   # one payment's dispute history

# Account-level: every dispute (open AND closed) across your payments, each with
# the parent payment embedded. A closed dispute drops out of the payments
# `disputed` filter (current-state) but still appears here.
client.disputes.list(status: "closed", sort: "-opened_at")
```

`payments.list`/`transactions`/`disputes` and `disputes.list` return a paginated
`{ data:, meta: { page:, per_page:, total: } }` envelope.

`status:` on `payments.list` and `payments.transactions` takes one value or an Array; an
Array is sent comma-separated and matches **any** of the listed states. An empty Array is
dropped like `nil` (no filter). An unknown value raises `Rail0::ApiError` 400
`validation_failed`, naming it. Any query filter given an Array is sent the same way.

Every payment row carries `chain_id` and `decimals`, list rows included (and the payment
embedded in `disputes.list`). Amounts (`amount`, `capturable_amount`, `refundable_amount`)
are in base units: divide by `10**decimals` to render them, with no `tokens.list` join and no
`get(id)` per row. `decimals` is `nil` only when the gateway cannot resolve the token (a
contract it has not loaded, a token deleted outright). Fall back to `tokens.list` then,
matching on `token` **plus** `chain_id`, since an address alone identifies a token only
within one chain.

```ruby
BigDecimal(row[:amount]) / (10**row[:decimals])  # "100000000", 6 → 100.0
```

Every payment row also carries `in_flight`: `true` while one of its transactions is on its
way to the chain, meaning `submitting`, `submitted`, or `pending` holding its signed
transaction (the `redrivable` rows). A `pending` row still waiting for its signature does not
count, nor do `confirmed`/`failed` rows. While it is true the balances are about to move, so
disable further actions on the payment. It comes on list rows too, which embed no
transactions, so a bulk action can skip busy rows without a `get(id)` each.

### Waiting for an operation to settle

```ruby
payment = client.payments.wait_until_settled(rail0_id)                  # until in_flight is false
payout  = client.payouts.wait_until_settled(id, timeout: 600, interval: 5)  # until confirmed or failed
```

Both read at once, then every `interval` seconds (default 3) for at most `timeout` (default
300), and return the last record. **Settled is not success**: read `status` and
`last_error_code` on a payment, `status` and `error_code` on a payout. A read that fails for
the network, a 429 (its `Retry-After` is honored) or a 5xx is tried again; any other error is
raised at once. At the deadline they raise `Rail0::WaitTimeoutError`, with the `id` and the
`last` record read: the operation may still complete.

### Refund (two-phase EIP-3009)

```ruby
# Phase 1 — amount only → returns a signing payload for the payee to sign.
#           The authorization is checked against the payment and the refund amount
#           (payment = client.payments.get(rail0_id)) before the key signs it.
p1  = client.payments.refund_prepare(rail0_id, amount: "20.00")
sig = Rail0::Signing.sign_signing_payload(p1[:signing_payload], MERCHANT_PRIVATE_KEY,
                                          payment: payment, amount: "20.00")

# Phase 2 — amount + signature → returns the unsigned on-chain tx.
p2  = client.payments.refund_prepare(rail0_id, amount: "20.00", signature: sig.to_hex)
raw = Rail0::Signing.sign_transaction(p2[:unsigned_transaction], MERCHANT_PRIVATE_KEY,
                                      payment: payment, operation: "refund", amount: "20.00")
client.payments.refund(rail0_id, { signed_transaction: raw })
```

Phase 2 also takes an optional `reason:` — `requested_by_customer`, `order_cancelled`,
`returned`, `out_of_stock`, `duplicate`, `fraudulent`, `other` (anything else is 422
`unknown_refund_reason`) — and `note:` (a short message to the payer, at most 255
characters; 422 `invalid_refund_note` beyond). Both are off-chain, not signed, and visible to
both parties; the refund transaction reads them back as `refund_reason`,
`refund_reason_description` and `refund_note`:

```ruby
client.payments.refund_prepare(rail0_id, amount: "20.00", signature: sig.to_hex,
                                         reason: :returned, note: "Item came back")
```

### Disputes (payer-driven)

> **Operations go through the gateway.** The gateway mirrors only the operations it prepared. A dispute, close-dispute, capture, void, refund or release sent to the RAIL0 contract directly — outside this SDK's prepare/submit calls — happens on-chain, but the payment's status and balances on the gateway do not change and no webhook is sent; a merchant is not told about a dispute its buyer opened that way. The gateway records it for its operators as a sync error (`external_operation`).

Disputes are signed on-chain by the payer and follow the same prepare → submit
pattern. Like the rest of `/payments` they need a session, but the payer's
account-less SIWE login is enough:

```ruby
payment = client.payments.get(rail0_id)
prep = client.payments.dispute_prepare(rail0_id, reason: "not_received") # reason optional
raw  = Rail0::Signing.sign_transaction(prep[:unsigned_transaction], BUYER_PRIVATE_KEY,
                                       payment: payment, operation: "dispute")
client.payments.dispute(rail0_id, { signed_transaction: raw })
# … later …
prep = client.payments.close_dispute_prepare(rail0_id, reason: "withdrawn") # or omit reason:
raw  = Rail0::Signing.sign_transaction(prep[:unsigned_transaction], BUYER_PRIVATE_KEY,
                                       payment: payment, operation: "close_dispute")
client.payments.close_dispute(rail0_id, { signed_transaction: raw })
```

#### Dispute reasons

`reason:` is **optional** on both prepares. Omit it (or pass `nil` or a blank string) and
the SDK leaves `reason` out of the request: the dispute is opened/closed with no reason,
the calldata carries the zero bytes32 (the gateway also accepts the zero word explicitly),
and it reads back as `No reason given`. When given, it is a code from the gateway's
dispute-reason dictionary (a String or a Symbol) or exactly that code's bytes32,
`keccak256("rail0.dispute.<code>")`, which is what the contract stores. Anything else — any
other non-zero bytes32, a code from the other list, or the system-only `full_refund` — is
refused 422 `unknown_dispute_reason`.

| Kind | Codes |
|------|-------|
| Open (`dispute_prepare`) | `not_received`, `not_as_described`, `damaged_or_defective`, `duplicate`, `incorrect_amount`, `cancelled`, `refund_not_received`, `unauthorized`, `other` |
| Close (`close_dispute_prepare`) | `resolved_with_merchant`, `withdrawn`, `item_received`, `other` |
| System (never sent; read back only) | `full_refund` — a full refund auto-closed the dispute |

`Rail0::DisputeReasons` carries the dictionary as constants, generated from the gateway's
`DisputeOpenReason` / `DisputeCloseReason` / `DisputeSystemCloseReason` schemas:

```ruby
Rail0::DisputeReasons::OPEN                        # [Reason(code:, description:, bytes32:), …]
Rail0::DisputeReasons.codes(:close)                # ["resolved_with_merchant", "withdrawn", …]
Rail0::DisputeReasons.find(:open, "not_received")  # Reason, or nil (also by bytes32)
Rail0::DisputeReasons.valid?(:close, "full_refund") # false: system-only
Rail0::DisputeReasons.valid?(:open, nil)           # true: no reason is accepted
Rail0::DisputeReasons.none?(Rail0::DisputeReasons::ZERO_BYTES32) # true: nil, blank or zero
Rail0::DisputeReasons.description_for(:open, "0x00…00") # "No reason given" (the zero word)
Rail0::DisputeReasons.description_for(:open, "0x12…34") # "Unrecognised reason"
```

Lookups take a kind because the lists overlap: `other` is both an open and a close reason.

A dispute read back (`payments.disputes`, `disputes.list`) carries the decoded reason next
to the raw bytes32: `reason_code` / `reason_description`, and `close_reason_code` /
`close_reason_description` once closed (`close_reason_code` may be `full_refund`). A
dispute with no reason (the zero bytes32) has `reason_code: nil` and
`reason_description: "No reason given"`; a non-zero bytes32 outside the dictionary — a
dispute opened on the contract directly — is kept verbatim in `reason`, with
`reason_code: nil` and `reason_description: "Unrecognised reason"`.

### Generic prepare/submit

Every wrapper delegates to the generic form, useful for dynamic operations:

```ruby
client.payments.prepare(id, "capture", { amount: "1" })
client.payments.submit(id, "capture", { signed_transaction: raw })
client.payments.submit_by_hash(id, "capture", { transaction_hash: "0x…" })
```

## Payouts (JWT)

A payout moves the merchant wallet's balance to a **payout destination** — a deposit
address at an exchange, Circle Mint, an off-ramp provider or your own custody. It is a
plain ERC-20 `transfer(address,uint256)` from the wallet, signed by the destination's own
wallet; rail0 never holds the key. Destination amounts (`min_amount`) are **base-unit**
strings; the `*_formatted` fields beside them carry the human decimals.

### 1. Register a destination (with the confirmation)

Generate the deposit address at the venue **with the network set to the payout's chain**,
note the venue's minimum deposit, then register it. The minimum is required, as exactly one
of `min_amount:` (the venue's figure in base units, from its deposit page) or
`no_minimum: true` (the merchant states the venue has none). Neither, a blank figure, or both
raise `ArgumentError` before anything is sent, and nothing is defaulted: a minimum nobody
looked up is how a deposit gets lost. `confirm_details:` is required and has
no default: `true` is the merchant's acceptance of the gateway's `details_v1` text
(`Rail0::Resources::PayoutDestinations::CONFIRM_DETAILS_TEXT`), recorded with who and when:

> I have checked the address, network, token and minimum deposit on the venue's deposit
> page and confirm they are correct. Funds sent to a wrong address or network, or below the
> venue's minimum, may be permanently lost and cannot be recovered by rail0.

Show that text and pass the merchant's answer; anything but `true` is 422
`confirmation_required` and nothing is saved.

`label:` is required too: the name the merchant knows the destination by. The gateway trims
it, and it must be unique among the account's live destinations, compared without regard to
case (409 `payout_destination_label_taken`; deleting a destination frees its label). A blank
or whitespace-only label raises `ArgumentError` before anything is sent (the gateway's 422
`label_required`).

```ruby
dest = client.payout_destinations.create(
  wallet_id: WALLET_ID,               # the session's own wallet (uuid or address)
  chain_id: 5042002, token: USDC, address: VENUE_DEPOSIT_ADDRESS,
  label: "Kraken",                    # required, unique per account (case-insensitive)
  min_amount: "5000000",              # the venue's minimum, base units (5 USDC) — or no_minimum: true
  confirm_details: merchant_accepted  # true only once the merchant accepted the text above
)
dest[:status]                         # => "unverified"

client.payout_destinations.list(status: "verified")       # paged like payments
client.payout_destinations.list(include_deleted: true)     # deleted ones too (deleted_at set)
client.payout_destinations.get(dest[:id])
client.payout_destinations.events(dest[:id])               # audit trail, newest first
```

### 2. Prove it: proof → confirm

An unverified destination can receive the **proof** amount at most: a small test transfer
(the gateway's proof amount, raised to `min_amount` when that is higher). Send it, wait for
it to confirm on-chain, check that the venue **credited** it, then confirm:

```ruby
proof = client.payouts.prepare(destination_id: dest[:id], purpose: "proof")
# amount: is the proof you expect: one base unit, or the destination's minimum when higher.
client.payouts.sign_and_submit(proof, MERCHANT_PRIVATE_KEY,
                               destination: dest, amount: "0.000001", decimals: 6)
client.payouts.wait_until_settled(proof[:id])              # status "confirmed"? then check the venue
client.payout_destinations.confirm(dest[:id])              # => status "verified"
```

### 3. Pay out: prepare → verify → sign → submit

`amount` is a **human decimal** (a String, or a `BigDecimal`, sent as a plain decimal) or
`"all"` (the balance minus what is kept back, below). A payout
below the destination's `min_amount` is refused 422 `payout_below_minimum`.

```ruby
payout = client.payouts.prepare(destination_id: dest[:id], amount: "250.00")
client.payouts.sign_and_submit(payout, MERCHANT_PRIVATE_KEY,
                               destination: dest, amount: "250.00", decimals: 6)
# 202, now "submitted"; client.payouts.wait_until_settled(payout[:id]), or the
# payouts.confirmed / payouts.failed webhooks, tell when it settles
```

`sign_and_submit` is `Rail0::Signing.sign_payout` + `payouts.submit`. Before the key touches
the prepared `unsigned_transaction`, `Rail0::PayoutVerify.verify` holds it to exactly:
`to` = the payout's token, `value` 0, `chain_id` = the payout's chain, and calldata
`0xa9059cbb` + abi(the payout's address, the payout's base-unit amount) with nothing
trailing. With `destination:` the payout must also be for that registered destination
(chain, token, address); with `amount:` + `decimals:` its amount must be exactly the one you
asked for. Anything else raises `Rail0::TxVerify::RefusedSignature` and nothing is signed or
sent. There is no blind form.

The two steps apart, or the other way to send:

```ruby
raw = Rail0::Signing.sign_payout(payout, MERCHANT_PRIVATE_KEY, destination: dest,
                                 amount: "250.00", decimals: 6)
client.payouts.submit(payout[:id], { signed_transaction: raw })   # the gateway broadcasts

# A wallet that signs and broadcasts itself: verify, send, then report the hash.
Rail0::PayoutVerify.verify(payout[:unsigned_transaction], payout: payout, destination: dest,
                           amount: "250.00", decimals: 6)
client.payouts.submit_by_hash(payout[:id], { transaction_hash: "0x…" })

client.payouts.resend(payout[:id])  # re-broadcast the stored signed bytes (after a 502)
client.payouts.cancel(payout[:id])  # an UNSIGNED pending payout only
client.payouts.list(status: %w[pending submitted], purpose: "payout")
client.payouts.events(payout[:id])
```

One pending payout per destination: preparing again replaces it while it is unsigned. Once
a signed transaction is stored, it may still be mined, so it cannot be re-prepared or
cancelled (409 `payout_already_signed`): `resend` it and let it settle.

A runnable end-to-end flow (register → proof → confirm → payout → wait) is in
[`examples/06_payouts.rb`](examples/06_payouts.rb).

### Minimum, reserves, disable and delete

- **Minimum** (`min_amount`): the venue's minimum deposit. Below it the venue may never
  credit a transfer, so the gateway refuses it. It is required and explicit: a figure
  (`"0"` included), or `no_minimum: true` when the venue has none — the destination then
  reads `no_minimum: true` with `min_amount` nil (`no_minimum: false` with a nil `min_amount`
  is a destination registered before the minimum was asked: never stated). A blank figure,
  or a figure beside `no_minimum: true`, raises `ArgumentError` (the gateway's
  `minimum_required` / `minimum_conflict`). A minimum is capped at **100 units of the
  destination's token** (e.g. `"100000000"` for 6-decimal USDC): the proof transfer is at
  least the minimum, so a higher one is refused on register and update with 422
  `minimum_too_high`. Changing either needs the same confirmation, and
  raising the minimum above the latest proof takes the verification away (prove it again):

  ```ruby
  client.payout_destinations.update(dest[:id], min_amount: "10000000", confirm_details: merchant_accepted)
  client.payout_destinations.update(dest[:id], no_minimum: true, confirm_details: merchant_accepted) # none
  ```

- **Reserves**: what a payout keeps back in the wallet is decided at payout time, not stored
  on the destination. The **refund reserve** is the refundable balance of the wallet's
  payments in this token still inside their refund window (a refund is pulled from the payee
  wallet, so an emptied wallet fails it). The **gas reserve**, only on a chain whose gas is
  paid in this very token (Arc's USDC, `native_gas`), is the gas for those refunds and for
  capturing the open authorizations plus a base of new captures; `"0"` elsewhere. On such a
  chain the payout's own fee (`gas_allowance`) is always kept back too. `reserves` shows the
  figures right now, with `available`: what `"all"` moves with both reserves kept:

  ```ruby
  r = client.payout_destinations.reserves(dest[:id])
  r[:refund_reserve_formatted]  # => "40.00"   (r[:refundable_payments] payments)
  r[:gas_reserve_formatted]     # => "0.12"
  r[:available_formatted]       # => "960.00"  what amount: "all" moves
  ```

  Both reserves are kept by default. A payout can opt out of either (a refund or capture after
  it may then fail for lack of funds); the payout records what it kept back in
  `refund_reserve` / `gas_reserve` (base units, nil for a proof):

  ```ruby
  client.payouts.prepare(destination_id: dest[:id], amount: "all", keep_refund_reserve: false)
  client.payouts.prepare(destination_id: dest[:id], amount: "all", keep_gas_reserve: false)
  ```

- **Rename**: `label:` renames it, under the same rules as on create: never blank
  (`ArgumentError` here, 422 `label_required` at the gateway) and unique per account,
  case-insensitive (409 `payout_destination_label_taken`):

  ```ruby
  client.payout_destinations.update(dest[:id], label: "Kraken main")
  ```

- **Disable and delete**: `active: false` disables a destination (`true` re-enables it with
  the verification it had). `delete` removes it from the lists and frees its payment method
  (one destination per token and chain, so another address can be registered there) and its
  label; the row is kept (`get` and `events` still read it, with `deleted_at` set
  and `status` `"disabled"`). Either settles a pending payout first: an unsigned one is
  cancelled, a signed one refuses with 409 `payout_already_signed`.

  ```ruby
  client.payout_destinations.update(dest[:id], active: false)  # disable (true re-enables)
  client.payout_destinations.delete(dest[:id])                 # soft delete, own wallet only
  ```

## Events (JWT)

The account's event feed — `GET /events`, own account only: the webhook topics as a list to
**poll**, whether or not a webhook subscribes to them. Each item is the body a webhook
delivery of that event POSTs (`id`, `emitted_at`, `topic`, and `payment` + `transaction`,
`payout` or `payout_destination`), with the same `id` — dedupe on it when you use both.
Pages are **oldest first**.

```ruby
after = last_handled_id   # nil the first time (or pass since: "2026-12-21T00:00:00Z")
loop do
  page = client.events.list(after: after, topic: %w[payments.captured payouts.failed])
  page[:data].each { |event| handle(event) }
  after = page[:data].last&.dig(:id) || after
  break unless page[:meta][:next_cursor]
end
```

`meta[:next_cursor]` is set when more events are waiting (ask again at once); without it you
have caught up — ask again later with the last id. Events are kept 30 days and appear about
two seconds after they happen; the subject is read when the page is served (nil if it no
longer exists).

## Webhooks (JWT)

One subscription carries a **set** of topics (see `Rail0::Resources::Webhooks::TOPICS`):
one shared secret and one circuit breaker for all of them, with each delivery naming the
event that fired in `X-Rail0-Topic`. Two subscriptions for the same `callback_url` must not
overlap — the gateway answers 409 and names the topic that collided. The payout topics —
`payouts.confirmed`, `payouts.failed` (the reason is the payout's `error_code`) and
`payout_destinations.verified` — carry the same envelope (`id`, `emitted_at`, `topic`) with
the subject under `payout` or `payout_destination` instead of `payment`/`transaction`.

```ruby
hook = client.webhooks.create(
  name: "order-lifecycle", callback_url: "https://merchant.example/hook",
  topics: ["payments.authorized", "payments.captured", "payments.voided", "payments.refunded"]
)
hook[:shared_secret]                 # shown once — verify delivery signatures with it

# `topic:` is singular here on purpose: which subscriptions deliver THIS event.
client.webhooks.list(topic: "payments.captured", active: true)
client.webhooks.get(id)
client.webhooks.update(id, callback_url: "https://new.example/hook")
# topics REPLACES the set, so this is also how a topic is removed. The secret is untouched.
client.webhooks.update(id, topics: ["payments.captured", "payments.refunded"])
client.webhooks.enable(id)
client.webhooks.disable(id)
client.webhooks.rotate_secret(id)    # returns a fresh shared_secret
client.webhooks.reset_circuit(id)
client.webhooks.test(id)   # signed webhooks.test event now → { delivered:, response_code:, … }; not logged
# status is "delivered" or "failed" only; payment_id takes a UUID or a rail0_id.
client.webhooks.event_callbacks(id, status: "failed", response_code: "500")
client.webhooks.redeliver(id, callback_id)  # 202 { status: "queued" } — replay one delivery
client.webhooks.delete(id)           # 204
```

Every delivery's `payment` object carries `capturable_amount` (base units) and
`authorization_expiry` (epoch seconds), whatever the topic. That is what makes
`payments.authorization_expiring` actionable. The gateway sends it **once per payment**, a
configurable notice (24h by default) before `authorization_expiry`, for a payment that can
still be captured (`authorized`, `partially_captured`, `partially_refunded`) and still holds
escrow. It is the last chance to capture; `payments.expired` says the chance has gone. Its
`transaction` is `null`, and the time left is `authorization_expiry` minus the event's
`emitted_at` (ISO-8601). There is no separate field for it because it would be stale on
every retry:

```ruby
event = JSON.parse(raw, symbolize_names: true)
if event[:topic] == "payments.authorization_expiring"
  payment   = event[:payment]
  secs_left = payment[:authorization_expiry] - Time.iso8601(event[:emitted_at]).to_i
  # capture payment[:capturable_amount] (base units) within secs_left, or let it expire
end
```

`redeliver` replays a recorded delivery's exact payload — the same event id, so a receiver
that already processed it deduplicates — under a fresh signature. It is the way back for
events lost while the circuit breaker was open. Delivery is async and the dispatcher drops
anything for an inactive webhook, so `enable` (if disabled) or `reset_circuit` (if the
breaker opened) **first**, or the 202 is answered and the replay silently dropped.

### Verifying a delivery

Every delivery carries `X-Rail0-Topic`, `X-Rail0-Timestamp` and
`X-Rail0-Signature` — a hex HMAC-SHA256 over `"{timestamp}.{body}"` keyed by the
webhook's `shared_secret`.

```ruby
# Rack / Rails controller
def receive
  raw = request.body.read

  unless Rail0::WebhookSignature.verify(
    body:      raw,                                     # the RAW body, not a re-serialised hash
    signature: request.headers["X-Rail0-Signature"],
    previous_signature: request.headers["X-Rail0-Signature-Previous"], # during a rotation
    timestamp: request.headers["X-Rail0-Timestamp"],
    secret:    ENV.fetch("RAIL0_WEBHOOK_SECRET")
  )
    return head :unauthorized
  end

  handle(JSON.parse(raw, symbolize_names: true))
  head :ok
end
```

The timestamp is inside the signed string on purpose, and `verify` rejects one
outside ±300s (`tolerance:` to change it) **even when the digest matches** — that
window is what bounds a replay of a captured delivery. Pass the body exactly as
received: re-serialising a parsed hash changes key order and whitespace, and the
digest with it. Comparison is constant-time.

**Rotating the secret without a gap.** After `rotate_secret` the gateway keeps the
replaced key for a grace window (`WEBHOOK_SECRET_GRACE`, one hour by default): inside it
every delivery carries `X-Rail0-Signature` under the new key **and**
`X-Rail0-Signature-Previous` under the old one, so an endpoint verifies with whichever key
it has deployed and nothing in flight at rotation becomes unverifiable. Pass that header as
`previous_signature:`, as above, and the delivery passes under either: deploy the new secret
at your pace within the window. The old key signs only, and is never honoured past the
window. A second rotation inside it drops the oldest key.

## Account (JWT)

```ruby
# The caller's OWN profile. The gateway guards /accounts/:id with an ownership check
# (a JWT whose account matches the path), so there is no way to read another
# merchant's account — and an id that is not an account answers 404 exactly as
# another account's id does, so the pair says nothing about existence.
client.accounts.get(account_id)
# => { id: "019f…", name: "Test Merchant", email: "merchant@rail0.test", priority_tip: true,
#      email_notifications: ["payments.disputed", "payments.authorization_expiring", …],
#      created_at: "2026-08-01T00:00:00Z", updated_at: "2026-08-20T00:00:00Z" }

# Update the same profile — only the fields passed are sent.
client.accounts.update(account_id, email: "ops@merchant.example")
client.accounts.update(account_id, name: "Merchant Ltd", email: "ops@merchant.example")
client.accounts.update(account_id, priority_tip: false)   # minimum tip on the account's own transactions
# Payment windows of NEW payments: seconds, or :default (sent as null) for the gateway default.
client.accounts.update(account_id, authorization_ttl: 2 * 86_400, refund_ttl: :default)
# Emailed events: a list of topics ([] = no mail), or :default (sent as null).
client.accounts.update(account_id, email_notifications: %w[payments.disputed payouts.failed])
```

`email` is in the response because the holder is this endpoint's only possible caller.

`update` needs at least one of `name`/`email`/`priority_tip`/a payment window/`email_notifications` (it raises `ArgumentError`
before sending an empty PATCH, which the gateway would answer with 400). Name and email are
unique across accounts, so a value another account holds answers **409**. It is a write on
the account, so a deactivated wallet (403 `wallet_deactivated`) or account (403
`account_deactivated`) cannot make it. The gateway's `active` field is operator-only and not
exposed here.

**`priority_tip`** is the fee setting of the account's **own** transactions (authorize,
capture, void, release, refund): `true`, the default, tips the network's suggested priority
fee; `false` uses the chain's minimum tip (0 on most chains, 25 gwei on Polygon PoS/Amoy) —
cheaper, slower to confirm under load. The buyer's dispute/close-dispute never read it.

**Payment windows** — `authorization_ttl` (how long an authorization can be captured) and
`refund_ttl` (how long a payment can be refunded or disputed), in seconds — are the deadlines
the account's **new** payments are created with: its own value, or the gateway default. The
profile's `payment_windows` says which, and the bounds; outside them, or with the refund
window less than `min_refund_window` (one day) past the authorization, the gateway answers
**422** `invalid_payment_windows`. A payment's deadlines are signed into it, so a change moves
only the payments created afterwards.

**Email notifications** — `email_notifications` lists the events emailed to the account's
contact address, as webhook topics. Only exceptions are emailed:
`email_notification_options[:available]` lists what can be chosen (disputes, expiring and
expired authorizations, failed payments and payouts, confirmed payouts, verified
destinations), `[:default]` the set an account is on until it chooses, and `[:custom]`
whether it chose. A topic outside `available` is **422** `invalid_email_notifications`.

The account's wallets are a collection under the same path (`client.wallets`), and
buyer-facing discovery is `client.payment_methods`.

## Analytics (JWT)

Account-scoped: the numbers are the merchant's own, so a buyer's account-less token is
refused with `account_required`.

These methods return the parsed JSON as-is, so what follows is the contract — there is no
typed wrapper between your code and the gateway.

```ruby
kpis = client.analytics.summary(status: "captured")
# => { orders: 42, disputed: 1, refund_rate: 0.07, dispute_rate: 0.02,
#      failed_rate: 0.05, by_status: { captured: 40, refunded: 2 },
#      volume: [...], gas: [...], gas_by_status: [...], gas_by_operation: [...] }

# Volume is per (token, chain) and always present — amounts in different tokens (or the
# same symbol on different chains) are different units, so they are grouped rather than
# added. `settled`/`escrowed` say where the money IS (the on-chain residuals the indexer
# mirrors); `captured`/`refunded` say what HAPPENED (the confirmed transactions). All are
# base-unit integer strings — format with the row's `decimals`.
kpis[:volume].first
# => { chain_id: 84532, chain_name: "Base Sepolia", token: "0x…", symbol: "USDC",
#      decimals: 6, orders: 12, gross: "12000000", settled: "9000000",
#      escrowed: "0", captured: "12000000", refunded: "3000000" }

# Gas is per CHAIN and in that chain's NATIVE token (decimals 18, never the payment
# token), so it is never summed across chains: Base ETH and Polygon POL are different
# currencies. `wasted` is gas an on-chain revert burned — money spent for nothing — and
# `orders` is the denominator for the average cost of an order.
kpis[:gas].first
# => { chain_id: 84532, chain_name: "Base Sepolia", symbol: "ETH", decimals: 18,
#      orders: 12, spent: "72000", wasted: "10000", confirmed: 14, failed: 2,
#      confirmation_secs: 45 }
# confirmation_secs is the mean broadcast->confirmation for THAT chain (weighted by its
# confirmations), nil when none confirmed — not 0, which would read as instant.

# Why the failures failed, commonest first. failed_rate says how much fails; this says what
# to act on: a revert is a state problem, a rejection that never reached the chain is a
# wallet problem.
kpis[:failures]
# => [{ code: "insufficient_gas_funds", transactions: 2 }, { code: "nonce_too_low", … }]

# The same rows regrouped, each with the `key` naming the cut; every cut adds back up to
# its chain's `gas` row. `orders` is nil on the operation cut — one order spans several
# operations — and the status cut is a SNAPSHOT: an authorize's gas sits under
# "authorized" until you capture, then under "captured".
kpis[:gas_by_status].first   # => { key: "captured", spent: "62000", orders: 2, … }
kpis[:gas_by_operation].first # => { key: "capture", spent: "20000", orders: nil, … }

# `failed_rate` is per resolved TRANSACTION, not per order: one order can carry several
# attempts, and a retried capture that eventually confirms is what it exists to surface.

client.analytics.timeseries(interval: "day", from: "2026-07-01T00:00:00Z")
# => [{ bucket: "2026-07-01T00:00:00Z", orders: 3, volume: nil }, …]  oldest first
# A bucket is ONE number, so it can carry volume only when both token and chain_id are
# filtered; otherwise `volume` is nil. "day" (default), "week" or "month" — no hourly.

client.analytics.breakdown(by: "chain")
# => [{ key: "Base Sepolia", chain_id: 84532, orders: 9 }, …]
# by: token | chain | mode | status | operation

# "operation" is the one dimension that groups the merchant's own CONFIRMED transactions
# rather than payments, so it reports both counts: `transactions` is how often it ran (a
# partial capture runs several times on one order), `orders` how many it touched.
client.analytics.breakdown(by: "operation")
# => [{ key: "capture", orders: 1, transactions: 2 }, …]
```

All three take the same filters — `mode`, `status`, `token`, `chain_id`, `from`, `to`,
`payee` — so the same question can be asked at three resolutions: one total, a series over
time, a split by dimension. Figures cover all of the account's wallets unless `payee` pins
one of them (a 0x address the account owns — another address is refused with 403, a
malformed one with 400):

```ruby
client.analytics.summary(payee: "0xYourWallet…")
```

`from`/`to` filter the payment's CREATION date, which matters when reading
gas: a payment created in one period and captured in the next books its capture gas in the
first.

## Signing helpers (`Rail0::Signing`)

Requires the `eth` gem. No private key ever leaves your process.

| Method | Use |
|--------|-----|
| `sign_signing_payload(signing_payload, signer, payment:, amount: nil)` | Verify the EIP-3009 payload from a create/refund response against the payment, then sign it verbatim — the recommended path, and the only one that follows the gateway across contract versions |
| `sign_payload(signer, signing_payload, payment: nil, amount: nil)` | The same signer; with `payment:` it is `sign_signing_payload`, without it signs blindly (**deprecated**) |
| `Rail0::PayloadVerify.verify(signing_payload, payment:, signer:, amount: nil)` | The payload pre-sign check on its own — run it before handing the payload to a browser wallet |
| `sign_transaction(unsigned_transaction, key, payment:, operation:, amount: nil, max_fee_wei: nil)` | Verify a prepare step's unsigned EIP-1559 transaction against the payment, then sign it; returns the 0x raw tx. Without `payment:` it signs blindly (**deprecated**) |
| `Rail0::TxVerify.verify(unsigned_transaction, payment:, operation:, amount: nil, signer: nil, max_fee_wei: nil)` | The pre-sign check on its own — for a signer that is not a local key |
| `sign_payout(payout, key, destination: nil, amount: nil, decimals: nil, max_fee_wei: nil)` | Verify a prepared payout's ERC-20 transfer (see [Payouts](#payouts-jwt)), then sign it; returns the 0x raw tx. No blind form |
| `Rail0::PayoutVerify.verify(unsigned_transaction, payout:, destination: nil, amount: nil, decimals: nil, signer: nil, max_fee_wei: nil)` | The payout pre-sign check on its own — for a wallet that broadcasts itself |
| `sign_transfer_with_authorization(signer, domain, params)` | Raw EIP-3009 `TransferWithAuthorization` signer, for talking to a token directly |

```ruby
require "rail0/signing"
payment = client.payments.create(chain_id: 84532, mode: "authorize", amount: "50.00", token: TOKEN,
                                 payer: BUYER, payee: MERCHANT)
sig = Rail0::Signing.sign_signing_payload(payment[:signing_payload], BUYER_PRIVATE_KEY,
                                          payment: payment.merge(chain_id: 84532, token: TOKEN), amount: "50.00")
client.payments.sign(payment[:rail0_id], { signature: sig.to_hex })
# A hostile payload — another `to`, a larger `value`, another token — raises instead:
#   Rail0::TxVerify::RefusedSignature: refusing to sign: the authorization is for
#   999999999999 base units but you asked for 50000000
```

**Pass `amount:` every time.** Without it the authorization is compared only with the amount
in the payment, which the same gateway sent, so a wrong one passes. Signing a payload, or a
proof payout, without it prints a warning on stderr, once per process.

**Limit the network fee with `max_fee_wei:`.** `sign_transaction`, `sign_payout` and
`payouts.sign_and_submit` then refuse a transaction whose `gas_limit` × `max_fee_per_gas`,
the most it can cost, is above it, or cannot be read. The unit is the smallest of the chain's
native currency: on Arc that is USDC with **18** decimals (not the token's 6), so 0.20 USDC
is `200000000000000000`. Without it nothing limits the fee. Gas prices move, so leave a margin:
on Arc Testnet this ceiling has been seen above 0.08 USDC.

```ruby
raw = Rail0::Signing.sign_transaction(prep[:unsigned_transaction], MERCHANT_PRIVATE_KEY,
                                      payment: payment, operation: "authorize",
                                      max_fee_wei: 200_000_000_000_000_000)
```

**The gateway builds the payload; you sign it verbatim.** `sign_signing_payload` takes the
typehash from the payload's `primaryType` and every field from its `message` — only
the gateway knows which contract version a payment lives on, and the version selects
the typehash and the EIP-712 domain (the field layout is EIP-3009's own, the same on
every version, which is why the check pins it). An unrecognised `primaryType`
raises rather than falling back, because a guessed typehash yields a *valid*
signature over the wrong digest, which fails only on-chain, after gas.

`sign_authorize` / `sign_charge` were removed for that reason — they rebuilt the
digest from a payment record. They raise with a pointer here.

### Signing without a raw key

`sign_signing_payload`, `sign_payload` and `sign_transfer_with_authorization` accept a
private-key String, an `Eth::Key`, or **any object responding to `#sign(digest)`** that
returns a 65-byte hex signature — a KMS or HSM client, a remote signer, a hardware-wallet
bridge. The SDK builds the EIP-712 digest and hands only that over, so the secret
need never be materialised as a String in your process:

```ruby
class KmsSigner
  def sign(digest) = MyKms.sign(key_id: KEY_ID, digest: digest)  # -> "0x…" (65 bytes)
  def address = KMS_KEY_ADDRESS  # what message.from is checked against
end

sig = Rail0::Signing.sign_signing_payload(payment[:signing_payload], KmsSigner.new, payment: payment, amount: "50.00")
```

The checked form needs the signer's address to compare with the authorization's `from`,
so a custom signer must also respond to `#address` (an `ArgumentError` says so otherwise).

`sign_transaction` is narrower on purpose: `Eth::Tx#sign` derives an EIP-155 `v`
from the chain id, so it needs a full `Eth::Key` (a String or an `Eth::Key`), not a
bare digest signer.

## Logging

Pass any callable as `logger` to receive a `Rail0::LogEntry` per request attempt.

```ruby
client = Rail0::Client.new(base_url: "https://api.rail0.xyz", logger: Rail0::DEFAULT_LOGGER)
# D, [...] DEBUG -- : [rail0] GET 200 https://.../payments/0x… 87ms

# Rail0::DefaultLogger is a Logger subclass, so it takes any Logger.new argument:
client = Rail0::Client.new(
  base_url: "https://api.rail0.xyz",
  logger:   Rail0::DefaultLogger.new("rail0.log", level: Logger::WARN)
)

# Or route into your own logger:
log = Logger.new($stdout)
client = Rail0::Client.new(
  base_url: "https://api.rail0.xyz",
  logger: ->(e) { e.error ? log.error("rail0: #{e.error}") : log.debug("rail0: #{e.method} #{e.status} #{e.duration_ms}ms") }
)
```

`Rail0::DefaultLogger` prints the bodies with `[redacted]` in place of every `token`,
`shared_secret`, `signature`, `signed_transaction`, `message`, `private_key` and
`authorization`, at any depth (a `token` that is an address, `0x` and 40 hex digits, is public and stays). **Your own
logger gets the bodies as they are**, session tokens and signatures included: mask them
before writing them anywhere.

A logger must respond to `#call`: a plain `Logger` raises `ArgumentError` when the client is
built. Whatever a logger raises later is dropped, and the request goes on.

## Error handling

Non-2xx responses raise `Rail0::ApiError`, carrying the gateway's code/title/detail
triple:

```ruby
begin
  client.payments.capture(rail0_id, { signed_transaction: raw })
rescue Rail0::ApiError => e
  e.status  # 422
  e.error   # "insufficient_token_balance" — branch on this, and only this
  e.title   # "Not enough balance" — a heading
  e.detail  # a sentence you can show a user verbatim (also e.message)
  e.hint    # this SDK's own extra advice, nil when it has none
  e.body    # the whole parsed error body, for the extras some codes carry
end
```

**`error` is the only field to branch on.** It is the specific condition, read from the
gateway's `code`.

An error answer that is not the gateway's (a proxy's HTML page, a body with no `code`) is an
`ApiError` too, with its status and the code `unknown_error`.

`body` is there for the extras: `payout_id` with `payout_in_progress`, for one. It is as
received, with nothing masked, and `nil` when it was not JSON.

`title` and `detail` come from the gateway's error catalogue, so the same condition always
reads the same way whichever endpoint surfaced it; `detail` is written to be shown to a
user as-is.

`hint` (or `Rail0.describe_error(code)`) is this SDK's own advice — a *supplement* to
`detail`, present only for codes with a next step worth adding. The codes span four
families, and the last two are the ones most requests actually hit, neither raised by
RAIL0 itself:

| Family | Examples |
| --- | --- |
| Request & state guards | `not_capturable`, `amount_exceeds_refundable`, `not_the_payee` |
| RAIL0 custom errors | `not_payee`, `already_captured`, `refund_expired` |
| Token reverts | `insufficient_token_balance`, `invalid_token_signature`, `authorization_already_used` |
| Broadcast rejections | `insufficient_gas_funds`, `nonce_too_low`, `replacement_underpriced` |

A failed transaction carries the same triple as `error_code`, `error_title` and
`error_detail`, whether it reverted on-chain or was refused before broadcast.

### A success that is not what was asked for

A 2xx whose body is not what the call expects raises `Rail0::UnexpectedResponseError`: HTML or
broken JSON, an object where a list belongs, a payment without its `id`. It carries `status`,
`http_method` and `path`, and never quotes the body. It is not an `ApiError`, nor the
`JSON::ParserError` that invalid JSON used to raise, and it is never retried.

On a write **the operation may have been carried out**: read the payment or payout back before
repeating it.

### Ids in request paths

Every id (and operation name) a method interpolates into a request path is
percent-encoded as ONE path segment, so a value carrying `/`, `?`, `#`, a space or
non-ASCII characters can never address a different route than the method names
(`payments.get("../webhooks/x")` requests `/payments/..%2Fwebhooks%2Fx`, not
`/webhooks/x`). The ids the gateway hands out — UUIDs, `0x` hex — are unchanged by it.
A value that is `nil`, empty, `"."` or `".."` is never a valid id, and would still
re-target the request once encoded, so the method raises `ArgumentError` before
sending anything.

## Configuration

```ruby
Rail0::Client.new(
  base_url:    "https://api.rail0.xyz",
  headers:     { "Authorization" => "Bearer …" }, # for JWT-protected endpoints
  timeout:     30,                                # seconds (default 30)
  max_retries: 0,                                 # retries of reads on network errors (default 0)
  retry_delay: 0.2,                               # base delay, doubles each attempt
  retry_on_429: false,                            # retry a rate limit (default false)
  retry_after_cap: 60,                            # longest Retry-After to honour, seconds
  logger:      Rail0::DEFAULT_LOGGER               # optional
)
```

### Rate limits

The gateway throttles two surfaces independently: the public, unauthenticated one **per
IP** (100 requests / 60s by default — SIWE nonce + verify, `/auth/revoke_all`, `/auth/revoke`,
`/payment_methods`, the catalog reads, `/health`) and everything authenticated **per session**, keyed on the
JWT's subject (300 / 60s). Over budget it answers **429** with `code: "rate_limited"` and
a `Retry-After`.

`Rail0::ApiError#retry_after` carries that header as whole seconds — nil on every other
error, and nil when the header is absent or unusable (not a number, or more than a day). Read it rather than guessing:

```ruby
begin
  client.payments.list
rescue Rail0::ApiError => e
  raise unless e.error == "rate_limited"
  sleep(e.retry_after || 5)   # the gateway's own pacing
end
```

Note what the number means: the gateway sends **the time left in the current window**
(the same value as `RateLimit-Reset`), not the window's length, so it is the wait itself.

`retry_on_429: true` makes the SDK do that waiting for you — Retry-After, clamped to
`retry_after_cap`, plus a little jitter (see `Rail0::Backoff`; callers sharing one session
are told the same number and would otherwise wake in lockstep). The jitter never shortens
a wait below what it is for: additive on the server's own number, and equal jitter — half
fixed, half random — on a guessed one. It is **off by default**
on purpose: an automatic sleep hides back-pressure from the process that could react to
it, and in a request/response app it turns a rate limit into a stalled page. Turn it on in
a job — and note it sleeps the **calling thread**. It also works on its own: you do not
need to set `max_retries` as well (that pairing would make the flag a silent no-op).

Only network errors, timeouts and — when opted in — a 429 are retried; no other HTTP
error is. The 429 is safe to retry on **any** method, `POST` included, because the
gateway rejects it in middleware before the request reaches the application: nothing ran,
so nothing can run twice. That is not true of a 502 or a timeout on a capture, where the
broadcast may already be in flight.

**A success whose body is lost is an error.** When the connection is cut after the gateway
has answered, or a success arrives empty (a `204` aside), the call raises `EOFError`; it used
to return `nil`. A stalled body raises `Net::ReadTimeout`,
after `timeout` seconds: nothing is sent a second time unless `max_retries` says so.

**`max_retries` repeats reads only.** A write that got no answer, or lost it, may have been
carried out: read the payment or payout before sending it again.

## Project structure

```text
gen/generate.rb        regenerates lib/rail0/types.rb and lib/rail0/dispute_reasons.rb from the gateway OpenAPI schema

lib/rail0/
  client.rb            Rail0::Client — entry point
  http_client.rb       thin per-verb facade (get/post/put/patch/delete) over Request
  request.rb           Rail0::Request — one HTTP call: retry, pagination, error mapping, logging
  default_logger.rb    Rail0::LogEntry + Rail0::DefaultLogger (Logger subclass) for `logger:`
  api_error.rb         Rail0::ApiError (status/error/title/detail/retry_after/body + #hint)
  unexpected_response_error.rb Rail0::UnexpectedResponseError — a 2xx that is not what the call expects
  wait_timeout_error.rb Rail0::WaitTimeoutError — wait_until_settled reached its deadline
  response_body.rb     parses a body and checks its shape
  error_hints.rb       Rail0.describe_error — per-code next steps, shared with the other SDKs
  amount.rb            BigDecimal amounts as plain decimals
  backoff.rb           Rail0::Backoff — retry delays and 429 jitter
  openssl_version.rb   picks the openssl that the eth gem accepts, when eth is installed
  eth_gem.rb           why an optional signing gem did not load
  webhook_signature.rb Rail0::WebhookSignature — delivery verification
  signing.rb           EIP-3009 + EIP-1559 signing (requires 'eth')
  tx_verify.rb         Rail0::TxVerify — pre-sign check of an unsigned transaction
  payload_verify.rb    Rail0::PayloadVerify — pre-sign check of an EIP-3009 signing payload
  payout_verify.rb     Rail0::PayoutVerify — pre-sign check of a payout's ERC-20 transfer
  stablecoins.rb       stablecoin address registry
  dispute_reasons.rb   generated Rail0::DisputeReasons — the dispute-reason dictionary
  types.rb             generated Struct docs of the gateway schema (reference only)
  version.rb           Rail0::VERSION
  resources/
    auth.rb            SIWE authentication
    chains.rb          public blockchain catalog
    tokens.rb          public token catalog
    health.rb          gateway health check
    payment_methods.rb public payment-method discovery
    wallets.rb         account-scoped wallet management (JWT)
    payments.rb        payment lifecycle + disputes
    disputes.rb        account-level dispute listing (JWT)
    accounts.rb        the caller's own account profile, read and update (JWT)
    webhooks.rb        webhook subscription management (JWT)
    events.rb          the account's event feed, polled (JWT)
    analytics.rb       account-scoped payment analytics (JWT)
    payout_destinations.rb payout destinations: register, confirm, update, delete, reserves (JWT)
    payouts.rb         merchant payouts: prepare, sign, submit (JWT)
    query.rb           shared query-string and path-segment helpers
    settling.rb        the polling loop of wait_until_settled
    cursor_walk.rb     the page walk of list_all
```

## Development

```bash
bundle install
bundle exec rake         # rubocop, then the specs — the same gate CI runs

bundle exec rubocop      # style only
bundle exec rubocop -a   # and fix what is safely fixable
bundle exec rspec        # specs only

# Regenerate lib/rail0/types.rb and lib/rail0/dispute_reasons.rb after a gateway schema change:
#   defaults to ../rail0-gateway/docs/openapi.json, or set RAIL0_SCHEMA_PATH.
ruby gen/generate.rb
```

`.rubocop.yml` is calibrated to the code that already exists rather than to rubocop's
defaults, and every relaxation in it carries the reason — double quotes because the project
uses them everywhere, table-aligned hashes because some literals are tables, and
`Naming/VariableNumber` off because the numbers in these names are protocol identifiers
(`retry_on_429`, `eip712`, `secp256k1`) that each spell themselves their own way. A linter
that argues with the codebase teaches people to ignore it.

## Releasing

A release is an approved pull request: merging it is what publishes.

**Pull requests do not target `main` one by one: they go into a milestone.** The next
release has a GitHub milestone ("Next release") and a branch, `release/milestone`, cut from `main`. Change pull requests target `release/milestone` and carry the milestone; CI runs on
them, and the developer merges into the branch only what is meant to ship. One pull
request, `release/milestone` → `main`, carries the release, so a single approval covers the
whole milestone. Run `bin/release-prepare` on `release/milestone` (clean, pushed, containing
`origin/main` but for the merges of its earlier releases, its pull request into `main`
open): the pull requests merged into the
branch decide the version and fill the notes, together with anything merged on `main`
since the last tag. The release pull request is merged with a merge commit and
`release/milestone` is kept (never deleted: that would close the pull requests targeting
it). The release's merge commit lands on `main` only, and the milestone carries on
without it: `bin/release-prepare` accepts a `main` ahead of the milestone by the merges of
its own earlier releases, and refuses anything else `main` holds (merge `main` in first).

**The release pull request says what it releases.** Two things, both checked or written
by `bin/release-prepare`:

- **A summary, written by its author** at the top of the description: a few lines saying
  what the release brings, what is new and what does not change. The script writes its
  own block (notes, version, how the release happens) below it, between
  `<!-- release:start -->` markers, and keeps everything above on every re-run, so the
  summary is written once and updated when more is merged. It is the first thing shown in
  the pull request, in the message of its merge commit and in every preview. Without one
  (an empty description, only a comment, or a placeholder) a real run **refuses** before
  it commits or pushes anything; `--dry-run` warns and lists what the release contains,
  which is what to write the summary from.
- **A title written by the script**:
  `Release vX.Y.Z: <the first pull request that decided the version> and N more`. It is
  rewritten on every run, so it follows what is merged.

1. `bin/release-prepare`, on an up-to-date, clean `main`. It computes the version from the titles of the pull requests merged since the last tag
   (Conventional Commits): a breaking change — `!` after the type, as in `feat(api)!:`, or a
   `BREAKING CHANGE:` footer — makes it a major, any `feat` a minor, anything else a patch,
   and it refuses when nothing merged. `bin/release-prepare minor` (or `patch`, `major`,
   `X.Y.Z`) sets it by hand instead. The release PR says which pull requests decided it.
   It then bumps `Rail0::VERSION` and `Gemfile.lock`, writes the release
   notes from the pull requests merged since the last tag, and opens
   `chore(release): vX.Y.Z`. `--dry-run` prints all of it and writes nothing.

   **Or on a feature branch**, to release a change in the same review: run it on a clean
   branch that is pushed, contains `origin/main` and has an open pull request into `main`.
   The bump is committed and pushed on that branch (`chore(release): vX.Y.Z`), the pull
   request's own title counts toward the version, gets a line in the notes and gains a
   ` (release vX.Y.Z)` suffix, and the
   notes go into its description between `<!-- release:start -->` markers — the text above
   them is kept. Re-run it after new commits or a merge of `main`: it refreshes the version
   and the notes instead of bumping twice. One approval then covers the change and its
   release. The `New release version` check ([`.github/workflows/release-version.yml`](.github/workflows/release-version.yml))
   stays red on the pull request until it carries a version greater than the latest
   `vX.Y.Z` tag, so a release pull request cannot look ready without its version. A draft
   is not checked: open the pull request as a draft, run `bin/release-prepare`, then mark
   it ready, and the check runs once, on the version it then carries.
2. Review the pull request (edit the notes in its body if needed), approve and merge it.
   The approval must come from a reviewer **who neither opened the pull request nor wrote
   any of its changes** (its commits, co-authored commits, and the pull requests merged
   into the milestone), on its final commit: release.yml checks it before publishing anything and stops otherwise —
   an admin merge that bypassed the review, a direct push to `main` or a resume of an
   unapproved release publishes nothing.
3. `.github/workflows/release.yml` runs on that push to `main`: CI again on the release
   commit, `gem push` through RubyGems **Trusted Publishing**, then the tag `vX.Y.Z` and
   the GitHub release (notes from the pull request), then a Slack message.

A merge that does not change the version releases nothing. If a run stops halfway, Actions
→ release → Run workflow (on `main`) resumes it: what is already on RubyGems.org or already
tagged is skipped. `rake release` is disabled (it would tag and push from a laptop), and no
API key exists anywhere: RubyGems.org trusts only `release.yml` in this repo.

One-time settings (repository admins):

- environment `release` (Settings → Environments), deployment limited to `main`;
- on rubygems.org, rail0-sdk's trusted publisher (repository `commercelayer/rail0-ruby`,
  workflow `release.yml`) bound to environment `release` — only once the new
  `release.yml` is on `main`;
- a tag ruleset on `v*`: block updates and deletions, restrict creation to GitHub Actions
  and admins;
- branch protection on `main`: required `ci` check (`spec`), "Include administrators";
- the Slack channel: `release.yml` posts through the `PIPELINE_SLACK_CHANNEL_WEBHOOK_URL`
  secret, named in one place (the `announce` job).

## License

[MIT](LICENSE)
