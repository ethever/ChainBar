use crate::contracts::{
    build_mc3_call, decode_erc20_symbol, decode_position_ticks_and_liquidity, decode_slot0_head,
    decode_u256_word, parse_address, parse_u256_decimal, selector_from_signature_or_hex,
    u256_to_f64_scaled, ICLFactory, ICLGaugeBase, ICLGaugeEarnedArray, ICLGaugeEarnedDirect,
    ICLGaugeEarnedSingle, ICLPool, IERC20, IMulticall3, INonfungiblePositionManager,
};
use crate::pricing::{build_price_pool_call, decode_price_pool_usd, fetch_standalone_price_usd};
use crate::rpc_pool::{
    execute_multicall_with_fallback, execute_multicall_with_head, AlloyRpcClient, RpcPoolError,
};
use crate::types::{
    format_token, format_usd, short_address, AeroChainSourceDto, AeroPositionDetailDto,
    ChainSourceHeadDto, DiscoverPositionsResponse, DiscoveredStakedPositionDto,
    FetchSnapshotRequest, KeyMetricDto, PinnedPositionDto, PricePoolDto, RpcPoolDto,
    SnapshotResponseDto, CANONICAL_MULTICALL3,
};
use alloy::eips::{BlockId, BlockNumberOrTag};
use alloy::primitives::{Address, U256};
use alloy::sol_types::{SolCall, SolValue};
use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::task::JoinSet;

const DISCOVERY_TTL: Duration = Duration::from_secs(600);

const STABLE_SYMBOLS: &[&str] = &[
    "USDC", "USDT", "DAI", "USDS", "USDBC", "CRVUSD", "GHO", "LUSD", "FRAX", "PYUSD", "USDC.E",
];

#[derive(Debug, Clone)]
struct PoolGaugePair {
    pool: Address,
    gauge: Address,
}

#[derive(Debug, Clone)]
struct GaugeMeta {
    pool: Address,
    gauge: Address,
    symbol0: String,
    symbol1: String,
    decimals0: i32,
    decimals1: i32,
    tick_spacing: i32,
}

#[derive(Debug, Clone)]
struct PairCacheEntry {
    fetched_at: Instant,
    pairs: Vec<PoolGaugePair>,
}

#[derive(Debug, Clone)]
struct SourceFetchResult {
    source_key: String,
    source: AeroChainSourceDto,
    chain_head: ChainSourceHeadDto,
    used_rpc_url: String,
    earned: f64,
    deferred: f64,
    liquidity_usd: f64,
    has_liquidity_usd: bool,
    any_out_of_range: bool,
    positions: Vec<AeroPositionDetailDto>,
    daily_aero_rate: Option<f64>,
    inline_price_usd: Option<f64>,
    auto_pinned_positions: Option<Vec<PinnedPositionDto>>,
    guidance_note: Option<String>,
}

#[derive(Default)]
struct CoreCache {
    pair_discovery: HashMap<String, PairCacheEntry>,
    gauge_meta: HashMap<String, GaugeMeta>,
    last_source_results: HashMap<String, HashMap<String, SourceFetchResult>>,
    last_known_price_usd: HashMap<String, f64>,
}

fn cache() -> &'static Mutex<CoreCache> {
    static CACHE: OnceLock<Mutex<CoreCache>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(CoreCache::default()))
}

fn now_unix_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn is_stable_symbol(sym: &str) -> bool {
    let upper = sym.to_uppercase();
    STABLE_SYMBOLS.iter().any(|&s| s == upper)
}

fn effective_mc3(raw: &str) -> &str {
    let t = raw.trim();
    if t.is_empty() {
        CANONICAL_MULTICALL3
    } else {
        t
    }
}

// MARK: - CL Position Geometry Math

pub struct PositionGeometry {
    pub tick_lower: i32,
    pub tick_upper: i32,
    pub has_liquidity: bool,
    pub in_range: bool,
    pub amount0: f64,
    pub amount1: f64,
    pub liquidity_usd: Option<f64>,
    pub price_unit_label: String,
    pub current_price: f64,
    pub range_min_price: f64,
    pub range_max_price: f64,
}

pub fn compute_position_geometry(
    tick_lower: i32,
    tick_upper: i32,
    liquidity: f64,
    sqrt_p: f64,
    current_tick: i32,
    symbol0: &str,
    symbol1: &str,
    decimals0: i32,
    decimals1: i32,
) -> PositionGeometry {
    let has_liquidity = liquidity > 0.0;
    let in_range = has_liquidity && current_tick >= tick_lower && current_tick < tick_upper;

    let sqrt_a = 1.0001_f64.powf(tick_lower as f64 / 2.0);
    let sqrt_b = 1.0001_f64.powf(tick_upper as f64 / 2.0);

    let (raw0, raw1) = if sqrt_p <= 0.0 || liquidity <= 0.0 {
        (0.0, 0.0)
    } else if sqrt_p <= sqrt_a {
        (liquidity * (1.0 / sqrt_a - 1.0 / sqrt_b), 0.0)
    } else if sqrt_p >= sqrt_b {
        (0.0, liquidity * (sqrt_b - sqrt_a))
    } else {
        (
            liquidity * (1.0 / sqrt_p - 1.0 / sqrt_b),
            liquidity * (sqrt_p - sqrt_a),
        )
    };

    let amt0 = raw0 / 10f64.powi(decimals0);
    let amt1 = raw1 / 10f64.powi(decimals1);

    let scale = 10f64.powi(decimals0 - decimals1);
    let p1_per_0 = (sqrt_p * sqrt_p) * scale;
    let p_lower_1_per_0 = 1.0001_f64.powi(tick_lower) * scale;
    let p_upper_1_per_0 = 1.0001_f64.powi(tick_upper) * scale;

    let t0_stable = is_stable_symbol(symbol0);
    let t1_stable = is_stable_symbol(symbol1);

    let (price_unit_label, current_price, range_min, range_max, liq_usd) =
        if t0_stable && !t1_stable && p1_per_0 > 0.0 {
            let cur = 1.0 / p1_per_0;
            let a = 1.0 / p_upper_1_per_0;
            let b = 1.0 / p_lower_1_per_0;
            (
                format!("{}/{}", symbol0, symbol1),
                cur,
                a.min(b),
                a.max(b),
                Some(amt0 + amt1 * cur),
            )
        } else if t1_stable && !t0_stable {
            (
                format!("{}/{}", symbol1, symbol0),
                p1_per_0,
                p_lower_1_per_0.min(p_upper_1_per_0),
                p_lower_1_per_0.max(p_upper_1_per_0),
                Some(amt0 * p1_per_0 + amt1),
            )
        } else {
            (
                format!("{}/{}", symbol1, symbol0),
                p1_per_0,
                p_lower_1_per_0.min(p_upper_1_per_0),
                p_lower_1_per_0.max(p_upper_1_per_0),
                None,
            )
        };

    PositionGeometry {
        tick_lower,
        tick_upper,
        has_liquidity,
        in_range,
        amount0: amt0,
        amount1: amt1,
        liquidity_usd: liq_usd,
        price_unit_label,
        current_price,
        range_min_price: range_min,
        range_max_price: range_max,
    }
}

// MARK: - Top-Level Snapshot Router

pub async fn fetch_snapshot(req: FetchSnapshotRequest) -> Result<SnapshotResponseDto, RpcPoolError> {
    match req.kind.as_str() {
        "aero_rewards" => fetch_aero_snapshot(req).await,
        "token_balance" => fetch_token_balance_snapshot(req).await,
        "custom_eth_call" => fetch_custom_call_snapshot(req).await,
        other => Err(RpcPoolError::InvalidInput(format!("未知的监控模板类型：{}", other))),
    }
}

// MARK: - Config-Time Full-Factory Staked Position Scanner

