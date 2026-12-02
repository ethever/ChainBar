use crate::contracts::{
    build_mc3_call, decode_slot0_head, decode_u256_word, parse_address, parse_bytes32,
    scale_amount_to_u256, u256_to_f64, u256_to_f64_scaled, ICLPool, IMulticall3,
    ISlipstreamQuoterV2, IUniswapV2Pair, IUniswapV4StateView,
};
use crate::rpc_pool::execute_multicall_with_head;
use crate::types::{
    BasePriceProbeEntryDto, BasePriceProbeResponseDto, PricePoolDto, RpcPoolDto,
    BASE_AERODROME_CL_AERO_USDC_100, BASE_AERODROME_V2_AERO_USDC, BASE_AERO_ADDRESS,
    BASE_SLIPSTREAM_QUOTER_V2, BASE_USDC_ADDRESS, CANONICAL_MULTICALL3,
};
use alloy::eips::{BlockId, BlockNumberOrTag};
use alloy::primitives::{Bytes, Signed, U160, U256};
use alloy::sol_types::SolCall;

/// Build a typed alloy::sol! Multicall3 sub-call for any supported on-chain pricing mechanism:
/// Uniswap V4 StateView.getSlot0, Uniswap V3 / Aero CL slot0, V2 getReserves,
/// Aerodrome Slipstream QuoterV2.quoteExactInputSingle, or Aerodrome V2 getAmountOut.
pub fn build_price_pool_call(
    pool: &PricePoolDto,
    actual_balance: Option<f64>,
) -> Option<IMulticall3::Call3> {
    match pool.pool_type.as_str() {
        "disabled" => None,
        "uniswap_v4" => {
            let state_view = parse_address(&pool.pool_or_state_view_address).ok()?;
            let pool_id = parse_bytes32(&pool.v4_pool_id).ok()?;
            let data = IUniswapV4StateView::getSlot0Call { poolId: pool_id }.abi_encode();
            Some(build_mc3_call(state_view, data))
        }
        "uniswap_v3_cl" => {
            let addr = parse_address(&pool.pool_or_state_view_address).ok()?;
            let data = ICLPool::slot0Call {}.abi_encode();
            Some(build_mc3_call(addr, data))
        }
        "uniswap_v2" => {
            let addr = parse_address(&pool.pool_or_state_view_address).ok()?;
            let data = IUniswapV2Pair::getReservesCall {}.abi_encode();
            Some(build_mc3_call(addr, data))
        }
        "slipstream_quoter" => {
            let quoter = parse_address(&pool.pool_or_state_view_address).ok()?;
            let token_in = parse_address(&pool.token_in_address).ok()?;
            let token_out = parse_address(&pool.token_out_address).ok()?;
            let amt_in_f64 = pool.effective_input_amount(actual_balance);
            let amount_in = scale_amount_to_u256(amt_in_f64, pool.base_decimals).ok()?;
            let tick_spacing = Signed::<24, 1>::try_from(pool.quoter_tick_spacing).ok()?;
            let params = ISlipstreamQuoterV2::QuoteExactInputSingleParams {
                tokenIn: token_in,
                tokenOut: token_out,
                amountIn: amount_in,
                tickSpacing: tick_spacing,
                sqrtPriceLimitX96: U160::ZERO,
            };
            let data = ISlipstreamQuoterV2::quoteExactInputSingleCall { params }.abi_encode();
            Some(build_mc3_call(quoter, data))
        }
        "aerodrome_v2_quote" => {
            let pair = parse_address(&pool.pool_or_state_view_address).ok()?;
            let token_in = parse_address(&pool.token_in_address).ok()?;
            let amt_in_f64 = pool.effective_input_amount(actual_balance);
            let amount_in = scale_amount_to_u256(amt_in_f64, pool.base_decimals).ok()?;
            let data = IUniswapV2Pair::getAmountOutCall {
                amountIn: amount_in,
                tokenIn: token_in,
            }
            .abi_encode();
            Some(build_mc3_call(pair, data))
        }
        _ => None,
    }
}

