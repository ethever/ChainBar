use serde::{Deserialize, Serialize};
use std::collections::HashMap;

pub const CANONICAL_MULTICALL3: &str = "0xcA11bde05977b3631167028862bE2a173976CA11";
pub const BASE_AERO_ADDRESS: &str = "0x940181a94A35A4569E4529A3CDfB74e38FD98631";
pub const BASE_USDC_ADDRESS: &str = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913";
pub const BASE_SLIPSTREAM_QUOTER_V2: &str = "0x254cF9E1E6e233aa1AC962CB9B05b2cfeAaE15b0";
pub const BASE_AERODROME_CL_AERO_USDC_100: &str = "0xa4FDd479eda160671636e2eCF8f993Cbf86258a8";
pub const BASE_AERODROME_V2_AERO_USDC: &str = "0x6cDcb1C4A4D1C3C6d054b27AC5B77e89eAFb971d";

// MARK: - FFI Envelope

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FfiEnvelope<T: Serialize> {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<T>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stale_highest_returned: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stale_local_block: Option<u64>,
}

impl<T: Serialize> FfiEnvelope<T> {
    pub fn success(data: T) -> Self {
        Self {
            ok: true,
            data: Some(data),
            error_kind: None,
            error: None,
            stale_highest_returned: None,
            stale_local_block: None,
        }
    }

    pub fn err(kind: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            ok: false,
            data: None,
            error_kind: Some(kind.into()),
            error: Some(message.into()),
            stale_highest_returned: None,
            stale_local_block: None,
        }
    }

    pub fn stale(highest_returned: u64, local_block: u64, message: impl Into<String>) -> Self {
        Self {
            ok: false,
            data: None,
            error_kind: Some("stale_block".to_string()),
            error: Some(message.into()),
            stale_highest_returned: Some(highest_returned),
            stale_local_block: Some(local_block),
        }
    }
}