pub async fn discover_staked_positions(
    source: &AeroChainSourceDto,
) -> Result<DiscoverPositionsResponse, RpcPoolError> {
    let account = parse_address(&source.account_address).map_err(RpcPoolError::InvalidInput)?;
    let position_manager =
        parse_address(&source.position_manager_address).map_err(RpcPoolError::InvalidInput)?;
    let mc3 = effective_mc3(&source.multicall3_address);

    let mut scan_pool = source.rpc_pool.clone();
    scan_pool.require_monotonic_block = false;
    scan_pool.request_timeout_seconds = scan_pool.request_timeout_seconds.max(18);

    let pairs = resolve_pool_gauge_pairs(
        &scan_pool,
        mc3,
        &source.cl_factory_address,
        &source.specific_gauge_address,
    )
    .await?;

    if pairs.is_empty() {
        return Ok(DiscoverPositionsResponse {
            positions: Vec::new(),
            scanned_gauge_count: 0,
        });
    }

    let mut probe_calls = Vec::with_capacity(pairs.len() * 2);
    for p in &pairs {
        probe_calls.push(build_mc3_call(
            p.gauge,
            ICLGaugeBase::stakedLengthCall { depositor: account }.abi_encode(),
        ));
        probe_calls.push(build_mc3_call(
            p.gauge,
            ICLGaugeEarnedDirect::earnedCall { account }.abi_encode(),
        ));
    }

    let probe_outcome = execute_multicall_with_head(
        &scan_pool,
        mc3,
        &probe_calls,
        BlockId::Number(BlockNumberOrTag::Latest),
        0,
        None,
    )
    .await?;

    let mut active_pairs: Vec<(PoolGaugePair, Option<f64>)> = Vec::new();
    for (i, p) in pairs.iter().enumerate() {
        let slen = probe_outcome.results[i * 2]
            .as_ref()
            .and_then(|b| ICLGaugeBase::stakedLengthCall::abi_decode_returns(b).ok())
            .and_then(|v| usize::try_from(v).ok())
            .unwrap_or(0);
        let earn_direct = probe_outcome.results[i * 2 + 1]
            .as_ref()
            .and_then(|b| decode_u256_word(b))
            .map(|v| u256_to_f64_scaled(v, 18));
        if slen > 0 {
            active_pairs.push((p.clone(), earn_direct));
        }
    }

    if active_pairs.is_empty() {
        return Ok(DiscoverPositionsResponse {
            positions: Vec::new(),
            scanned_gauge_count: pairs.len(),
        });
    }

    // Lazy metadata: ONLY resolve token0/token1/symbol/decimals/tickSpacing for active gauges!
    let pair_list: Vec<PoolGaugePair> = active_pairs.iter().map(|(p, _)| p.clone()).collect();
    let metas = resolve_metadata_for_pairs(
        &probe_outcome.winner_client,
        &scan_pool,
        mc3,
        &pair_list,
    )
    .await
    .map_err(RpcPoolError::AllEndpointsFailed)?;

    let meta_by_pool: HashMap<Address, GaugeMeta> =
        metas.into_iter().map(|m| (m.pool, m)).collect();

    let active_gauges: Vec<(GaugeMeta, Option<f64>)> = active_pairs
        .into_iter()
        .filter_map(|(p, earn)| meta_by_pool.get(&p.pool).cloned().map(|m| (m, earn)))
        .collect();

    if active_gauges.is_empty() {
        return Ok(DiscoverPositionsResponse {
            positions: Vec::new(),
            scanned_gauge_count: pairs.len(),
        });
    }

    let mut detail_calls = Vec::with_capacity(active_gauges.len() * 2);
    for (g, _) in &active_gauges {
        detail_calls.push(build_mc3_call(
            g.gauge,
            ICLGaugeBase::stakedValuesCall { depositor: account }.abi_encode(),
        ));
        detail_calls.push(build_mc3_call(g.pool, ICLPool::slot0Call {}.abi_encode()));
    }
    let detail_res = execute_multicall_with_fallback(
        &probe_outcome.winner_client,
        &scan_pool,
        mc3,
        &detail_calls,
        BlockId::Number(BlockNumberOrTag::Latest),
    )
    .await
    .map_err(RpcPoolError::AllEndpointsFailed)?;

    struct PosToQuery {
        meta: GaugeMeta,
        earned_direct: Option<f64>,
        token_count_in_gauge: usize,
        token_id: U256,
        sqrt_p: f64,
        current_tick: i32,
    }

    let mut to_query: Vec<PosToQuery> = Vec::new();
    for (i, (g, earn_direct)) in active_gauges.iter().enumerate() {
        let tids = detail_res[i * 2]
            .as_ref()
            .and_then(|b| ICLGaugeBase::stakedValuesCall::abi_decode_returns(b).ok())
            .unwrap_or_default();
        let (sqrt_p, current_tick) = detail_res[i * 2 + 1]
            .as_ref()
            .and_then(|b| decode_slot0_head(b))
            .unwrap_or((0.0, 0));
        let count = tids.len();
        for tid in tids {
            to_query.push(PosToQuery {
                meta: g.clone(),
                earned_direct: *earn_direct,
                token_count_in_gauge: count,
                token_id: tid,
                sqrt_p,
                current_tick,
            });
        }
    }

    if to_query.is_empty() {
        return Ok(DiscoverPositionsResponse {
            positions: Vec::new(),
            scanned_gauge_count: pairs.len(),
        });
    }

    let mut pos_calls = Vec::with_capacity(to_query.len() * 3);
    for q in &to_query {
        pos_calls.push(build_mc3_call(
            position_manager,
            INonfungiblePositionManager::positionsCall { tokenId: q.token_id }.abi_encode(),
        ));
        pos_calls.push(build_mc3_call(
            q.meta.gauge,
            ICLGaugeEarnedArray::earnedCall {
                account,
                tokenIds: vec![q.token_id],
            }
            .abi_encode(),
        ));
        pos_calls.push(build_mc3_call(
            q.meta.gauge,
            ICLGaugeEarnedSingle::earnedCall {
                account,
                tokenId: q.token_id,
            }
            .abi_encode(),
        ));
    }

    let pos_res = execute_multicall_with_fallback(
        &probe_outcome.winner_client,
        &scan_pool,
        mc3,
        &pos_calls,
        BlockId::Number(BlockNumberOrTag::Latest),
    )
    .await
    .map_err(RpcPoolError::AllEndpointsFailed)?;

    let mut discovered = Vec::with_capacity(to_query.len());
    for (idx, q) in to_query.iter().enumerate() {
        let (tl, tu, liq) = pos_res[idx * 3]
            .as_ref()
            .and_then(|b| decode_position_ticks_and_liquidity(b))
            .unwrap_or((0, 0, 0.0));
        let geom = compute_position_geometry(
            tl,
            tu,
            liq,
            q.sqrt_p,
            q.current_tick,
            &q.meta.symbol0,
            &q.meta.symbol1,
            q.meta.decimals0,
            q.meta.decimals1,
        );

        let (pos_earned, uses_array) = if let Some(v) = pos_res[idx * 3 + 1]
            .as_ref()
            .and_then(|b| decode_u256_word(b))
            .map(|u| u256_to_f64_scaled(u, 18))
        {
            (v, true)
        } else if let Some(v) = pos_res[idx * 3 + 2]
            .as_ref()
            .and_then(|b| decode_u256_word(b))
            .map(|u| u256_to_f64_scaled(u, 18))
        {
            (v, false)
        } else if q.token_count_in_gauge == 1 {
            (q.earned_direct.unwrap_or(0.0), true)
        } else {
            (0.0, true)
        };

        discovered.push(DiscoveredStakedPositionDto {
            token_id: q.token_id.to_string(),
            chain_label: source.display_badge(),
            pool_address: format!("{:?}", q.meta.pool),
            gauge_address: format!("{:?}", q.meta.gauge),
            token0_symbol: q.meta.symbol0.clone(),
            token1_symbol: q.meta.symbol1.clone(),
            decimals0: q.meta.decimals0,
            decimals1: q.meta.decimals1,
            tick_spacing: q.meta.tick_spacing,
            in_range: geom.in_range,
            liquidity_usd: geom.liquidity_usd,
            earned_reward: pos_earned,
            uses_array_earned: uses_array,
        });
    }

    discovered.sort_by(|a, b| {
        let la = a.liquidity_usd.unwrap_or(-1.0);
        let lb = b.liquidity_usd.unwrap_or(-1.0);
        if (la - lb).abs() > 0.01 {
            lb.partial_cmp(&la).unwrap_or(std::cmp::Ordering::Equal)
        } else {
            a.token_id.cmp(&b.token_id)
        }
    });

    Ok(DiscoverPositionsResponse {
        positions: discovered,
        scanned_gauge_count: pairs.len(),
    })
}

