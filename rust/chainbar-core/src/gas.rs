use crate::contracts::{
    build_mc3_call, decode_slot0_head, decode_u256_word, parse_address, parse_u256_decimal,
    u256_to_f64, ICLGaugeClaim, ICLGaugeLegacyClaim, ICLPool, IMulticall3, IOpGasPriceOracle,
};
use crate::rpc_pool::{execute_multicall_with_head, AlloyRpcClient, RpcPoolError};
use crate::types::{
    ChainClaimGasDto, ClaimGasReportDto, EstimateClaimGasRequest,
    GasTierQuoteDto, PinnedPositionDto, RpcPoolDto, CANONICAL_MULTICALL3,
};
use alloy::eips::{BlockId, BlockNumberOrTag};
use alloy::primitives::{Bytes, U256};
use alloy::sol_types::SolCall;
use std::collections::BTreeMap;
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::task::JoinSet;

/// Ethereum Mainnet Uniswap V3 USDC/WETH 0.05% pool (token0 = USDC 6d, token1 = WETH 18d)
const ETH_UNIV3_USDC_WETH_POOL: &str = "0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640";
/// Base Mainnet Aerodrome CL WETH/USDC pool (token0 = WETH 18d, token1 = USDC 6d)
const BASE_AERO_CL_WETH_USDC_POOL: &str = "0xb2cc224c1c9feE385f8ad6a55b4d94E92359DC59";
/// OP Stack GasPriceOracle predeploy (Base, Optimism, etc.)
const OP_STACK_GAS_PRICE_ORACLE: &str = "0x420000000000000000000000000000000000000F";

fn now_unix_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn native_symbol_for_chain(chain_id: u64) -> &'static str {
    match chain_id {
        56 => "BNB",
        137 => "POL",
        43114 => "AVAX",
        _ => "ETH",
    }
}

fn default_label_for_chain(chain_id: u64) -> String {
    match chain_id {
        1 => "ETH".into(),
        8453 => "Base".into(),
        10 => "OP".into(),
        42161 => "ARB".into(),
        _ => format!("Chain {}", chain_id),
    }
}

/// Canonical deep on-chain WETH/USDC pool for a given chain ID: (pool_addr, eth_is_token0)
fn canonical_eth_usd_pool(chain_id: u64) -> Option<(&'static str, bool)> {
    match chain_id {
        1 => Some((ETH_UNIV3_USDC_WETH_POOL, false)), // token0=USDC(6), token1=WETH(18)
        8453 => Some((BASE_AERO_CL_WETH_USDC_POOL, true)), // token0=WETH(18), token1=USDC(6)
        _ => None,
    }
}

fn preset_expected_chain_id(preset: &str) -> Option<u64> {
    match preset {
        "ethereum" => Some(1),
        "base" | "base_aerodrome_legacy" => Some(8453),
        _ => None,
    }
}

fn decode_eth_usd_from_slot0(raw: &Bytes, eth_is_token0: bool) -> Option<f64> {
    let (sqrt_p, _) = decode_slot0_head(raw)?;
    if sqrt_p <= 0.0 || !sqrt_p.is_finite() {
        return None;
    }
    let raw_p1_per_p0 = sqrt_p * sqrt_p;
    let price = if eth_is_token0 {
        raw_p1_per_p0 * 1e12 // 10^(18 - 6)
    } else {
        let denom = raw_p1_per_p0 * 1e-12; // 10^(6 - 18)
        if denom <= 0.0 {
            return None;
        }
        1.0 / denom
    };
    (price.is_finite() && price > 50.0 && price < 500_000.0).then_some(price)
}

pub fn median_f64(values: &mut [f64]) -> f64 {
    if values.is_empty() {
        return 0.0;
    }
    values.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let mid = values.len() / 2;
    if values.len() % 2 == 1 {
        values[mid]
    } else {
        (values[mid - 1] + values[mid]) * 0.5
    }
}

