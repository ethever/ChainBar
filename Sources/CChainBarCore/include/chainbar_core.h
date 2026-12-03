#ifndef CHAINBAR_CORE_H
#define CHAINBAR_CORE_H

#ifdef __cplusplus
extern "C" {
#endif

/// Returns JSON envelope with the compiled Rust + Alloy core version string.
/// Caller MUST free the returned pointer with `chainbar_free_string`.
char *chainbar_core_version(void);

/// Runs built-in Rust + Alloy core self-tests (sol! selectors, U256 scaling, pricing, K-of-N waves, monotonic guard).
/// Caller MUST free the returned pointer with `chainbar_free_string`.
char *chainbar_core_self_test(void);

/// Executes an on-chain monitor snapshot fetch (AeroRewards / TokenBalance / CustomEthCall) via Rust + Alloy.
/// Caller MUST free the returned pointer with `chainbar_free_string`.
char *chainbar_fetch_snapshot(const char *req_json);

/// Scans an Aero / Aerodrome CLFactory for active staked NFT positions owned by the configured wallet.
/// Caller MUST free the returned pointer with `chainbar_free_string`.
char *chainbar_discover_staked_positions(const char *req_json);

/// Probes a single RPC endpoint (block height, Multicall3 support, latency).
/// Caller MUST free the returned pointer with `chainbar_free_string`.
char *chainbar_probe_endpoint(const char *req_json);

/// Concurrently probes all enabled endpoints in an RPC pool.
/// Caller MUST free the returned pointer with `chainbar_free_string`.
char *chainbar_probe_pool(const char *req_json);

/// Live-probes Base cross-chain pricing (Slipstream QuoterV2, Aerodrome V2 Quote, CL Spot).
/// Caller MUST free the returned pointer with `chainbar_free_string`.
char *chainbar_probe_base_prices(void);

/// Estimates 3-tier (slow/standard/fast) claim rewards gas costs for every enabled chain.
/// Caller MUST free the returned pointer with `chainbar_free_string`.
char *chainbar_estimate_claim_gas(const char *req_json);

/// Frees any C string allocated and returned by `chainbar_*` functions.
void chainbar_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* CHAINBAR_CORE_H */