async fn resolve_pool_gauge_pairs(
    pool_config: &RpcPoolDto,
    mc3: &str,
    cl_factory_str: &str,
    specific_gauge_str: &str,
) -> Result<Vec<PoolGaugePair>, RpcPoolError> {
    let specific = specific_gauge_str.trim();
    if !specific.is_empty() {
        let gauge_addr = parse_address(specific).map_err(RpcPoolError::InvalidInput)?;
        let call = build_mc3_call(gauge_addr, ICLGaugeBase::poolCall {}.abi_encode());
        let outcome = execute_multicall_with_head(
            pool_config,
            mc3,
            &[call],
            BlockId::Number(BlockNumberOrTag::Latest),
            0,
            None,
        )
        .await?;
        let pool_addr = outcome.results[0]
            .as_ref()
            .and_then(|b| ICLGaugeBase::poolCall::abi_decode_returns(b).ok())
            .ok_or_else(|| RpcPoolError::AllEndpointsFailed("无法读取指定 Gauge 的 pool() 地址".into()))?;
        return Ok(vec![PoolGaugePair {
            pool: pool_addr,
            gauge: gauge_addr,
        }]);
    }

    let factory_addr = parse_address(cl_factory_str).map_err(RpcPoolError::InvalidInput)?;
    let cache_key = format!("{}|{:?}", pool_config.cache_identity(), factory_addr);
    {
        let guard = cache().lock().unwrap();
        if let Some(entry) = guard.pair_discovery.get(&cache_key) {
            if entry.fetched_at.elapsed() < DISCOVERY_TTL {
                return Ok(entry.pairs.clone());
            }
        }
    }

    let len_call = build_mc3_call(factory_addr, ICLFactory::allPoolsLengthCall {}.abi_encode());
    let len_outcome = execute_multicall_with_head(
        pool_config,
        mc3,
        &[len_call],
        BlockId::Number(BlockNumberOrTag::Latest),
        0,
        None,
    )
    .await?;

    let total_pools = len_outcome.results[0]
        .as_ref()
        .and_then(|b| ICLFactory::allPoolsLengthCall::abi_decode_returns(b).ok())
        .and_then(|v| usize::try_from(v).ok())
        .unwrap_or(0);
    if total_pools == 0 {
        return Ok(Vec::new());
    }

    let cap = total_pools.min(10_000);
    let pool_calls: Vec<IMulticall3::Call3> = (0..cap)
        .map(|i| {
            build_mc3_call(
                factory_addr,
                ICLFactory::allPoolsCall {
                    index: U256::from(i),
                }
                .abi_encode(),
            )
        })
        .collect();

    let pool_res = execute_multicall_with_fallback(
        &len_outcome.winner_client,
        pool_config,
        mc3,
        &pool_calls,
        BlockId::Number(BlockNumberOrTag::Latest),
    )
    .await
    .map_err(RpcPoolError::AllEndpointsFailed)?;

    let pools: Vec<Address> = pool_res
        .into_iter()
        .filter_map(|opt| opt.and_then(|b| ICLFactory::allPoolsCall::abi_decode_returns(&b).ok()))
        .filter(|a| !a.is_zero())
        .collect();

    let gauge_calls: Vec<IMulticall3::Call3> = pools
        .iter()
        .map(|&p| build_mc3_call(p, ICLPool::gaugeCall {}.abi_encode()))
        .collect();

    let gauge_res = execute_multicall_with_fallback(
        &len_outcome.winner_client,
        pool_config,
        mc3,
        &gauge_calls,
        BlockId::Number(BlockNumberOrTag::Latest),
    )
    .await
    .map_err(RpcPoolError::AllEndpointsFailed)?;

    let mut pairs = Vec::new();
    for (p, g_opt) in pools.into_iter().zip(gauge_res.into_iter()) {
        if let Some(g) = g_opt.and_then(|b| ICLPool::gaugeCall::abi_decode_returns(&b).ok()) {
            if !g.is_zero() {
                pairs.push(PoolGaugePair { pool: p, gauge: g });
            }
        }
    }

    {
        let mut guard = cache().lock().unwrap();
        guard.pair_discovery.insert(
            cache_key,
            PairCacheEntry {
                fetched_at: Instant::now(),
                pairs: pairs.clone(),
            },
        );
    }
    Ok(pairs)
}

async fn resolve_metadata_for_pairs(
    preferred: &AlloyRpcClient,
    pool_config: &RpcPoolDto,
    mc3: &str,
    pairs: &[PoolGaugePair],
) -> Result<Vec<GaugeMeta>, String> {
    if pairs.is_empty() {
        return Ok(Vec::new());
    }
    let prefix = pool_config.cache_identity();
    let missing: Vec<PoolGaugePair> = {
        let guard = cache().lock().unwrap();
        pairs
            .iter()
            .filter(|p| !guard.gauge_meta.contains_key(&format!("{}|{:?}", prefix, p.pool)))
            .cloned()
            .collect()
    };

    if !missing.is_empty() {
        let mut meta_calls = Vec::with_capacity(missing.len() * 3);
        for p in &missing {
            meta_calls.push(build_mc3_call(p.pool, ICLPool::token0Call {}.abi_encode()));
            meta_calls.push(build_mc3_call(p.pool, ICLPool::token1Call {}.abi_encode()));
            meta_calls.push(build_mc3_call(p.pool, ICLPool::tickSpacingCall {}.abi_encode()));
        }
        let meta_res = execute_multicall_with_fallback(
            preferred,
            pool_config,
            mc3,
            &meta_calls,
            BlockId::Number(BlockNumberOrTag::Latest),
        )
        .await?;

        let mut raw_entries: Vec<(Address, Address, Address, Address, i32)> = Vec::new();
        let mut unique_tokens: HashSet<Address> = HashSet::new();

        for (i, p) in missing.iter().enumerate() {
            let t0 = meta_res[i * 3]
                .as_ref()
                .and_then(|b| ICLPool::token0Call::abi_decode_returns(b).ok());
            let t1 = meta_res[i * 3 + 1]
                .as_ref()
                .and_then(|b| ICLPool::token1Call::abi_decode_returns(b).ok());
            let ts = meta_res[i * 3 + 2]
                .as_ref()
                .and_then(|b| ICLPool::tickSpacingCall::abi_decode_returns(b).ok())
                .map(|s| s.as_i32())
                .unwrap_or(0);
            if let (Some(t0), Some(t1)) = (t0, t1) {
                unique_tokens.insert(t0);
                unique_tokens.insert(t1);
                raw_entries.push((p.pool, p.gauge, t0, t1, ts));
            }
        }

        let token_list: Vec<Address> = unique_tokens.into_iter().collect();
        let mut tok_calls = Vec::with_capacity(token_list.len() * 2);
        for &t in &token_list {
            tok_calls.push(build_mc3_call(t, IERC20::symbolCall {}.abi_encode()));
            tok_calls.push(build_mc3_call(t, IERC20::decimalsCall {}.abi_encode()));
        }
        let tok_res = execute_multicall_with_fallback(
            preferred,
            pool_config,
            mc3,
            &tok_calls,
            BlockId::Number(BlockNumberOrTag::Latest),
        )
        .await?;

        let mut symbols: HashMap<Address, String> = HashMap::new();
        let mut decimals: HashMap<Address, i32> = HashMap::new();
        for (i, &t) in token_list.iter().enumerate() {
            let sym = tok_res[i * 2]
                .as_ref()
                .map(|b| decode_erc20_symbol(b))
                .unwrap_or_else(|| "?".into());
            let dec = tok_res[i * 2 + 1]
                .as_ref()
                .and_then(|b| IERC20::decimalsCall::abi_decode_returns(b).ok())
                .map(|d| d as i32)
                .unwrap_or(18);
            symbols.insert(t, sym);
            decimals.insert(t, dec);
        }

        let mut guard = cache().lock().unwrap();
        for (pool, gauge, t0, t1, ts) in raw_entries {
            let m = GaugeMeta {
                pool,
                gauge,
                symbol0: symbols.get(&t0).cloned().unwrap_or_else(|| "?".into()),
                symbol1: symbols.get(&t1).cloned().unwrap_or_else(|| "?".into()),
                decimals0: *decimals.get(&t0).unwrap_or(&18),
                decimals1: *decimals.get(&t1).unwrap_or(&18),
                tick_spacing: ts,
            };
            guard.gauge_meta.insert(format!("{}|{:?}", prefix, pool), m);
        }
    }

    let guard = cache().lock().unwrap();
    Ok(pairs
        .iter()
        .filter_map(|p| guard.gauge_meta.get(&format!("{}|{:?}", prefix, p.pool)).cloned())
        .collect())
}