/// Computes Slow / Standard / Fast effective gas fee tiers (in wei) from EIP-1559 baseFee & reward percentiles.
pub fn compute_three_tier_fees_wei(
    next_base_fee_wei: f64,
    mut p10_tips_wei: Vec<f64>,
    mut p50_tips_wei: Vec<f64>,
    mut p90_tips_wei: Vec<f64>,
) -> (f64, f64, f64, f64, f64, f64) {
    let base = next_base_fee_wei.max(0.0);
    let slow_tip = median_f64(&mut p10_tips_wei).max(0.0);
    let std_tip = median_f64(&mut p50_tips_wei).max(slow_tip);
    let fast_tip = median_f64(&mut p90_tips_wei).max(std_tip);

    let slow_total = base + slow_tip;
    let std_total = (base + std_tip).max(slow_total);
    let fast_total = (base * 1.125 + fast_tip).max(std_total);
    (slow_total, slow_tip, std_total, std_tip, fast_total, fast_tip)
}

fn build_tier_quote(
    label: &str,
    total_fee_wei: f64,
    priority_fee_wei: f64,
    gas_units: u64,
    l1_data_fee_wei: f64,
    native_price_usd: Option<f64>,
) -> GasTierQuoteDto {
    let total_fee_gwei = total_fee_wei / 1e9;
    let priority_fee_gwei = priority_fee_wei / 1e9;
    let eth_cost = ((gas_units as f64) * total_fee_wei + l1_data_fee_wei) / 1e18;
    let usd_cost = native_price_usd.map(|p| eth_cost * p);
    GasTierQuoteDto {
        label: label.to_string(),
        total_fee_gwei,
        priority_fee_gwei,
        eth_cost,
        usd_cost,
    }
}

/// Concurrently estimates 3-tier (慢/中/快) Claim Rewards gas fees for every configured chain.
pub async fn estimate_claim_gas_report(
    req: EstimateClaimGasRequest,
) -> Result<ClaimGasReportDto, RpcPoolError> {
    let mut targets: Vec<ChainGasTarget> = Vec::new();

    if req.kind == "aero_rewards" && !req.aero_sources.is_empty() {
        for src in req.aero_sources.into_iter().filter(|s| s.enabled) {
            let eff_account = if src.account_address.trim().is_empty() {
                req.account_address.clone()
            } else {
                src.account_address.clone()
            };
            targets.push(ChainGasTarget {
                source_id: src.id.clone(),
                label: src.display_badge(),
                network_preset: src.network_preset.clone(),
                rpc_pool: src.rpc_pool.clone(),
                multicall3_address: src.multicall3_address.clone(),
                account_address: eff_account,
                pinned_positions: src.pinned_positions.clone(),
                fallback_gas_units: 360_000,
            });
        }
    } else {
        let fallback_units = match req.kind.as_str() {
            "aero_rewards" => 360_000,
            "token_balance" => 65_000,
            _ => 120_000,
        };
        targets.push(ChainGasTarget {
            source_id: "primary".into(),
            label: String::new(),
            network_preset: "custom".into(),
            rpc_pool: req.rpc_pool,
            multicall3_address: req.multicall3_address,
            account_address: req.account_address,
            pinned_positions: Vec::new(),
            fallback_gas_units: fallback_units,
        });
    }

    if targets.is_empty() {
        return Err(RpcPoolError::NoEnabledEndpoints);
    }

    let mut set = JoinSet::new();
    for (idx, target) in targets.into_iter().enumerate() {
        set.spawn(async move {
            let res = estimate_single_chain_claim_gas(target).await;
            (idx, res)
        });
    }

    let mut indexed: Vec<(usize, ChainClaimGasDto)> = Vec::new();
    while let Some(joined) = set.join_next().await {
        if let Ok(pair) = joined {
            indexed.push(pair);
        }
    }
    indexed.sort_by_key(|(idx, _)| *idx);

    let chains: Vec<ChainClaimGasDto> = indexed.into_iter().map(|(_, c)| c).collect();
    let updated_at_unix = now_unix_secs();

    Ok(ClaimGasReportDto {
        updated_at_unix,
        chains,
    })
}

