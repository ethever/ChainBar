pub mod contracts;
pub mod gas;
pub mod pricing;
pub mod providers;
pub mod rpc_pool;
pub mod types;

use crate::contracts::{
    scale_amount_to_u256, selector_from_signature_or_hex, u256_to_f64, ICLFactory, ICLGaugeBase,
    ICLGaugeClaim, ICLGaugeEarnedArray, ICLGaugeEarnedDirect, ICLGaugeEarnedSingle,
    ICLGaugeLegacyClaim, IERC20, IMulticall3, INonfungiblePositionManager, IOpGasPriceOracle,
    ISlipstreamQuoterV2, IUniswapV2Pair, IUniswapV4StateView,
};
use crate::gas::{compute_three_tier_fees_wei, estimate_claim_gas_report};
use crate::pricing::{build_price_pool_call, decode_price_pool_usd, probe_base_prices_live};
use crate::providers::{discover_staked_positions, fetch_snapshot};
use crate::rpc_pool::{
    is_block_acceptable, plan_waves, probe_all_enabled, probe_endpoint, ChainHeadInfo, RpcPoolError,
};
use crate::types::{
    DiscoverPositionsRequest, EstimateClaimGasRequest, FetchSnapshotRequest, FfiEnvelope,
    PricePoolDto, ProbeEndpointRequest, ProbePoolRequest, RpcEndpointDto,
    BASE_AERODROME_V2_AERO_USDC, BASE_AERO_ADDRESS, BASE_SLIPSTREAM_QUOTER_V2, BASE_USDC_ADDRESS,
    CANONICAL_MULTICALL3,
};
use alloy::primitives::{Bytes, U256};
use alloy::sol_types::SolCall;
use serde::Serialize;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::OnceLock;
use tokio::runtime::Runtime;

fn runtime() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .thread_name("chainbar-alloy")
            .build()
            .expect("failed to start chainbar-core tokio runtime")
    })
}