// MARK: - Aero Multi-Chain Aggregated Runtime Fetch (ZERO Factory Scans!)

async fn fetch_aero_snapshot(req: FetchSnapshotRequest) -> Result<SnapshotResponseDto, RpcPoolError> {
    let started = Instant::now();
    if req.aero_sources.is_empty() {
        return Err(RpcPoolError::InvalidInput("未配置任何 Aero 链来源".into()));
    }

    let price_pool = req.aero_price_pool.clone().unwrap_or_else(|| PricePoolDto {
        pool_type: "disabled".into(),
        label: String::new(),
        pool_or_state_view_address: String::new(),
        v4_pool_id: String::new(),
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
    });

    let can_piggyback = price_pool.pool_type != "disabled"
        && !price_pool.use_independent_rpc
        && (!price_pool.is_quoter_mode() || price_pool.quote_input_mode == "fixed_amount");

    let prior_source_map: HashMap<String, SourceFetchResult> = {
        let guard = cache().lock().unwrap();
        guard
            .last_source_results
            .get(&req.monitor_id)
            .cloned()
            .unwrap_or_default()
    };

    enum SingleOutcome {
        Fresh(SourceFetchResult),
        ReusedStale(SourceFetchResult, RpcPoolError),
        Failed(AeroChainSourceDto, RpcPoolError),
    }

    let source_count = req.aero_sources.len();
    let mut set = JoinSet::new();

    for (idx, source) in req.aero_sources.iter().cloned().enumerate() {
        let prior_head = req
            .prior_chain_heads
            .iter()
            .find(|h| h.source_id == source.id)
            .map(|h| (h.block_number, Some(h.chain_id)))
            .or_else(|| {
                if idx == 0 && req.prior_block_number > 0 {
                    Some((req.prior_block_number, req.prior_chain_id))
                } else {
                    None
                }
            });
        let prior_cached = prior_source_map.get(&source.id).cloned();
        let piggyback = if idx == 0 && can_piggyback {
            Some(price_pool.clone())
        } else {
            None
        };
        let monitor_id = req.monitor_id.clone();
        let is_lightweight = req.mode == "lightweight";

        set.spawn(async move {
            let res = fetch_single_aero_source(
                &monitor_id,
                &source,
                is_lightweight,
                prior_head,
                prior_cached.as_ref(),
                piggyback.as_ref(),
            )
            .await;
            let outcome = match res {
                Ok(r) => SingleOutcome::Fresh(r),
                Err(e @ RpcPoolError::StaleBlock { .. }) => {
                    if source_count > 1 {
                        if let Some(cached) = prior_cached {
                            SingleOutcome::ReusedStale(cached, e)
                        } else {
                            SingleOutcome::Failed(source, e)
                        }
                    } else {
                        SingleOutcome::Failed(source, e)
                    }
                }
                Err(e) => SingleOutcome::Failed(source, e),
            };
            (idx, outcome)
        });
    }

    let mut outcomes_by_idx: HashMap<usize, SingleOutcome> = HashMap::new();
    while let Some(joined) = set.join_next().await {
        if let Ok((idx, outcome)) = joined {
            outcomes_by_idx.insert(idx, outcome);
        }
    }

    let mut ordered: Vec<SourceFetchResult> = Vec::new();
    let mut fresh_count = 0usize;
    let mut stale_errors: Vec<RpcPoolError> = Vec::new();
    let mut hard_errors: Vec<RpcPoolError> = Vec::new();
    let mut partial_warnings: Vec<String> = Vec::new();
    let mut guidance_notes: Vec<String> = Vec::new();
    let mut auto_pinned_map: HashMap<String, Vec<PinnedPositionDto>> = HashMap::new();

    for idx in 0..source_count {
        let Some(outcome) = outcomes_by_idx.remove(&idx) else {
            continue;
        };
        match outcome {
            SingleOutcome::Fresh(r) => {
                fresh_count += 1;
                if let Some(pins) = r.auto_pinned_positions.clone() {
                    auto_pinned_map.insert(r.source.id.clone(), pins);
                }
                if let Some(g) = r.guidance_note.clone() {
                    guidance_notes.push(g);
                }
                {
                    let mut guard = cache().lock().unwrap();
                    guard
                        .last_source_results
                        .entry(req.monitor_id.clone())
                        .or_default()
                        .insert(r.source.id.clone(), r.clone());
                }
                ordered.push(r);
            }
            SingleOutcome::ReusedStale(cached, err) => {
                if let Some(g) = cached.guidance_note.clone() {
                    guidance_notes.push(g);
                }
                stale_errors.push(err);
                ordered.push(cached);
            }
            SingleOutcome::Failed(src, err) => {
                if matches!(err, RpcPoolError::StaleBlock { .. }) {
                    stale_errors.push(err);
                } else {
                    partial_warnings.push(format!("{} 同步失败：{}", src.display_badge(), err));
                    hard_errors.push(err);
                    if let Some(cached) = prior_source_map.get(&src.id) {
                        ordered.push(cached.clone());
                    }
                }
            }
        }
    }

    if fresh_count == 0 {
        if let Some(err) = hard_errors.into_iter().next() {
            return Err(err);
        }
        if let Some(err) = stale_errors.into_iter().next() {
            return Err(err);
        }
        return Err(RpcPoolError::AllEndpointsFailed("未能获取到有效链上数据".into()));
    }

    let mut total_earned = 0.0;
    let mut total_deferred = 0.0;
    let mut total_liq_usd = 0.0;
    let mut has_liq_usd = false;
    let mut any_out_of_range = false;
    let mut all_positions: Vec<AeroPositionDetailDto> = Vec::new();
    let mut chain_heads: Vec<ChainSourceHeadDto> = Vec::new();
    let mut total_daily_aero = 0.0;
    let mut has_daily_aero = false;
    let mut inline_price: Option<f64> = None;

    for r in &ordered {
        total_earned += r.earned;
        total_deferred += r.deferred;
        if r.has_liquidity_usd {
            total_liq_usd += r.liquidity_usd;
            has_liq_usd = true;
        }
        if r.any_out_of_range {
            any_out_of_range = true;
        }
        all_positions.extend(r.positions.clone());
        chain_heads.push(r.chain_head.clone());
        if let Some(d) = r.daily_aero_rate {
            if d > 0.0 {
                total_daily_aero += d;
                has_daily_aero = true;
            }
        }
        if inline_price.is_none() {
            inline_price = r.inline_price_usd;
        }
    }

    let grand_total = total_earned + total_deferred;
    let symbol = if req.reward_symbol.trim().is_empty() {
        "AERO".to_string()
    } else {
        req.reward_symbol.trim().to_string()
    };

    let aero_price_usd: Option<f64> = if price_pool.pool_type == "disabled" {
        None
    } else if can_piggyback && inline_price.is_some() {
        if let Some(p) = inline_price {
            cache()
                .lock()
                .unwrap()
                .last_known_price_usd
                .insert(req.monitor_id.clone(), p);
        }
        inline_price
    } else {
        let fetched = fetch_standalone_price_usd(
            &price_pool,
            &req.rpc_pool,
            effective_mc3(&req.multicall3_address),
            Some(grand_total),
        )
        .await;
        if let Some(p) = fetched {
            cache()
                .lock()
                .unwrap()
                .last_known_price_usd
                .insert(req.monitor_id.clone(), p);
            Some(p)
        } else {
            cache()
                .lock()
                .unwrap()
                .last_known_price_usd
                .get(&req.monitor_id)
                .copied()
        }
    };

    let total_usd = aero_price_usd.map(|p| grand_total * p);
    let daily_val = has_daily_aero.then_some(total_daily_aero);

    let mut daily_rate_text: Option<String> = None;
    let mut est_apr: Option<f64> = None;
    if let Some(d) = daily_val {
        if let Some(p) = aero_price_usd {
            let usd_day = d * p;
            daily_rate_text = Some(format!(
                "+{} {}/天 · ~{}/天",
                format_token(d, 2),
                symbol,
                format_usd(usd_day)
            ));
            if has_liq_usd && total_liq_usd > 10.0 {
                est_apr = Some((usd_day * 365.0 / total_liq_usd) * 100.0);
            }
        } else {
            daily_rate_text = Some(format!("+{} {}/天", format_token(d, 2), symbol));
        }
    }

    let price_label = price_pool.display_label_with_quote_hint(Some(grand_total), &symbol);
    let price_summary = if price_pool.pool_type == "disabled" {
        None
    } else {
        Some(format!("{} ({})", price_label, price_pool.short_identifier()))
    };

    let mut metrics = Vec::new();
    let pos_sec = if chain_heads.len() > 1 {
        format!("{} 个已锁定仓位 · {} 条链", all_positions.len(), chain_heads.len())
    } else {
        format!("{} 个已锁定仓位", all_positions.len())
    };
    if has_liq_usd {
        metrics.push(KeyMetricDto {
            label: "质押流动性".into(),
            value: format_usd(total_liq_usd),
            secondary: Some(pos_sec),
        });
    } else {
        metrics.push(KeyMetricDto {
            label: "已锁定仓位".into(),
            value: all_positions.len().to_string(),
            secondary: (chain_heads.len() > 1).then(|| format!("{} 条链", chain_heads.len())),
        });
    }
    if let Some(p) = aero_price_usd {
        metrics.push(KeyMetricDto {
            label: format!("{} 链上价", symbol),
            value: format!("{} ({})", format_usd(p), price_pool.quote_symbol),
            secondary: Some(price_label),
        });
    }
    if total_deferred > 0.0 {
        metrics.push(KeyMetricDto {
            label: "延迟发放".into(),
            value: format!("{} {}", format_token(total_deferred, 4), symbol),
            secondary: Some("deferred".into()),
        });
    }
    if let Some(apr) = est_apr {
        metrics.push(KeyMetricDto {
            label: "实时估算 APR".into(),
            value: format!("{:.1}%", apr),
            secondary: Some("近 10 分钟链上产出".into()),
        });
    }

    let primary = &ordered[0];
    let mut notes = Vec::new();
    if !partial_warnings.is_empty() {
        notes.push(format!("⚠ {}", partial_warnings.join("；")));
    }
    if !guidance_notes.is_empty() {
        notes.push(guidance_notes.join("；"));
    } else if all_positions.is_empty() {
        notes.push("尚未锁定任何质押仓位，请前往「配置 → 仓位与链」点击「扫描链上仓位」并勾选。".into());
    }
    let final_note = if notes.is_empty() {
        None
    } else {
        Some(notes.join("\n"))
    };

    Ok(SnapshotResponseDto {
        monitor_id: req.monitor_id,
        fetched_at_unix: now_unix_secs(),
        block_number: primary.chain_head.block_number,
        block_timestamp: primary.chain_head.block_timestamp,
        chain_id: primary.chain_head.chain_id,
        used_multicall3: primary.chain_head.used_multicall3,
        used_rpc_url: primary.used_rpc_url.clone(),
        used_rpc_label: primary.chain_head.used_rpc_label.clone(),
        latency_ms: started.elapsed().as_millis() as i64,
        raw_primary_amount: Some(grand_total),
        raw_primary_symbol: Some(symbol.clone()),
        raw_usd_value: total_usd,
        raw_daily_amount: daily_val,
        status_bar_badge_warning: any_out_of_range,
        has_partial_sync_warning: !partial_warnings.is_empty(),
        hero_title: format!("待领 {} 奖励", symbol),
        hero_primary_value: format!("{} {}", format_token(grand_total, 4), symbol),
        hero_secondary_value: total_usd.map(|u| format!("≈ {}", format_usd(u))),
        daily_rate_text,
        estimated_apr_percent: est_apr,
        price_source_summary: price_summary,
        metrics,
        aero_positions: all_positions,
        chain_heads,
        auto_pinned_by_source_id: auto_pinned_map,
        note: final_note,
    })
}