struct ChainGasTarget {
    source_id: String,
    label: String,
    network_preset: String,
    rpc_pool: RpcPoolDto,
    multicall3_address: String,
    account_address: String,
    pinned_positions: Vec<PinnedPositionDto>,
    fallback_gas_units: u64,
}

async fn estimate_single_chain_claim_gas(target: ChainGasTarget) -> ChainClaimGasDto {
    let mc3 = if target.multicall3_address.trim().is_empty() {
        CANONICAL_MULTICALL3
    } else {
        target.multicall3_address.as_str()
    };

    let mut gas_pool = target.rpc_pool.clone();
    gas_pool.require_monotonic_block = false;
    gas_pool.request_timeout_seconds = gas_pool.request_timeout_seconds.clamp(6, 15);

    // Piggyback canonical ETH/USDC slot0 price into the very first Multicall3 when preset is known
    let preset_cid = preset_expected_chain_id(&target.network_preset);
    let mut init_calls: Vec<IMulticall3::Call3> = Vec::new();
    let piggyback_pool_meta = preset_cid.and_then(canonical_eth_usd_pool);
    if let Some((pool_addr, _)) = piggyback_pool_meta {
        if let Ok(addr) = parse_address(pool_addr) {
            init_calls.push(build_mc3_call(addr, ICLPool::slot0Call {}.abi_encode()));
        }
    }

    let head_outcome = match execute_multicall_with_head(
        &gas_pool,
        mc3,
        &init_calls,
        BlockId::Number(BlockNumberOrTag::Latest),
        0,
        None,
    )
    .await
    {
        Ok(o) => o,
        Err(err) => {
            return make_error_chain_dto(&target, err.to_string());
        }
    };

    let chain_id = head_outcome.head.chain_id;
    let block_number = head_outcome.head.block_number;
    let winner_label = head_outcome.winner.display_label();
    let client = head_outcome.winner_client;
    let chain_label = if target.label.trim().is_empty() {
        default_label_for_chain(chain_id)
    } else {
        target.label.clone()
    };

    // Resolve native ETH/USD price: from piggybacked Multicall3 if chain_id matches, else 1 eth_call
    let mut native_price_usd: Option<f64> = None;
    if preset_cid == Some(chain_id) {
        if let (Some((_, eth_is_t0)), Some(raw)) = (
            piggyback_pool_meta,
            head_outcome.results.first().and_then(|o| o.as_ref()),
        ) {
            native_price_usd = decode_eth_usd_from_slot0(raw, eth_is_t0);
        }
    }
    if native_price_usd.is_none() {
        if let Some((pool_addr, eth_is_t0)) = canonical_eth_usd_pool(chain_id) {
            if let Ok(addr) = parse_address(pool_addr) {
                if let Ok(raw) = client
                    .eth_call(
                        addr,
                        ICLPool::slot0Call {}.abi_encode(),
                        BlockId::Number(BlockNumberOrTag::Latest),
                    )
                    .await
                {
                    native_price_usd = decode_eth_usd_from_slot0(&raw, eth_is_t0);
                }
            }
        }
    }

    // Build real claim transactions for all pinned positions grouped by gauge
    let claim_txs = build_claim_tx_specs(&target.account_address, &target.pinned_positions);

    // Run eth_feeHistory (with gasPrice fallback), eth_estimateGas(claim), and OP Stack L1 fee concurrently
    let fee_fut = fetch_three_tier_fees(&client);
    let est_fut = estimate_claim_tx_gas(
        &client,
        &target.account_address,
        &claim_txs,
        target.fallback_gas_units,
    );
    let tx_bytes_estimate: usize = if claim_txs.is_empty() {
        260
    } else {
        claim_txs.iter().map(|t| t.calldata.len() + 110).sum()
    };
    let l1_fut = fetch_op_stack_l1_fee(&client, chain_id, tx_bytes_estimate);

    let (fee_res, (gas_units, tx_count, is_fallback), l1_data_fee_wei) =
        tokio::join!(fee_fut, est_fut, l1_fut);

    let (base_fee_wei, slow_total, slow_tip, std_total, std_tip, fast_total, fast_tip) = match fee_res {
        Ok(v) => v,
        Err(e) => return make_error_chain_dto(&target, e),
    };

    let slow = build_tier_quote("慢", slow_total, slow_tip, gas_units, l1_data_fee_wei, native_price_usd);
    let standard = build_tier_quote("中", std_total, std_tip, gas_units, l1_data_fee_wei, native_price_usd);
    let fast = build_tier_quote("快", fast_total, fast_tip, gas_units, l1_data_fee_wei, native_price_usd);

    ChainClaimGasDto {
        source_id: target.source_id,
        chain_id,
        chain_label,
        native_symbol: native_symbol_for_chain(chain_id).into(),
        updated_at_unix: now_unix_secs(),
        block_number,
        used_rpc_label: winner_label,
        gas_units,
        tx_count,
        is_estimated_fallback: is_fallback,
        base_fee_gwei: base_fee_wei / 1e9,
        l1_data_fee_eth: l1_data_fee_wei / 1e18,
        native_price_usd,
        slow,
        standard,
        fast,
        error: None,
    }
}