fn to_c_json<T: Serialize>(envelope: &FfiEnvelope<T>) -> *mut c_char {
    let json = serde_json::to_string(envelope)
        .unwrap_or_else(|e| format!(r#"{{"ok":false,"errorKind":"serialize","error":"{}"}}"#, e));
    CString::new(json)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul byte in json"}"#).unwrap())
        .into_raw()
}

unsafe fn parse_c_str<'a>(ptr: *const c_char) -> Result<&'a str, String> {
    if ptr.is_null() {
        return Err("null request pointer".into());
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map_err(|e| format!("invalid utf-8: {}", e))
}

fn map_pool_err<T: Serialize>(err: RpcPoolError) -> FfiEnvelope<T> {
    match err {
        RpcPoolError::StaleBlock {
            highest_returned,
            local_block,
        } => FfiEnvelope::stale(highest_returned, local_block, err.to_string()),
        RpcPoolError::NoEnabledEndpoints => {
            FfiEnvelope::err("no_enabled_endpoints", err.to_string())
        }
        RpcPoolError::InvalidInput(msg) => FfiEnvelope::err("invalid_input", msg),
        RpcPoolError::AllEndpointsFailed(_) => {
            FfiEnvelope::err("all_endpoints_failed", err.to_string())
        }
    }
}

/// Core self-test verifying alloy::sol! compile-time selectors, U256 scaling, V4/QuoterV2 pricing,
/// K-of-N wave planning, and strict `blockNumber > localBlock` monotonic guard.
pub fn run_core_self_test() -> Result<String, String> {
    let cases: &[(&str, [u8; 4])] = &[
        ("aggregate3((address,bool,bytes)[])", IMulticall3::aggregate3Call::SELECTOR),
        ("getBlockNumber()", IMulticall3::getBlockNumberCall::SELECTOR),
        ("getCurrentBlockTimestamp()", IMulticall3::getCurrentBlockTimestampCall::SELECTOR),
        ("getChainId()", IMulticall3::getChainIdCall::SELECTOR),
        ("getSlot0(bytes32)", IUniswapV4StateView::getSlot0Call::SELECTOR),
        ("allPoolsLength()", ICLFactory::allPoolsLengthCall::SELECTOR),
        ("allPools(uint256)", ICLFactory::allPoolsCall::SELECTOR),
        ("earned(address)", ICLGaugeEarnedDirect::earnedCall::SELECTOR),
        ("earned(address,uint256)", ICLGaugeEarnedSingle::earnedCall::SELECTOR),
        ("earned(address,uint256[])", ICLGaugeEarnedArray::earnedCall::SELECTOR),
        ("balanceOf(address)", IERC20::balanceOfCall::SELECTOR),
        ("stakedValues(address)", ICLGaugeBase::stakedValuesCall::SELECTOR),
        ("positions(uint256)", INonfungiblePositionManager::positionsCall::SELECTOR),
        (
            "quoteExactInputSingle((address,address,uint256,int24,uint160))",
            ISlipstreamQuoterV2::quoteExactInputSingleCall::SELECTOR,
        ),
        ("getAmountOut(uint256,address)", IUniswapV2Pair::getAmountOutCall::SELECTOR),
        (
            "claimEmissions(address,address,uint256[])",
            ICLGaugeClaim::claimEmissionsCall::SELECTOR,
        ),
        ("getReward(uint256)", ICLGaugeLegacyClaim::getRewardCall::SELECTOR),
        ("getL1Fee(bytes)", IOpGasPriceOracle::getL1FeeCall::SELECTOR),
    ];

    for (sig, sol_sel) in cases {
        let computed = selector_from_signature_or_hex(sig)?;
        if &computed != sol_sel {
            return Err(format!("Selector mismatch for {}", sig));
        }
    }
    if ISlipstreamQuoterV2::quoteExactInputSingleCall::SELECTOR != [0x9e, 0x7d, 0xef, 0xe6] {
        return Err("Slipstream QuoterV2 selector != 0x9e7defe6".into());
    }
    if IUniswapV2Pair::getAmountOutCall::SELECTOR != [0xf1, 0x40, 0xa3, 0x5a] {
        return Err("Aerodrome V2 getAmountOut selector != 0xf140a35a".into());
    }

    // Verify U256 scaling without u64 overflow (> 18.44 tokens at 18 decimals)
    let one_aero = scale_amount_to_u256(1.0, 18)?;
    if one_aero != U256::from(1_000_000_000_000_000_000u64) {
        return Err(format!("1e18 scale mismatch: {}", one_aero));
    }
    let big_aero = scale_amount_to_u256(1234.5, 18)?;
    if u256_to_f64(big_aero) < 1.234e21 {
        return Err("Large U256 scaling failed".into());
    }

    // Verify Uniswap V4 xAERO/USDC sqrtPriceX96 decoding (~$0.3656)
    let v4_pool = PricePoolDto {
        pool_type: "uniswap_v4".into(),
        label: "Uniswap V4".into(),
        pool_or_state_view_address: "0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227".into(),
        v4_pool_id: "0x09289be6aecf0391b22d9b1af27db7b29996cb27f7a296c0d01b2fdb148b58a0".into(),
        quote_symbol: "USDC".into(),
        base_is_token0: true,
        base_decimals: 18,
        quote_decimals: 6,
        use_independent_rpc: false,
        custom_rpc_pool: None,
        custom_multicall3_address: CANONICAL_MULTICALL3.into(),
        quote_input_mode: "fixed_amount".into(),
        quote_input_amount: 1.0,
        token_in_address: String::new(),
        token_out_address: String::new(),
        quoter_tick_spacing: 100,
    };
    let mut slot0_bytes = vec![0u8; 64];
    // 0x0a25c39c30a15ef61b7c = 47904633768178556859516
    let sqrt_val = U256::from_str_radix("a25c39c30a15ef61b7c", 16).unwrap();
    slot0_bytes[..32].copy_from_slice(&sqrt_val.to_be_bytes::<32>());
    let decoded_v4 = decode_price_pool_usd(Some(&Bytes::from(slot0_bytes)), &v4_pool, None)
        .ok_or("V4 price decode returned None")?;
    if (decoded_v4 - 0.36559).abs() > 0.001 {
        return Err(format!("V4 price math mismatch: {}", decoded_v4));
    }

    // Verify Base QuoterV2 fixed & actual-balance decoding
    let mut quoter_pool = PricePoolDto {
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
        quote_input_amount: 1.0,
        token_in_address: BASE_AERO_ADDRESS.into(),
        token_out_address: BASE_USDC_ADDRESS.into(),
        quoter_tick_spacing: 100,
    };
    let q_call = build_price_pool_call(&quoter_pool, Some(50.0))
        .ok_or("QuoterV2 build call returned None")?;
    if !q_call.callData.starts_with(&[0x9e, 0x7d, 0xef, 0xe6]) {
        return Err("QuoterV2 calldata prefix mismatch".into());
    }
    let out_bytes = Bytes::from(U256::from(400_483u64).to_be_bytes::<32>().to_vec());
    let q_price = decode_price_pool_usd(Some(&out_bytes), &quoter_pool, Some(50.0))
        .ok_or("QuoterV2 decode failed")?;
    if (q_price - 0.400483).abs() > 1e-5 {
        return Err(format!("QuoterV2 price mismatch: {}", q_price));
    }

    quoter_pool.quote_input_mode = "actual_balance".into();
    let ten_out = Bytes::from(U256::from(3_950_000u64).to_be_bytes::<32>().to_vec());
    let actual_price = decode_price_pool_usd(Some(&ten_out), &quoter_pool, Some(10.0))
        .ok_or("Actual-balance Quoter decode failed")?;
    if (actual_price - 0.395).abs() > 1e-4 {
        return Err(format!("Actual-balance price mismatch: {}", actual_price));
    }

    // Verify Aerodrome V2 getAmountOut calldata
    let v2_q = PricePoolDto {
        pool_type: "aerodrome_v2_quote".into(),
        pool_or_state_view_address: BASE_AERODROME_V2_AERO_USDC.into(),
        ..quoter_pool.clone()
    };
    let v2_call = build_price_pool_call(&v2_q, None).ok_or("V2 Quote build call None")?;
    if !v2_call.callData.starts_with(&[0xf1, 0x40, 0xa3, 0x5a]) {
        return Err("Aerodrome V2 getAmountOut prefix mismatch".into());
    }

    // Verify strict monotonic block guard (`blockNumber > localBlock`, local=0 when absent)
    let mk_head = |bn: u64, cid: u64| ChainHeadInfo {
        block_number: bn,
        block_timestamp: 1000.0,
        chain_id: cid,
        used_multicall3: true,
    };
    if is_block_acceptable(&mk_head(0, 1), true, 0, None) {
        return Err("Block 0 must be rejected when monotonic enabled".into());
    }
    if !is_block_acceptable(&mk_head(1, 1), true, 0, None) {
        return Err("Block 1 must pass when local is 0".into());
    }
    if is_block_acceptable(&mk_head(100, 1), true, 100, Some(1)) {
        return Err("Equal block == local MUST be rejected".into());
    }
    if !is_block_acceptable(&mk_head(101, 1), true, 100, Some(1)) {
        return Err("Newer block > local must pass".into());
    }
    if !is_block_acceptable(&mk_head(50, 8453), true, 100, Some(1)) {
        return Err("Different chain resets watermark to 0".into());
    }

    // Verify K-of-N wave partitioning
    let eps: Vec<RpcEndpointDto> = (1..=5)
        .map(|i| RpcEndpointDto {
            id: format!("00000000-0000-0000-0000-00000000000{}", i),
            label: format!("RPC-{}", i),
            url: format!("https://rpc{}.example", i),
            enabled: true,
        })
        .collect();
    let waves = plan_waves(&eps, "fastest_k_of_n", 2);
    let shapes: Vec<usize> = waves.iter().map(|w| w.len()).collect();
    if shapes != vec![2, 2, 1] {
        return Err(format!("K-of-N wave shape mismatch: {:?}", shapes));
    }

    // Verify 3-tier EIP-1559 gas ordering (slow <= standard <= fast) & claimEmissions selector
    if ICLGaugeClaim::claimEmissionsCall::SELECTOR != [0x09, 0x90, 0x24, 0x77] {
        return Err("Aero claimEmissions selector != 0x09902477".into());
    }
    let (s_tot, _, m_tot, _, f_tot, _) = compute_three_tier_fees_wei(
        300_000_000.0,
        vec![10_000_000.0, 20_000_000.0, 15_000_000.0],
        vec![100_000_000.0, 120_000_000.0, 150_000_000.0],
        vec![500_000_000.0, 1_000_000_000.0, 800_000_000.0],
    );
    if !(s_tot <= m_tot && m_tot <= f_tot && s_tot > 300_000_000.0) {
        return Err(format!("3-tier gas math invalid: {}, {}, {}", s_tot, m_tot, f_tot));
    }

    Ok(format!(
        "RUST_ALLOY_CORE_OK (v{} · Alloy 1.x): {} sol! selectors, U256 scaling, V4 (${:.4}), QuoterV2 (${:.4}), 3-tier Claim Gas & strict monotonic guard verified",
        env!("CARGO_PKG_VERSION"),
        cases.len(),
        decoded_v4,
        q_price
    ))
}

// MARK: - C FFI Exports

#[no_mangle]
pub unsafe extern "C" fn chainbar_core_version() -> *mut c_char {
    let ver = format!("chainbar-core v{} (Rust + Alloy)", env!("CARGO_PKG_VERSION"));
    to_c_json(&FfiEnvelope::success(ver))
}

#[no_mangle]
pub unsafe extern "C" fn chainbar_core_self_test() -> *mut c_char {
    match run_core_self_test() {
        Ok(msg) => to_c_json(&FfiEnvelope::success(msg)),
        Err(e) => to_c_json(&FfiEnvelope::<String>::err("self_test_failed", e)),
    }
}

#[no_mangle]
pub unsafe extern "C" fn chainbar_fetch_snapshot(req_json: *const c_char) -> *mut c_char {
    let raw = match parse_c_str(req_json) {
        Ok(s) => s,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", e)),
    };
    let req: FetchSnapshotRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", format!("JSON 解析失败：{}", e))),
    };
    let res = runtime().block_on(fetch_snapshot(req));
    match res {
        Ok(snap) => to_c_json(&FfiEnvelope::success(snap)),
        Err(err) => to_c_json(&map_pool_err::<()>(err)),
    }
}

#[no_mangle]
pub unsafe extern "C" fn chainbar_discover_staked_positions(req_json: *const c_char) -> *mut c_char {
    let raw = match parse_c_str(req_json) {
        Ok(s) => s,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", e)),
    };
    let req: DiscoverPositionsRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", format!("JSON 解析失败：{}", e))),
    };
    let res = runtime().block_on(discover_staked_positions(&req.source));
    match res {
        Ok(resp) => to_c_json(&FfiEnvelope::success(resp)),
        Err(err) => to_c_json(&map_pool_err::<()>(err)),
    }
}

#[no_mangle]
pub unsafe extern "C" fn chainbar_probe_endpoint(req_json: *const c_char) -> *mut c_char {
    let raw = match parse_c_str(req_json) {
        Ok(s) => s,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", e)),
    };
    let req: ProbeEndpointRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", format!("JSON 解析失败：{}", e))),
    };
    let res = runtime().block_on(probe_endpoint(
        &req.endpoint,
        &req.multicall3_address,
        req.timeout_seconds,
    ));
    to_c_json(&FfiEnvelope::success(res))
}