async fn fetch_single_aero_source(
    monitor_id: &str,
    source: &AeroChainSourceDto,
    is_lightweight: bool,
    prior_head: Option<(u64, Option<u64>)>,
    prior_cached: Option<&SourceFetchResult>,
    piggyback_price: Option<&PricePoolDto>,
) -> Result<SourceFetchResult, RpcPoolError> {
    let account = parse_address(&source.account_address).map_err(RpcPoolError::InvalidInput)?;
    let (min_block, expected_chain) = prior_head.unwrap_or((0, None));

    let (pinned, auto_pinned): (Vec<PinnedPositionDto>, Option<Vec<PinnedPositionDto>>) =
        if !source.pinned_positions.is_empty() {
            (source.pinned_positions.clone(), None)
        } else if !source.has_completed_position_scan {
            // One-time legacy v0.1.x auto-discovery & pin migration
            let disc = discover_staked_positions(source).await?;
            let selected_set: HashSet<String> = source
                .selected_token_ids
                .iter()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            let pins: Vec<PinnedPositionDto> = disc
                .positions
                .into_iter()
                .filter(|p| selected_set.is_empty() || selected_set.contains(&p.token_id))
                .map(|p| PinnedPositionDto {
                    token_id: p.token_id,
                    pool_address: p.pool_address,
                    gauge_address: p.gauge_address,
                    token0_symbol: p.token0_symbol,
                    token1_symbol: p.token1_symbol,
                    decimals0: p.decimals0,
                    decimals1: p.decimals1,
                    tick_spacing: p.tick_spacing,
                    uses_array_earned: p.uses_array_earned,
                })
                .collect();
            (pins.clone(), Some(pins))
        } else {
            return fetch_unpinned_head_only(
                monitor_id,
                source,
                account,
                piggyback_price,
                min_block,
                expected_chain,
                None,
                format!(
                    "「{}」尚未扫描锁定仓位，请前往「配置 → 仓位与链」点击「扫描链上仓位」并勾选。",
                    source.display_badge()
                ),
            )
            .await;
        };

    if pinned.is_empty() {
        return fetch_unpinned_head_only(
            monitor_id,
            source,
            account,
            piggyback_price,
            min_block,
            expected_chain,
            auto_pinned,
            format!(
                "「{}」未发现已质押 NFT 仓位，可在「配置 → 仓位与链」中随时重新扫描。",
                source.display_badge()
            ),
        )
        .await;
    }

    let mut pin_ids: Vec<String> = pinned.iter().map(|p| p.id()).collect();
    pin_ids.sort();
    let source_key = format!(
        "{}|{}|{}|{:?}|{}",
        monitor_id,
        source.id,
        source.rpc_pool.cache_identity(),
        account,
        pin_ids.join(",")
    );

    if is_lightweight && auto_pinned.is_none() {
        if let Some(prior) = prior_cached {
            if prior.source_key == source_key {
                return fetch_pinned_lightweight(
                    source_key,
                    source,
                    account,
                    &pinned,
                    prior,
                    piggyback_price,
                    min_block,
                    expected_chain,
                )
                .await;
            }
        }
    }

    fetch_pinned_full(
        source_key,
        source,
        account,
        &pinned,
        piggyback_price,
        min_block,
        expected_chain,
        auto_pinned,
    )
    .await
}