struct ClaimTxSpec {
    gauge_addr: alloy::primitives::Address,
    calldata: Vec<u8>,
}

fn build_claim_tx_specs(account_str: &str, pins: &[PinnedPositionDto]) -> Vec<ClaimTxSpec> {
    let Ok(account) = parse_address(account_str) else {
        return Vec::new();
    };
    if pins.is_empty() {
        return Vec::new();
    }

    // Group unified-Aero array positions by gauge so 1 gauge = 1 claimEmissions tx;
    // legacy Aerodrome v1 calls getReward(tokenId) per position.
    let mut array_by_gauge: BTreeMap<String, (alloy::primitives::Address, Vec<U256>)> = BTreeMap::new();
    let mut specs: Vec<ClaimTxSpec> = Vec::new();

    for pin in pins {
        let Ok(gauge_addr) = parse_address(&pin.gauge_address) else {
            continue;
        };
        let Ok(tid) = parse_u256_decimal(&pin.token_id) else {
            continue;
        };
        if pin.uses_array_earned {
            let key = format!("{:#x}", gauge_addr);
            array_by_gauge
                .entry(key)
                .or_insert_with(|| (gauge_addr, Vec::new()))
                .1
                .push(tid);
        } else {
            let calldata = ICLGaugeLegacyClaim::getRewardCall { tokenId: tid }.abi_encode();
            specs.push(ClaimTxSpec { gauge_addr, calldata });
        }
    }

    for (_, (gauge_addr, token_ids)) in array_by_gauge {
        let calldata = ICLGaugeClaim::claimEmissionsCall {
            account,
            recipient: account,
            tokenIds: token_ids,
        }
        .abi_encode();
        specs.push(ClaimTxSpec { gauge_addr, calldata });
    }

    specs
}

async fn estimate_claim_tx_gas(
    client: &AlloyRpcClient,
    account_str: &str,
    specs: &[ClaimTxSpec],
    fallback_per_tx: u64,
) -> (u64, usize, bool) {
    let Ok(from) = parse_address(account_str) else {
        return (fallback_per_tx, 1, true);
    };
    if specs.is_empty() {
        return (fallback_per_tx, 1, true);
    }

    let mut total_gas: u64 = 0;
    let mut any_fallback = false;
    let mut succeeded = 0usize;

    for spec in specs {
        match client
            .estimate_gas(from, spec.gauge_addr, spec.calldata.clone())
            .await
        {
            Ok(g) if g >= 21_000 => {
                total_gas = total_gas.saturating_add(g);
                succeeded += 1;
            }
            _ => {
                total_gas = total_gas.saturating_add(fallback_per_tx);
                any_fallback = true;
            }
        }
    }

    if succeeded == 0 {
        (fallback_per_tx.saturating_mul(specs.len() as u64), specs.len(), true)
    } else {
        (total_gas, specs.len(), any_fallback)
    }
}