#[no_mangle]
pub unsafe extern "C" fn chainbar_probe_pool(req_json: *const c_char) -> *mut c_char {
    let raw = match parse_c_str(req_json) {
        Ok(s) => s,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", e)),
    };
    let req: ProbePoolRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", format!("JSON 解析失败：{}", e))),
    };
    let res = runtime().block_on(probe_all_enabled(&req.pool, &req.multicall3_address));
    to_c_json(&FfiEnvelope::success(res))
}

#[no_mangle]
pub unsafe extern "C" fn chainbar_probe_base_prices() -> *mut c_char {
    let res = runtime().block_on(probe_base_prices_live());
    match res {
        Ok(resp) => to_c_json(&FfiEnvelope::success(resp)),
        Err(e) => to_c_json(&FfiEnvelope::<()>::err("rpc_error", e)),
    }
}

#[no_mangle]
pub unsafe extern "C" fn chainbar_estimate_claim_gas(req_json: *const c_char) -> *mut c_char {
    let raw = match parse_c_str(req_json) {
        Ok(s) => s,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", e)),
    };
    let req: EstimateClaimGasRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => return to_c_json(&FfiEnvelope::<()>::err("invalid_input", format!("JSON 解析失败：{}", e))),
    };
    let res = runtime().block_on(estimate_claim_gas_report(req));
    match res {
        Ok(report) => to_c_json(&FfiEnvelope::success(report)),
        Err(err) => to_c_json(&map_pool_err::<()>(err)),
    }
}

#[no_mangle]
pub unsafe extern "C" fn chainbar_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::compute_position_geometry;

    #[test]
    fn core_self_test_passes() {
        let msg = run_core_self_test().expect("core self test must pass");
        assert!(msg.contains("RUST_ALLOY_CORE_OK"));
    }

    #[test]
    fn cl_position_geometry_in_range_and_out_of_range() {
        let sqrt_p = 1.0001_f64.powf(-201185.0 / 2.0);
        let g = compute_position_geometry(
            -202200,
            -195000,
            1e15,
            sqrt_p,
            -201185,
            "USDC",
            "WETH",
            6,
            18,
        );
        assert!(g.in_range);
        assert!(g.liquidity_usd.unwrap_or(0.0) > 0.0);
        assert_eq!(g.price_unit_label, "USDC/WETH");

        let g_out = compute_position_geometry(
            -202200,
            -195000,
            1e15,
            sqrt_p,
            -194000,
            "USDC",
            "WETH",
            6,
            18,
        );
        assert!(!g_out.in_range);
    }
}