/// Decode base-in-quote USD unit price from the raw return bytes of `build_price_pool_call`.
pub fn decode_price_pool_usd(
    raw_bytes: Option<&Bytes>,
    pool: &PricePoolDto,
    actual_balance: Option<f64>,
) -> Option<f64> {
    let bytes = raw_bytes?;
    if bytes.is_empty() {
        return None;
    }

    match pool.pool_type.as_str() {
        "disabled" => None,
        "uniswap_v4" | "uniswap_v3_cl" => {
            let (sqrt_p, _) = decode_slot0_head(bytes)?;
            if sqrt_p <= 0.0 || !sqrt_p.is_finite() {
                return None;
            }
            let raw_p1_per_p0 = sqrt_p * sqrt_p;
            let price = if pool.base_is_token0 {
                raw_p1_per_p0 * 10f64.powi(pool.base_decimals - pool.quote_decimals)
            } else {
                let denom = raw_p1_per_p0 * 10f64.powi(pool.quote_decimals - pool.base_decimals);
                if denom <= 0.0 {
                    return None;
                }
                1.0 / denom
            };
            (price.is_finite() && price > 0.0).then_some(price)
        }
        "uniswap_v2" => {
            let decoded = IUniswapV2Pair::getReservesCall::abi_decode_returns(bytes).ok()?;
            let r0 = u256_to_f64(U256::from(decoded.reserve0));
            let r1 = u256_to_f64(U256::from(decoded.reserve1));
            if r0 <= 0.0 || r1 <= 0.0 {
                return None;
            }
            let price = if pool.base_is_token0 {
                let base_amt = r0 / 10f64.powi(pool.base_decimals);
                let quote_amt = r1 / 10f64.powi(pool.quote_decimals);
                quote_amt / base_amt
            } else {
                let quote_amt = r0 / 10f64.powi(pool.quote_decimals);
                let base_amt = r1 / 10f64.powi(pool.base_decimals);
                quote_amt / base_amt
            };
            (price.is_finite() && price > 0.0).then_some(price)
        }
        "slipstream_quoter" | "aerodrome_v2_quote" => {
            let amount_out_raw = decode_u256_word(bytes)?;
            let amount_out_quote = u256_to_f64_scaled(amount_out_raw, pool.quote_decimals);
            let input_base = pool.effective_input_amount(actual_balance);
            if input_base <= 0.0 || amount_out_quote <= 0.0 {
                return None;
            }
            let unit_price = amount_out_quote / input_base;
            (unit_price.is_finite() && unit_price > 0.0).then_some(unit_price)
        }
        _ => None,
    }
}

/// Executes a standalone price lookup (cross-chain RPC or actual-balance Quoter mode).
pub async fn fetch_standalone_price_usd(
    price_pool: &PricePoolDto,
    fallback_rpc_pool: &RpcPoolDto,
    fallback_mc3: &str,
    actual_balance: Option<f64>,
) -> Option<f64> {
    let call = build_price_pool_call(price_pool, actual_balance)?;
    let (mut target_pool, mc3) = if price_pool.use_independent_rpc {
        let p = price_pool
            .custom_rpc_pool
            .clone()
            .unwrap_or_else(RpcPoolDto::default_base);
        let m = if price_pool.custom_multicall3_address.trim().is_empty() {
            CANONICAL_MULTICALL3.to_string()
        } else {
            price_pool.custom_multicall3_address.clone()
        };
        (p, m)
    } else {
        let m = if fallback_mc3.trim().is_empty() {
            CANONICAL_MULTICALL3.to_string()
        } else {
            fallback_mc3.to_string()
        };
        (fallback_rpc_pool.clone(), m)
    };
    target_pool.require_monotonic_block = false;

    let outcome = execute_multicall_with_head(
        &target_pool,
        &mc3,
        &[call],
        BlockId::Number(BlockNumberOrTag::Latest),
        0,
        None,
    )
    .await
    .ok()?;
    let raw = outcome.results.first().and_then(|o| o.as_ref());
    decode_price_pool_usd(raw, price_pool, actual_balance)
}