async fn fetch_unpinned_head_only(
    monitor_id: &str,
    source: &AeroChainSourceDto,
    account: Address,
    piggyback_price: Option<&PricePoolDto>,
    min_block: u64,
    expected_chain: Option<u64>,
    auto_pinned: Option<Vec<PinnedPositionDto>>,
    guidance: String,
) -> Result<SourceFetchResult, RpcPoolError> {
    let mc3 = effective_mc3(&source.multicall3_address);
    let mut calls = Vec::new();
    if let Some(p_pool) = piggyback_price {
        if let Some(c) = build_price_pool_call(p_pool, None) {
            calls.push(c);
        }
    }
    let outcome = execute_multicall_with_head(
        &source.rpc_pool,
        mc3,
        &calls,
        BlockId::Number(BlockNumberOrTag::Latest),
        min_block,
        expected_chain,
    )
    .await?;
    let inline_price = piggyback_price
        .and_then(|pp| decode_price_pool_usd(outcome.results.first().and_then(|o| o.as_ref()), pp, None));

    let chain_head = ChainSourceHeadDto {
        source_id: source.id.clone(),
        label: source.display_badge(),
        chain_id: outcome.head.chain_id,
        block_number: outcome.head.block_number,
        block_timestamp: outcome.head.block_timestamp,
        used_multicall3: outcome.head.used_multicall3,
        used_rpc_url: outcome.winner.url.clone(),
        used_rpc_label: outcome.winner.display_label(),
        latency_ms: outcome.latency_ms,
    };

    Ok(SourceFetchResult {
        source_key: format!("{}|{}|{:?}|empty", monitor_id, source.id, account),
        source: source.clone(),
        chain_head,
        used_rpc_url: outcome.winner.url,
        earned: 0.0,
        deferred: 0.0,
        liquidity_usd: 0.0,
        has_liquidity_usd: false,
        any_out_of_range: false,
        positions: Vec::new(),
        daily_aero_rate: None,
        inline_price_usd: inline_price,
        auto_pinned_positions: auto_pinned,
        guidance_note: Some(guidance),
    })
}

async fn fetch_pinned_lightweight(
    source_key: String,
    source: &AeroChainSourceDto,
    account: Address,
    pinned: &[PinnedPositionDto],
    prior: &SourceFetchResult,
    piggyback_price: Option<&PricePoolDto>,
    min_block: u64,
    expected_chain: Option<u64>,
) -> Result<SourceFetchResult, RpcPoolError> {
    let mc3 = effective_mc3(&source.multicall3_address);
    let mut calls = Vec::new();
    let mut unique_gauges: Vec<Address> = Vec::new();
    let mut seen_gauges: HashSet<Address> = HashSet::new();

    for p in pinned {
        let g = parse_address(&p.gauge_address).map_err(RpcPoolError::InvalidInput)?;
        let tid = parse_u256_decimal(&p.token_id).map_err(RpcPoolError::InvalidInput)?;
        if seen_gauges.insert(g) {
            unique_gauges.push(g);
        }
        if p.uses_array_earned {
            calls.push(build_mc3_call(
                g,
                ICLGaugeEarnedArray::earnedCall {
                    account,
                    tokenIds: vec![tid],
                }
                .abi_encode(),
            ));
        } else {
            calls.push(build_mc3_call(
                g,
                ICLGaugeEarnedSingle::earnedCall {
                    account,
                    tokenId: tid,
                }
                .abi_encode(),
            ));
        }
    }

    let deferred_start = calls.len();
    for &g in &unique_gauges {
        calls.push(build_mc3_call(
            g,
            ICLGaugeBase::deferredEmissionsCall { account }.abi_encode(),
        ));
    }

    let price_idx = if let Some(pp) = piggyback_price {
        if let Some(c) = build_price_pool_call(pp, None) {
            let idx = calls.len();
            calls.push(c);
            Some(idx)
        } else {
            None
        }
    } else {
        None
    };

    let outcome = execute_multicall_with_head(
        &source.rpc_pool,
        mc3,
        &calls,
        BlockId::Number(BlockNumberOrTag::Latest),
        min_block,
        expected_chain,
    )
    .await?;

    let mut total_earned = 0.0;
    let mut per_token: HashMap<String, f64> = HashMap::new();
    for (i, p) in pinned.iter().enumerate() {
        let v = outcome.results[i]
            .as_ref()
            .and_then(|b| decode_u256_word(b))
            .map(|u| u256_to_f64_scaled(u, 18))
            .unwrap_or(0.0);
        total_earned += v;
        per_token.insert(p.id(), v);
    }

    let mut total_deferred = 0.0;
    for i in 0..unique_gauges.len() {
        let defe = outcome.results[deferred_start + i]
            .as_ref()
            .and_then(|b| decode_u256_word(b))
            .map(|u| u256_to_f64_scaled(u, 18))
            .unwrap_or(0.0);
        total_deferred += defe;
    }

    let inline_price = price_idx.and_then(|idx| {
        piggyback_price
            .and_then(|pp| decode_price_pool_usd(outcome.results[idx].as_ref(), pp, None))
    });

    let updated_positions: Vec<AeroPositionDetailDto> = prior
        .positions
        .iter()
        .cloned()
        .map(|mut pos| {
            let key = format!("{}-{}", pos.gauge_address.to_lowercase(), pos.token_id);
            if let Some(&fresh) = per_token.get(&key) {
                pos.earned_reward = fresh;
                if prior.positions.len() == 1 {
                    pos.deferred_reward = total_deferred;
                }
            }
            pos
        })
        .collect();

    let chain_head = ChainSourceHeadDto {
        source_id: source.id.clone(),
        label: source.display_badge(),
        chain_id: outcome.head.chain_id,
        block_number: outcome.head.block_number,
        block_timestamp: outcome.head.block_timestamp,
        used_multicall3: outcome.head.used_multicall3,
        used_rpc_url: outcome.winner.url.clone(),
        used_rpc_label: outcome.winner.display_label(),
        latency_ms: outcome.latency_ms,
    };

    Ok(SourceFetchResult {
        source_key,
        source: source.clone(),
        chain_head,
        used_rpc_url: outcome.winner.url,
        earned: total_earned,
        deferred: total_deferred,
        liquidity_usd: prior.liquidity_usd,
        has_liquidity_usd: prior.has_liquidity_usd,
        any_out_of_range: prior.any_out_of_range,
        positions: updated_positions,
        daily_aero_rate: prior.daily_aero_rate,
        inline_price_usd: inline_price,
        auto_pinned_positions: None,
        guidance_note: None,
    })
}