async fn fetch_three_tier_fees(
    client: &AlloyRpcClient,
) -> Result<(f64, f64, f64, f64, f64, f64, f64), String> {
    if let Ok(fh) = client.fee_history(10, &[10.0, 50.0, 90.0]).await {
        if let Some(&next_base) = fh.base_fee_per_gas.last() {
            let next_base_f64 = next_base as f64;
            let mut p10 = Vec::new();
            let mut p50 = Vec::new();
            let mut p90 = Vec::new();
            if let Some(rewards) = fh.reward {
                for row in rewards {
                    if row.len() >= 3 {
                        p10.push(row[0] as f64);
                        p50.push(row[1] as f64);
                        p90.push(row[2] as f64);
                    }
                }
            }
            let (s_tot, s_tip, m_tot, m_tip, f_tot, f_tip) =
                compute_three_tier_fees_wei(next_base_f64, p10, p50, p90);
            return Ok((next_base_f64, s_tot, s_tip, m_tot, m_tip, f_tot, f_tip));
        }
    }

    // Fallback for RPCs that do not implement eth_feeHistory
    let gp = client.gas_price().await? as f64;
    let slow = gp * 0.90;
    let std = gp;
    let fast = gp * 1.25;
    Ok((gp, slow, 0.0, std, 0.0, fast, gp * 0.25))
}

async fn fetch_op_stack_l1_fee(client: &AlloyRpcClient, chain_id: u64, unsigned_tx_len: usize) -> f64 {
    // Base (8453), Optimism (10), Mode (34443), Unichain (130), Ink (57073), Soneium (1868)
    let is_op_stack = matches!(chain_id, 8453 | 10 | 34443 | 130 | 57073 | 1868);
    if !is_op_stack {
        return 0.0;
    }
    let Ok(oracle) = parse_address(OP_STACK_GAS_PRICE_ORACLE) else {
        return 0.0;
    };
    let payload_len = unsigned_tx_len.clamp(120, 4096);
    let synthetic_tx = Bytes::from(vec![0xabu8; payload_len]);
    let calldata = IOpGasPriceOracle::getL1FeeCall { data: synthetic_tx }.abi_encode();
    match client
        .eth_call(oracle, calldata, BlockId::Number(BlockNumberOrTag::Latest))
        .await
    {
        Ok(raw) => decode_u256_word(&raw).map(u256_to_f64).unwrap_or(0.0),
        Err(_) => 0.0,
    }
}

fn make_error_chain_dto(target: &ChainGasTarget, err: String) -> ChainClaimGasDto {
    let zero_tier = |label: &str| GasTierQuoteDto {
        label: label.to_string(),
        total_fee_gwei: 0.0,
        priority_fee_gwei: 0.0,
        eth_cost: 0.0,
        usd_cost: None,
    };
    let chain_id = preset_expected_chain_id(&target.network_preset).unwrap_or(0);
    let label = if target.label.trim().is_empty() {
        if chain_id > 0 {
            default_label_for_chain(chain_id)
        } else {
            "EVM".into()
        }
    } else {
        target.label.clone()
    };
    ChainClaimGasDto {
        source_id: target.source_id.clone(),
        chain_id,
        chain_label: label,
        native_symbol: native_symbol_for_chain(chain_id).into(),
        updated_at_unix: now_unix_secs(),
        block_number: 0,
        used_rpc_label: String::new(),
        gas_units: 0,
        tx_count: 0,
        is_estimated_fallback: true,
        base_fee_gwei: 0.0,
        l1_data_fee_eth: 0.0,
        native_price_usd: None,
        slow: zero_tier("慢"),
        standard: zero_tier("中"),
        fast: zero_tier("快"),
        error: Some(err),
    }
}