/// Live Base Mainnet cross-chain probe verifying Slipstream QuoterV2 (1 & 1000 AERO),
/// Aerodrome V2 getAmountOut (1 AERO), and Aerodrome CL Spot (ts=100) via a single Multicall3.
pub async fn probe_base_prices_live() -> Result<BasePriceProbeResponseDto, String> {
    let make_quoter = |amt: f64| PricePoolDto {
        pool_type: "slipstream_quoter".into(),
        label: "Base QuoterV2".into(),
        pool_or_state_view_address: BASE_SLIPSTREAM_QUOTER_V2.into(),
        v4_pool_id: String::new(),
        quote_symbol: "USDC".into(),
        base_is_token0: false,
        base_decimals: 18,
        quote_decimals: 6,
        use_independent_rpc: true,
        custom_rpc_pool: None,
        custom_multicall3_address: CANONICAL_MULTICALL3.into(),
        quote_input_mode: "fixed_amount".into(),
        quote_input_amount: amt,
        token_in_address: BASE_AERO_ADDRESS.into(),
        token_out_address: BASE_USDC_ADDRESS.into(),
        quoter_tick_spacing: 100,
    };

    let v2_quote = PricePoolDto {
        pool_type: "aerodrome_v2_quote".into(),
        label: "Base V2 Quote".into(),
        pool_or_state_view_address: BASE_AERODROME_V2_AERO_USDC.into(),
        v4_pool_id: String::new(),
        quote_symbol: "USDC".into(),
        base_is_token0: false,
        base_decimals: 18,
        quote_decimals: 6,
        use_independent_rpc: true,
        custom_rpc_pool: None,
        custom_multicall3_address: CANONICAL_MULTICALL3.into(),
        quote_input_mode: "fixed_amount".into(),
        quote_input_amount: 1.0,
        token_in_address: BASE_AERO_ADDRESS.into(),
        token_out_address: BASE_USDC_ADDRESS.into(),
        quoter_tick_spacing: 0,
    };

    let cl_spot = PricePoolDto {
        pool_type: "uniswap_v3_cl".into(),
        label: "Base CL Spot".into(),
        pool_or_state_view_address: BASE_AERODROME_CL_AERO_USDC_100.into(),
        v4_pool_id: String::new(),
        quote_symbol: "USDC".into(),
        base_is_token0: false,
        base_decimals: 18,
        quote_decimals: 6,
        use_independent_rpc: true,
        custom_rpc_pool: None,
        custom_multicall3_address: CANONICAL_MULTICALL3.into(),
        quote_input_mode: "fixed_amount".into(),
        quote_input_amount: 1.0,
        token_in_address: String::new(),
        token_out_address: String::new(),
        quoter_tick_spacing: 100,
    };

    let items = vec![
        ("Base Slipstream QuoterV2 (1 AERO)", make_quoter(1.0)),
        ("Base Slipstream QuoterV2 (1000 AERO)", make_quoter(1000.0)),
        ("Base Aerodrome V2 Quote (1 AERO)", v2_quote),
        ("Base Aerodrome CL Spot (ts=100)", cl_spot),
    ];

    let calls: Vec<IMulticall3::Call3> = items
        .iter()
        .filter_map(|(_, cfg)| build_price_pool_call(cfg, None))
        .collect();

    let rpc_pool = RpcPoolDto::default_base();
    let outcome = execute_multicall_with_head(
        &rpc_pool,
        CANONICAL_MULTICALL3,
        &calls,
        BlockId::Number(BlockNumberOrTag::Latest),
        0,
        None,
    )
    .await
    .map_err(|e| e.to_string())?;

    let mut entries = Vec::with_capacity(items.len());
    for (i, (label, cfg)) in items.iter().enumerate() {
        let price = decode_price_pool_usd(outcome.results[i].as_ref(), cfg, None)
            .ok_or_else(|| format!("无法解码 {} 价格", label))?;
        entries.push(BasePriceProbeEntryDto {
            label: (*label).to_string(),
            price_usd: price,
        });
    }

    Ok(BasePriceProbeResponseDto {
        chain_id: outcome.head.chain_id,
        block_number: outcome.head.block_number,
        winner_label: outcome.winner.display_label(),
        latency_ms: outcome.latency_ms,
        entries,
    })
}