async fn fetch_pinned_full(
    source_key: String,
    source: &AeroChainSourceDto,
    account: Address,
    pinned: &[PinnedPositionDto],
    piggyback_price: Option<&PricePoolDto>,
    min_block: u64,
    expected_chain: Option<u64>,
    auto_pinned: Option<Vec<PinnedPositionDto>>,
) -> Result<SourceFetchResult, RpcPoolError> {
    let started = Instant::now();
    let pm = parse_address(&source.position_manager_address).map_err(RpcPoolError::InvalidInput)?;
    let mc3 = effective_mc3(&source.multicall3_address);

    let mut unique_pools: Vec<Address> = Vec::new();
    let mut seen_pools: HashSet<Address> = HashSet::new();
    let mut unique_gauges: Vec<Address> = Vec::new();
    let mut seen_gauges: HashSet<Address> = HashSet::new();
    let mut parsed_pins: Vec<(Address, Address, U256, &PinnedPositionDto)> = Vec::new();

    for p in pinned {
        let pool_addr = parse_address(&p.pool_address).map_err(RpcPoolError::InvalidInput)?;
        let gauge_addr = parse_address(&p.gauge_address).map_err(RpcPoolError::InvalidInput)?;
        let tid = parse_u256_decimal(&p.token_id).map_err(RpcPoolError::InvalidInput)?;
        if seen_pools.insert(pool_addr) {
            unique_pools.push(pool_addr);
        }
        if seen_gauges.insert(gauge_addr) {
            unique_gauges.push(gauge_addr);
        }
        parsed_pins.push((pool_addr, gauge_addr, tid, p));
    }

    let mut calls = Vec::new();
    for &pool_addr in &unique_pools {
        calls.push(build_mc3_call(pool_addr, ICLPool::slot0Call {}.abi_encode()));
    }
    let pos_start = calls.len();
    for &(_, gauge_addr, tid, pin) in &parsed_pins {
        calls.push(build_mc3_call(
            pm,
            INonfungiblePositionManager::positionsCall { tokenId: tid }.abi_encode(),
        ));
        if pin.uses_array_earned {
            calls.push(build_mc3_call(
                gauge_addr,
                ICLGaugeEarnedArray::earnedCall {
                    account,
                    tokenIds: vec![tid],
                }
                .abi_encode(),
            ));
        } else {
            calls.push(build_mc3_call(
                gauge_addr,
                ICLGaugeEarnedSingle::earnedCall {
                    account,
                    tokenId: tid,
                }
                .abi_encode(),
            ));
        }
    }
    let deferred_start = calls.len();
    for &g_addr in &unique_gauges {
        calls.push(build_mc3_call(
            g_addr,
            ICLGaugeBase::deferredEmissionsCall { account }.abi_encode(),
        ));
    }
    let price_idx = if let Some(pp) = piggyback_price {
        if let Some(c) = build_price_pool_call(pp, None) {
            let idx = calls.len();
            calls.push(c);
            Some(idx)
        } else {
            None
        }
    } else {
        None
    };

    let outcome = execute_multicall_with_head(
        &source.rpc_pool,
        mc3,
        &calls,
        BlockId::Number(BlockNumberOrTag::Latest),
        min_block,
        expected_chain,
    )
    .await?;

    let head = &outcome.head;
    let res = &outcome.results;

    let mut slot0_by_pool: HashMap<Address, (f64, i32)> = HashMap::new();
    for (i, &pool_addr) in unique_pools.iter().enumerate() {
        let pair = res[i]
            .as_ref()
            .and_then(|b| decode_slot0_head(b))
            .unwrap_or((0.0, 0));
        slot0_by_pool.insert(pool_addr, pair);
    }

    let mut gauge_deferred: HashMap<Address, f64> = HashMap::new();
    let mut total_deferred = 0.0;
    for (i, &g_addr) in unique_gauges.iter().enumerate() {
        let defe = res[deferred_start + i]
            .as_ref()
            .and_then(|b| decode_u256_word(b))
            .map(|u| u256_to_f64_scaled(u, 18))
            .unwrap_or(0.0);
        gauge_deferred.insert(g_addr, defe);
        total_deferred += defe;
    }

    let inline_price = price_idx.and_then(|idx| {
        piggyback_price.and_then(|pp| decode_price_pool_usd(res[idx].as_ref(), pp, None))
    });

    let mut positions = Vec::with_capacity(parsed_pins.len());
    let mut total_earned = 0.0;
    let mut total_liq_usd = 0.0;
    let mut has_liq_usd = false;
    let mut any_out_of_range = false;

    for (i, &(pool_addr, gauge_addr, _, pin)) in parsed_pins.iter().enumerate() {
        let (tl, tu, liq) = res[pos_start + i * 2]
            .as_ref()
            .and_then(|b| decode_position_ticks_and_liquidity(b))
            .unwrap_or((0, 0, 0.0));
        let (sqrt_p, cur_tick) = *slot0_by_pool.get(&pool_addr).unwrap_or(&(0.0, 0));

        let geom = compute_position_geometry(
            tl,
            tu,
            liq,
            sqrt_p,
            cur_tick,
            &pin.token0_symbol,
            &pin.token1_symbol,
            pin.decimals0,
            pin.decimals1,
        );
        if geom.has_liquidity && !geom.in_range {
            any_out_of_range = true;
        }
        if let Some(l) = geom.liquidity_usd {
            total_liq_usd += l;
            has_liq_usd = true;
        }

        let pos_earned = res[pos_start + i * 2 + 1]
            .as_ref()
            .and_then(|b| decode_u256_word(b))
            .map(|u| u256_to_f64_scaled(u, 18))
            .unwrap_or(0.0);
        total_earned += pos_earned;

        let same_gauge_count = parsed_pins.iter().filter(|x| x.1 == gauge_addr).count();
        positions.push(AeroPositionDetailDto {
            chain_id: head.chain_id,
            chain_label: source.display_badge(),
            token_id: pin.token_id.clone(),
            pool_address: pin.pool_address.clone(),
            gauge_address: pin.gauge_address.clone(),
            token0_symbol: pin.token0_symbol.clone(),
            token1_symbol: pin.token1_symbol.clone(),
            tick_spacing: pin.tick_spacing,
            tick_lower: geom.tick_lower,
            tick_upper: geom.tick_upper,
            current_tick: cur_tick,
            in_range: geom.in_range,
            amount0: geom.amount0,
            amount1: geom.amount1,
            liquidity_usd: geom.liquidity_usd,
            price_unit_label: geom.price_unit_label,
            current_price: geom.current_price,
            range_min_price: geom.range_min_price,
            range_max_price: geom.range_max_price,
            earned_reward: pos_earned,
            deferred_reward: if same_gauge_count == 1 {
                *gauge_deferred.get(&gauge_addr).unwrap_or(&0.0)
            } else {
                0.0
            },
        });
    }

    // 10-min on-chain lookback directly on the pinned tokenIDs
    let lookback_blocks: u64 = if head.chain_id == 8453 { 300 } else { 50 };
    let mut daily_aero_rate: Option<f64> = None;
    if head.block_number > lookback_blocks {
        let past_block = BlockId::Number(BlockNumberOrTag::Number(head.block_number - lookback_blocks));
        let mut hist_calls = Vec::with_capacity(parsed_pins.len());
        for &(_, gauge_addr, tid, pin) in &parsed_pins {
            if pin.uses_array_earned {
                hist_calls.push(build_mc3_call(
                    gauge_addr,
                    ICLGaugeEarnedArray::earnedCall {
                        account,
                        tokenIds: vec![tid],
                    }
                    .abi_encode(),
                ));
            } else {
                hist_calls.push(build_mc3_call(
                    gauge_addr,
                    ICLGaugeEarnedSingle::earnedCall {
                        account,
                        tokenId: tid,
                    }
                    .abi_encode(),
                ));
            }
        }
        if let Ok((past_head, hist_res)) = outcome
            .winner_client
            .multicall3_with_head(&hist_calls, past_block)
            .await
        {
            let dt = head.block_timestamp - past_head.block_timestamp;
            if dt >= 30.0 && hist_res.iter().all(|r| r.is_some()) {
                let sum_past: f64 = hist_res
                    .iter()
                    .filter_map(|o| o.as_ref().and_then(|b| decode_u256_word(b)))
                    .map(|u| u256_to_f64_scaled(u, 18))
                    .sum();
                let delta = total_earned - sum_past;
                if delta > 0.0 {
                    daily_aero_rate = Some(delta * (86400.0 / dt));
                }
            }
        }
    }

    let latency_ms = started.elapsed().as_millis() as i64;
    let chain_head = ChainSourceHeadDto {
        source_id: source.id.clone(),
        label: source.display_badge(),
        chain_id: head.chain_id,
        block_number: head.block_number,
        block_timestamp: head.block_timestamp,
        used_multicall3: head.used_multicall3,
        used_rpc_url: outcome.winner.url.clone(),
        used_rpc_label: outcome.winner.display_label(),
        latency_ms,
    };

    Ok(SourceFetchResult {
        source_key,
        source: source.clone(),
        chain_head,
        used_rpc_url: outcome.winner.url,
        earned: total_earned,
        deferred: total_deferred,
        liquidity_usd: total_liq_usd,
        has_liquidity_usd: has_liq_usd,
        any_out_of_range,
        positions,
        daily_aero_rate,
        inline_price_usd: inline_price,
        auto_pinned_positions: auto_pinned,
        guidance_note: None,
    })
}

// MARK: - TokenBalance Provider (Native ETH / ERC-20 + On-Chain Price)