// MARK: - Shared Config DTOs (1:1 with Swift MonitorConfig.swift)

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RpcEndpointDto {
    pub id: String,
    #[serde(default)]
    pub label: String,
    pub url: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

impl RpcEndpointDto {
    pub fn display_label(&self) -> String {
        let l = self.label.trim();
        if !l.is_empty() {
            return l.to_string();
        }
        if let Ok(u) = url::Url::parse(self.url.trim()) {
            if let Some(host) = u.host_str() {
                return host.to_string();
            }
        }
        self.url.clone()
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RpcPoolDto {
    pub endpoints: Vec<RpcEndpointDto>,
    #[serde(default = "default_routing_mode")]
    pub routing_mode: String,
    #[serde(default = "default_sample_count")]
    pub sample_count: usize,
    #[serde(default = "default_true")]
    pub require_monotonic_block: bool,
    #[serde(default = "default_timeout_secs")]
    pub request_timeout_seconds: u64,
}

impl RpcPoolDto {
    pub fn enabled_endpoints(&self) -> Vec<RpcEndpointDto> {
        self.endpoints
            .iter()
            .filter(|e| e.enabled && !e.url.trim().is_empty())
            .cloned()
            .collect()
    }

    pub fn cache_identity(&self) -> String {
        let mut urls: Vec<String> = self
            .enabled_endpoints()
            .into_iter()
            .map(|e| e.url.trim().to_lowercase())
            .collect();
        urls.sort();
        urls.join(",")
    }

    pub fn default_base() -> Self {
        Self {
            endpoints: vec![
                RpcEndpointDto {
                    id: "00000000-0000-0000-0000-000000008451".into(),
                    label: "Base PublicNode".into(),
                    url: "https://base-rpc.publicnode.com".into(),
                    enabled: true,
                },
                RpcEndpointDto {
                    id: "00000000-0000-0000-0000-000000008452".into(),
                    label: "Base 官方".into(),
                    url: "https://mainnet.base.org".into(),
                    enabled: true,
                },
                RpcEndpointDto {
                    id: "00000000-0000-0000-0000-000000008453".into(),
                    label: "Base DRPC".into(),
                    url: "https://base.drpc.org".into(),
                    enabled: true,
                },
            ],
            routing_mode: "fastest_k_of_n".into(),
            sample_count: 2,
            require_monotonic_block: false,
            request_timeout_seconds: 12,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PricePoolDto {
    pub pool_type: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub pool_or_state_view_address: String,
    #[serde(default, rename = "v4PoolID")]
    pub v4_pool_id: String,
    #[serde(default = "default_usdc")]
    pub quote_symbol: String,
    #[serde(default = "default_true")]
    pub base_is_token0: bool,
    #[serde(default = "default_18")]
    pub base_decimals: i32,
    #[serde(default = "default_6")]
    pub quote_decimals: i32,
    #[serde(default, rename = "useIndependentRPC")]
    pub use_independent_rpc: bool,
    #[serde(default, rename = "customRPCPool")]
    pub custom_rpc_pool: Option<RpcPoolDto>,
    #[serde(default = "default_mc3")]
    pub custom_multicall3_address: String,
    #[serde(default = "default_quote_input_mode")]
    pub quote_input_mode: String,
    #[serde(default = "default_one")]
    pub quote_input_amount: f64,
    #[serde(default)]
    pub token_in_address: String,
    #[serde(default)]
    pub token_out_address: String,
    #[serde(default = "default_100")]
    pub quoter_tick_spacing: i32,
}

impl PricePoolDto {
    pub fn is_quoter_mode(&self) -> bool {
        self.pool_type == "slipstream_quoter" || self.pool_type == "aerodrome_v2_quote"
    }

    pub fn effective_input_amount(&self, actual_balance: Option<f64>) -> f64 {
        let fallback = if self.quote_input_amount > 0.0 {
            self.quote_input_amount
        } else {
            1.0
        };
        if self.quote_input_mode == "actual_balance" {
            if let Some(bal) = actual_balance {
                if bal > 0.000001 {
                    return bal;
                }
            }
        }
        fallback
    }

    pub fn short_identifier(&self) -> String {
        match self.pool_type.as_str() {
            "uniswap_v4" => short_address(&self.v4_pool_id),
            "disabled" => "未启用".into(),
            _ => short_address(&self.pool_or_state_view_address),
        }
    }

    pub fn display_label_with_quote_hint(&self, actual_balance: Option<f64>, token_symbol: &str) -> String {
        let base = if self.label.is_empty() {
            self.pool_type.clone()
        } else {
            self.label.clone()
        };
        if !self.is_quoter_mode() {
            return base;
        }
        let amt = self.effective_input_amount(actual_balance);
        format!("{} · 询价 {} {}", base, format_token(amt, 2), token_symbol)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PinnedPositionDto {
    #[serde(rename = "tokenID")]
    pub token_id: String,
    pub pool_address: String,
    pub gauge_address: String,
    pub token0_symbol: String,
    pub token1_symbol: String,
    #[serde(default = "default_18")]
    pub decimals0: i32,
    #[serde(default = "default_18")]
    pub decimals1: i32,
    #[serde(default)]
    pub tick_spacing: i32,
    #[serde(default = "default_true")]
    pub uses_array_earned: bool,
}

impl PinnedPositionDto {
    pub fn id(&self) -> String {
        format!("{}-{}", self.gauge_address.to_lowercase(), self.token_id)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AeroChainSourceDto {
    pub id: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    pub label: String,
    pub network_preset: String,
    pub rpc_pool: RpcPoolDto,
    #[serde(default = "default_mc3")]
    pub multicall3_address: String,
    #[serde(default)]
    pub account_address: String,
    pub cl_factory_address: String,
    pub position_manager_address: String,
    #[serde(default)]
    pub specific_gauge_address: String,
    #[serde(default, rename = "selectedTokenIDs")]
    pub selected_token_ids: Vec<String>,
    #[serde(default)]
    pub pinned_positions: Vec<PinnedPositionDto>,
    #[serde(default)]
    pub has_completed_position_scan: bool,
}

impl AeroChainSourceDto {
    pub fn display_badge(&self) -> String {
        let trimmed = self.label.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
        match self.network_preset.as_str() {
            "ethereum" => "ETH".into(),
            "base" => "Base".into(),
            "base_aerodrome_legacy" => "Base v1".into(),
            _ => "EVM".into(),
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TokenBalanceOptionsDto {
    #[serde(default)]
    pub token_contract_address: String,
    #[serde(default)]
    pub custom_symbol: String,
    pub price_pool: PricePoolDto,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CustomCallOptionsDto {
    #[serde(default)]
    pub contract_address: String,
    #[serde(default)]
    pub function_signature: String,
    #[serde(default = "default_true")]
    pub pass_account_as_first_arg: bool,
    #[serde(default = "default_18")]
    pub decimals: i32,
    #[serde(default)]
    pub unit_label: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PriorHeadDto {
    #[serde(rename = "sourceID")]
    pub source_id: String,
    #[serde(rename = "chainID")]
    pub chain_id: u64,
    pub block_number: u64,
}

// MARK: - FFI Request Payloads

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FetchSnapshotRequest {
    #[serde(rename = "monitorID")]
    pub monitor_id: String,
    pub kind: String, // "aero_rewards" | "token_balance" | "custom_eth_call"
    pub mode: String, // "lightweight" | "full"
    pub rpc_pool: RpcPoolDto,
    #[serde(default = "default_mc3")]
    pub multicall3_address: String,
    pub account_address: String,
    #[serde(default)]
    pub reward_symbol: String,
    #[serde(default)]
    pub aero_sources: Vec<AeroChainSourceDto>,
    pub aero_price_pool: Option<PricePoolDto>,
    pub token_balance_options: Option<TokenBalanceOptionsDto>,
    pub custom_call_options: Option<CustomCallOptionsDto>,
    #[serde(default)]
    pub prior_block_number: u64,
    #[serde(default, rename = "priorChainID")]
    pub prior_chain_id: Option<u64>,
    #[serde(default)]
    pub prior_chain_heads: Vec<PriorHeadDto>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoverPositionsRequest {
    pub source: AeroChainSourceDto,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeEndpointRequest {
    pub endpoint: RpcEndpointDto,
    #[serde(default = "default_mc3")]
    pub multicall3_address: String,
    #[serde(default = "default_probe_timeout")]
    pub timeout_seconds: u64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbePoolRequest {
    pub pool: RpcPoolDto,
    #[serde(default = "default_mc3")]
    pub multicall3_address: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EstimateClaimGasRequest {
    pub kind: String,
    #[serde(default)]
    pub account_address: String,
    pub rpc_pool: RpcPoolDto,
    #[serde(default = "default_mc3")]
    pub multicall3_address: String,
    #[serde(default)]
    pub aero_sources: Vec<AeroChainSourceDto>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GasTierQuoteDto {
    pub label: String,
    pub total_fee_gwei: f64,
    pub priority_fee_gwei: f64,
    pub eth_cost: f64,
    #[serde(rename = "usdCost")]
    pub usd_cost: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChainClaimGasDto {
    #[serde(rename = "sourceID")]
    pub source_id: String,
    #[serde(rename = "chainID")]
    pub chain_id: u64,
    pub chain_label: String,
    pub native_symbol: String,
    pub updated_at_unix: f64,
    pub block_number: u64,
    #[serde(rename = "usedRPCLabel")]
    pub used_rpc_label: String,
    pub gas_units: u64,
    pub tx_count: usize,
    pub is_estimated_fallback: bool,
    pub base_fee_gwei: f64,
    pub l1_data_fee_eth: f64,
    #[serde(rename = "nativePriceUSD")]
    pub native_price_usd: Option<f64>,
    pub slow: GasTierQuoteDto,
    pub standard: GasTierQuoteDto,
    pub fast: GasTierQuoteDto,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaimGasReportDto {
    pub updated_at_unix: f64,
    pub chains: Vec<ChainClaimGasDto>,
}

// MARK: - FFI Response DTOs (1:1 with Swift MonitorSnapshot.swift)

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChainSourceHeadDto {
    #[serde(rename = "sourceID")]
    pub source_id: String,
    pub label: String,
    #[serde(rename = "chainID")]
    pub chain_id: u64,
    pub block_number: u64,
    pub block_timestamp: f64,
    pub used_multicall3: bool,
    #[serde(rename = "usedRPCURL")]
    pub used_rpc_url: String,
    #[serde(rename = "usedRPCLabel")]
    pub used_rpc_label: String,
    pub latency_ms: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AeroPositionDetailDto {
    #[serde(rename = "chainID")]
    pub chain_id: u64,
    pub chain_label: String,
    #[serde(rename = "tokenID")]
    pub token_id: String,
    pub pool_address: String,
    pub gauge_address: String,
    pub token0_symbol: String,
    pub token1_symbol: String,
    pub tick_spacing: i32,
    pub tick_lower: i32,
    pub tick_upper: i32,
    pub current_tick: i32,
    pub in_range: bool,
    pub amount0: f64,
    pub amount1: f64,
    #[serde(rename = "liquidityUSD")]
    pub liquidity_usd: Option<f64>,
    pub price_unit_label: String,
    pub current_price: f64,
    pub range_min_price: f64,
    pub range_max_price: f64,
    pub earned_reward: f64,
    pub deferred_reward: f64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KeyMetricDto {
    pub label: String,
    pub value: String,
    pub secondary: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotResponseDto {
    #[serde(rename = "monitorID")]
    pub monitor_id: String,
    pub fetched_at_unix: f64,
    pub block_number: u64,
    pub block_timestamp: f64,
    #[serde(rename = "chainID")]
    pub chain_id: u64,
    pub used_multicall3: bool,
    #[serde(rename = "usedRPCURL")]
    pub used_rpc_url: String,
    #[serde(rename = "usedRPCLabel")]
    pub used_rpc_label: String,
    pub latency_ms: i64,
    pub raw_primary_amount: Option<f64>,
    pub raw_primary_symbol: Option<String>,
    #[serde(rename = "rawUSDValue")]
    pub raw_usd_value: Option<f64>,
    pub raw_daily_amount: Option<f64>,
    pub status_bar_badge_warning: bool,
    pub has_partial_sync_warning: bool,
    pub hero_title: String,
    pub hero_primary_value: String,
    pub hero_secondary_value: Option<String>,
    pub daily_rate_text: Option<String>,
    #[serde(rename = "estimatedAPRPercent")]
    pub estimated_apr_percent: Option<f64>,
    pub price_source_summary: Option<String>,
    pub metrics: Vec<KeyMetricDto>,
    pub aero_positions: Vec<AeroPositionDetailDto>,
    pub chain_heads: Vec<ChainSourceHeadDto>,
    #[serde(rename = "autoPinnedBySourceID")]
    pub auto_pinned_by_source_id: HashMap<String, Vec<PinnedPositionDto>>,
    pub note: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoveredStakedPositionDto {
    #[serde(rename = "tokenID")]
    pub token_id: String,
    pub chain_label: String,
    pub pool_address: String,
    pub gauge_address: String,
    pub token0_symbol: String,
    pub token1_symbol: String,
    pub decimals0: i32,
    pub decimals1: i32,
    pub tick_spacing: i32,
    pub in_range: bool,
    #[serde(rename = "liquidityUSD")]
    pub liquidity_usd: Option<f64>,
    pub earned_reward: f64,
    pub uses_array_earned: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoverPositionsResponse {
    pub positions: Vec<DiscoveredStakedPositionDto>,
    pub scanned_gauge_count: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EndpointProbeResultDto {
    #[serde(rename = "endpointID")]
    pub endpoint_id: String,
    pub success: bool,
    pub message: String,
    pub block_number: Option<u64>,
    pub latency_ms: Option<i64>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BasePriceProbeEntryDto {
    pub label: String,
    #[serde(rename = "priceUSD")]
    pub price_usd: f64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BasePriceProbeResponseDto {
    #[serde(rename = "chainID")]
    pub chain_id: u64,
    pub block_number: u64,
    pub winner_label: String,
    pub latency_ms: i64,
    pub entries: Vec<BasePriceProbeEntryDto>,
}

// MARK: - Formatting helpers (mirrors Swift NumberFormatterUtil)

pub fn short_address(addr: &str) -> String {
    let trimmed = addr.trim();
    if trimmed.len() <= 12 {
        return trimmed.to_string();
    }
    format!("{}…{}", &trimmed[..6], &trimmed[trimmed.len() - 4..])
}

pub fn format_token(value: f64, max_decimals: usize) -> String {
    let abs = value.abs();
    let decimals = if abs >= 1000.0 {
        max_decimals.min(2)
    } else if abs >= 10.0 {
        max_decimals.min(3)
    } else {
        max_decimals
    };
    format!("{:.*}", decimals, value)
}

pub fn format_usd(value: f64) -> String {
    let abs = value.abs();
    if abs >= 1000.0 {
        format!("${:.0}", value)
    } else if abs >= 1.0 {
        format!("${:.2}", value)
    } else {
        format!("${:.4}", value)
    }
}

pub fn format_relative_age(seconds: i64) -> String {
    if seconds < 2 {
        "刚刚".into()
    } else if seconds < 60 {
        format!("{}秒前", seconds)
    } else if seconds < 3600 {
        let mins = seconds / 60;
        let rem = seconds % 60;
        if rem == 0 {
            format!("{}分钟前", mins)
        } else {
            format!("{}分{}秒前", mins, rem)
        }
    } else {
        format!("{}小时前", seconds / 3600)
    }
}

fn default_true() -> bool { true }
fn default_routing_mode() -> String { "fastest_k_of_n".into() }
fn default_sample_count() -> usize { 2 }
fn default_timeout_secs() -> u64 { 8 }
fn default_probe_timeout() -> u64 { 6 }
fn default_usdc() -> String { "USDC".into() }
fn default_18() -> i32 { 18 }
fn default_6() -> i32 { 6 }
fn default_100() -> i32 { 100 }
fn default_one() -> f64 { 1.0 }
fn default_quote_input_mode() -> String { "fixed_amount".into() }
fn default_mc3() -> String { CANONICAL_MULTICALL3.into() }