async fn fetch_token_balance_snapshot(
    req: FetchSnapshotRequest,
) -> Result<SnapshotResponseDto, RpcPoolError> {
    let opts = req
        .token_balance_options
        .ok_or_else(|| RpcPoolError::InvalidInput("缺少余额模板参数".into()))?;
    let account = parse_address(&req.account_address).map_err(RpcPoolError::InvalidInput)?;
    let mc3_str = effective_mc3(&req.multicall3_address);
    let mc3_addr = parse_address(mc3_str).map_err(RpcPoolError::InvalidInput)?;

    let token_raw = opts.token_contract_address.trim();
    let is_native = token_raw.is_empty();
    let mut calls = Vec::new();
    if is_native {
        calls.push(build_mc3_call(
            mc3_addr,
            IMulticall3::getEthBalanceCall { addr: account }.abi_encode(),
        ));
    } else {
        let token_addr = parse_address(token_raw).map_err(RpcPoolError::InvalidInput)?;
        calls.push(build_mc3_call(
            token_addr,
            IERC20::balanceOfCall { account }.abi_encode(),
        ));
        calls.push(build_mc3_call(token_addr, IERC20::decimalsCall {}.abi_encode()));
        calls.push(build_mc3_call(token_addr, IERC20::symbolCall {}.abi_encode()));
    }

    let can_piggyback = opts.price_pool.pool_type != "disabled"
        && !opts.price_pool.use_independent_rpc
        && (!opts.price_pool.is_quoter_mode() || opts.price_pool.quote_input_mode == "fixed_amount");

    let price_idx = if can_piggyback {
        if let Some(c) = build_price_pool_call(&opts.price_pool, None) {
            let idx = calls.len();
            calls.push(c);
            Some(idx)
        } else {
            None
        }
    } else {
        None
    };

    let outcome = execute_multicall_with_head(
        &req.rpc_pool,
        mc3_str,
        &calls,
        BlockId::Number(BlockNumberOrTag::Latest),
        req.prior_block_number,
        req.prior_chain_id,
    )
    .await?;

    let head = &outcome.head;
    let (amount, symbol) = if is_native {
        let raw_bal = if let Some(b) = outcome.results[0].as_ref().and_then(|x| decode_u256_word(x)) {
            b
        } else {
            outcome
                .winner_client
                .get_balance(account, BlockId::Number(BlockNumberOrTag::Latest))
                .await
                .map_err(RpcPoolError::AllEndpointsFailed)?
        };
        let sym = if opts.custom_symbol.trim().is_empty() {
            native_symbol(head.chain_id).to_string()
        } else {
            opts.custom_symbol.trim().to_string()
        };
        (u256_to_f64_scaled(raw_bal, 18), sym)
    } else {
        let raw_bal = outcome.results[0]
            .as_ref()
            .and_then(|b| decode_u256_word(b))
            .ok_or_else(|| RpcPoolError::AllEndpointsFailed("balanceOf 调用失败".into()))?;
        let dec = outcome.results[1]
            .as_ref()
            .and_then(|b| IERC20::decimalsCall::abi_decode_returns(b).ok())
            .map(|d| d as i32)
            .unwrap_or(18);
        let fetched_sym = outcome.results[2]
            .as_ref()
            .map(|b| decode_erc20_symbol(b))
            .unwrap_or_else(|| "TOKEN".into());
        let sym = if opts.custom_symbol.trim().is_empty() {
            fetched_sym
        } else {
            opts.custom_symbol.trim().to_string()
        };
        (u256_to_f64_scaled(raw_bal, dec), sym)
    };

    let usd_price = if let Some(idx) = price_idx {
        decode_price_pool_usd(outcome.results[idx].as_ref(), &opts.price_pool, Some(amount))
    } else if opts.price_pool.pool_type != "disabled" {
        fetch_standalone_price_usd(&opts.price_pool, &req.rpc_pool, mc3_str, Some(amount)).await
    } else {
        None
    };
    let total_usd = usd_price.map(|p| amount * p);

    let price_label = opts.price_pool.display_label_with_quote_hint(Some(amount), &symbol);
    let mut metrics = vec![
        KeyMetricDto {
            label: "链 ID".into(),
            value: head.chain_id.to_string(),
            secondary: None,
        },
        KeyMetricDto {
            label: "查询地址".into(),
            value: short_address(&format!("{:?}", account)),
            secondary: None,
        },
    ];
    if let Some(p) = usd_price {
        metrics.push(KeyMetricDto {
            label: format!("{} 链上价", symbol),
            value: format!("{} ({})", format_usd(p), opts.price_pool.quote_symbol),
            secondary: Some(price_label.clone()),
        });
    }
    let price_summary = if opts.price_pool.pool_type == "disabled" {
        None
    } else {
        Some(format!("{} ({})", price_label, opts.price_pool.short_identifier()))
    };

    let winner_label = outcome.winner.display_label();
    Ok(SnapshotResponseDto {
        monitor_id: req.monitor_id,
        fetched_at_unix: now_unix_secs(),
        block_number: head.block_number,
        block_timestamp: head.block_timestamp,
        chain_id: head.chain_id,
        used_multicall3: head.used_multicall3,
        used_rpc_url: outcome.winner.url,
        used_rpc_label: winner_label,
        latency_ms: outcome.latency_ms,
        raw_primary_amount: Some(amount),
        raw_primary_symbol: Some(symbol.clone()),
        raw_usd_value: total_usd,
        raw_daily_amount: None,
        status_bar_badge_warning: false,
        has_partial_sync_warning: false,
        hero_title: format!("{} 余额", symbol),
        hero_primary_value: format!("{} {}", format_token(amount, 4), symbol),
        hero_secondary_value: total_usd.map(|u| format!("≈ {}", format_usd(u))),
        daily_rate_text: None,
        estimated_apr_percent: None,
        price_source_summary: price_summary,
        metrics,
        aero_positions: Vec::new(),
        chain_heads: Vec::new(),
        auto_pinned_by_source_id: HashMap::new(),
        note: None,
    })
}

fn native_symbol(chain_id: u64) -> &'static str {
    match chain_id {
        56 => "BNB",
        137 => "POL",
        43114 => "AVAX",
        _ => "ETH",
    }
}

// MARK: - Custom Read-Only eth_call Provider

async fn fetch_custom_call_snapshot(
    req: FetchSnapshotRequest,
) -> Result<SnapshotResponseDto, RpcPoolError> {
    let opts = req
        .custom_call_options
        .ok_or_else(|| RpcPoolError::InvalidInput("缺少自定义合约调用参数".into()))?;
    let contract = parse_address(&opts.contract_address).map_err(RpcPoolError::InvalidInput)?;
    let selector =
        selector_from_signature_or_hex(&opts.function_signature).map_err(RpcPoolError::InvalidInput)?;

    let mut calldata = selector.to_vec();
    if opts.pass_account_as_first_arg {
        let account = parse_address(&req.account_address).map_err(RpcPoolError::InvalidInput)?;
        calldata.extend_from_slice(&account.abi_encode());
    }

    let mc3_str = effective_mc3(&req.multicall3_address);
    let outcome = execute_multicall_with_head(
        &req.rpc_pool,
        mc3_str,
        &[build_mc3_call(contract, calldata)],
        BlockId::Number(BlockNumberOrTag::Latest),
        req.prior_block_number,
        req.prior_chain_id,
    )
    .await?;

    let raw_val = outcome.results[0]
        .as_ref()
        .and_then(|b| decode_u256_word(b))
        .ok_or_else(|| RpcPoolError::AllEndpointsFailed("合约调用回退或返回空数据".into()))?;

    let dec = opts.decimals.clamp(0, 36);
    let scaled = u256_to_f64_scaled(raw_val, dec);
    let unit = opts.unit_label.trim();
    let suffix = if unit.is_empty() {
        String::new()
    } else {
        format!(" {}", unit)
    };
    let sel_hex: String = selector.iter().map(|b| format!("{:02x}", b)).collect();

    let winner_label = outcome.winner.display_label();
    Ok(SnapshotResponseDto {
        monitor_id: req.monitor_id,
        fetched_at_unix: now_unix_secs(),
        block_number: outcome.head.block_number,
        block_timestamp: outcome.head.block_timestamp,
        chain_id: outcome.head.chain_id,
        used_multicall3: outcome.head.used_multicall3,
        used_rpc_url: outcome.winner.url,
        used_rpc_label: winner_label,
        latency_ms: outcome.latency_ms,
        raw_primary_amount: Some(scaled),
        raw_primary_symbol: (!unit.is_empty()).then(|| unit.to_string()),
        raw_usd_value: None,
        raw_daily_amount: None,
        status_bar_badge_warning: false,
        has_partial_sync_warning: false,
        hero_title: opts.function_signature,
        hero_primary_value: format!("{}{}", format_token(scaled, 4), suffix),
        hero_secondary_value: Some(format!("Selector 0x{}", sel_hex)),
        daily_rate_text: None,
        estimated_apr_percent: None,
        price_source_summary: None,
        metrics: vec![
            KeyMetricDto {
                label: "目标合约".into(),
                value: short_address(&format!("{:?}", contract)),
                secondary: None,
            },
            KeyMetricDto {
                label: "精度".into(),
                value: format!("{} decimals", dec),
                secondary: None,
            },
        ],
        aero_positions: Vec::new(),
        chain_heads: Vec::new(),
        auto_pinned_by_source_id: HashMap::new(),
        note: None,
    })
}
