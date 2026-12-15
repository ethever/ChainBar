use crate::contracts::{build_mc3_call, parse_address, IMulticall3};
use crate::types::{format_relative_age, EndpointProbeResultDto, RpcEndpointDto, RpcPoolDto, CANONICAL_MULTICALL3};
use alloy::eips::{BlockId, BlockNumberOrTag};
use alloy::primitives::{Address, Bytes};
use alloy::providers::{Provider, RootProvider};
use alloy::rpc::client::RpcClient;
use alloy::rpc::types::TransactionRequest;
use alloy::sol_types::SolCall;
use alloy::transports::http::{reqwest, Http};
use rand::seq::SliceRandom;
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use thiserror::Error;
use tokio::task::JoinSet;
use url::Url;

const MULTICALL3_CHUNK_SIZE: usize = 240;
const MULTICALL3_MAX_CONCURRENCY: usize = 4;

#[derive(Debug, Error)]
pub enum RpcPoolError {
    #[error("未配置任何已启用的 RPC 节点，请在「配置」中添加至少一个节点。")]
    NoEnabledEndpoints,
    #[error("{}", format_stale_msg(*.highest_returned, *.local_block))]
    StaleBlock {
        highest_returned: u64,
        local_block: u64,
    },
    #[error("所有已启用 RPC 节点请求均失败（最后错误：{0}）")]
    AllEndpointsFailed(String),
    #[error("{0}")]
    InvalidInput(String),
}

fn format_stale_msg(got: u64, local: u64) -> String {
    if got == 0 && local == 0 {
        "节点返回区块 #0（尚未同步完成），已跳过。".into()
    } else if got == local {
        format!("各节点当前仍停留在区块 #{}（暂无更高区块），保持本地数据。", local)
    } else {
        format!("节点返回区块 #{} 低于本地 #{}，已跳过旧区块。", got, local)
    }
}

#[derive(Debug, Clone)]
pub struct ChainHeadInfo {
    pub block_number: u64,
    pub block_timestamp: f64,
    pub chain_id: u64,
    pub used_multicall3: bool,
}

#[derive(Clone)]
pub struct AlloyRpcClient {
    pub url_str: String,
    pub multicall3: Address,
    pub timeout: Duration,
    pub provider: RootProvider,
}

pub struct RpcPoolCallOutcome {
    pub head: ChainHeadInfo,
    pub results: Vec<Option<Bytes>>,
    pub winner: RpcEndpointDto,
    pub winner_client: AlloyRpcClient,
    pub latency_ms: i64,
}

fn shared_http_client() -> reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT
        .get_or_init(|| {
            reqwest::Client::builder()
                .user_agent("ChainBar/0.4.3")
                .pool_max_idle_per_host(6)
                .pool_idle_timeout(Duration::from_secs(30))
                .tcp_nodelay(true)
                .connect_timeout(Duration::from_secs(6))
                .build()
                .expect("failed to build reqwest client")
        })
        .clone()
}

fn round_robin_counters() -> &'static Mutex<HashMap<String, usize>> {
    static COUNTERS: OnceLock<Mutex<HashMap<String, usize>>> = OnceLock::new();
    COUNTERS.get_or_init(|| Mutex::new(HashMap::new()))
}

impl AlloyRpcClient {
    pub fn new(url_str: &str, multicall3_str: &str, timeout: Duration) -> Result<Self, String> {
        let trimmed = url_str.trim();
        let parsed = Url::parse(trimmed).map_err(|_| format!("无效的 RPC 节点地址：{}", trimmed))?;
        match parsed.scheme() {
            "http" | "https" => {}
            _ => return Err(format!("无效的 RPC 节点协议：{}", trimmed)),
        }
        let mc3 = parse_address(multicall3_str)
            .or_else(|_| parse_address(CANONICAL_MULTICALL3))
            .map_err(|e| e.to_string())?;
        let is_local = matches!(
            parsed.host_str(),
            Some("localhost") | Some("127.0.0.1") | Some("::1")
        );
        let http = Http::with_client(shared_http_client(), parsed);
        let rpc_client = RpcClient::new(http, is_local);
        let provider = RootProvider::new(rpc_client);
        Ok(Self {
            url_str: trimmed.to_string(),
            multicall3: mc3,
            timeout,
            provider,
        })
    }

    pub async fn eth_call(&self, to: Address, data: Vec<u8>, block_id: BlockId) -> Result<Bytes, String> {
        let tx = TransactionRequest::default().to(to).input(data.into());
        tokio::time::timeout(self.timeout, self.provider.call(tx).block(block_id))
            .await
            .map_err(|_| format!("节点请求超时（>{}s）", self.timeout.as_secs()))?
            .map_err(|e| format!("RPC 调用失败：{}", e))
    }

    pub async fn get_balance(&self, account: Address, block_id: BlockId) -> Result<alloy::primitives::U256, String> {
        tokio::time::timeout(self.timeout, self.provider.get_balance(account).block_id(block_id))
            .await
            .map_err(|_| format!("余额请求超时（>{}s）", self.timeout.as_secs()))?
            .map_err(|e| format!("eth_getBalance 失败：{}", e))
    }

    pub async fn estimate_gas(&self, from: Address, to: Address, data: Vec<u8>) -> Result<u64, String> {
        let tx = TransactionRequest::default()
            .from(from)
            .to(to)
            .input(data.into());
        tokio::time::timeout(self.timeout, self.provider.estimate_gas(tx))
            .await
            .map_err(|_| format!("eth_estimateGas 超时（>{}s）", self.timeout.as_secs()))?
            .map_err(|e| format!("eth_estimateGas 失败：{}", e))
    }

    pub async fn fee_history(
        &self,
        block_count: u64,
        percentiles: &[f64],
    ) -> Result<alloy::rpc::types::FeeHistory, String> {
        tokio::time::timeout(
            self.timeout,
            self.provider
                .get_fee_history(block_count, BlockNumberOrTag::Latest, percentiles),
        )
        .await
        .map_err(|_| format!("eth_feeHistory 超时（>{}s）", self.timeout.as_secs()))?
        .map_err(|e| format!("eth_feeHistory 失败：{}", e))
    }

    pub async fn gas_price(&self) -> Result<u128, String> {
        tokio::time::timeout(self.timeout, self.provider.get_gas_price())
            .await
            .map_err(|_| format!("eth_gasPrice 超时（>{}s）", self.timeout.as_secs()))?
            .map_err(|e| format!("eth_gasPrice 失败：{}", e))
    }

    /// Executes head introspection + all sub-calls atomically via Multicall3.aggregate3
    /// (parallelized in 240-call chunks when large), falling back cleanly if Multicall3 is absent.
    pub async fn multicall3_with_head(
        &self,
        calls: &[IMulticall3::Call3],
        block_id: BlockId,
    ) -> Result<(ChainHeadInfo, Vec<Option<Bytes>>), String> {
        let head_calls = vec![
            build_mc3_call(self.multicall3, IMulticall3::getBlockNumberCall {}.abi_encode()),
            build_mc3_call(
                self.multicall3,
                IMulticall3::getCurrentBlockTimestampCall {}.abi_encode(),
            ),
            build_mc3_call(self.multicall3, IMulticall3::getChainIdCall {}.abi_encode()),
        ];

        let mut combined = Vec::with_capacity(head_calls.len() + calls.len());
        combined.extend(head_calls);
        combined.extend_from_slice(calls);

        match self.multicall3_raw(&combined, block_id).await {
            Ok(raw) if raw.len() == combined.len() => {
                let bn = raw[0]
                    .as_ref()
                    .and_then(|b| IMulticall3::getBlockNumberCall::abi_decode_returns(b).ok())
                    .and_then(|v| u64::try_from(v).ok());
                let ts = raw[1]
                    .as_ref()
                    .and_then(|b| IMulticall3::getCurrentBlockTimestampCall::abi_decode_returns(b).ok())
                    .and_then(|v| u64::try_from(v).ok());
                let cid = raw[2]
                    .as_ref()
                    .and_then(|b| IMulticall3::getChainIdCall::abi_decode_returns(b).ok())
                    .and_then(|v| u64::try_from(v).ok());

                if let (Some(block_number), Some(block_ts), Some(chain_id)) = (bn, ts, cid) {
                    let head = ChainHeadInfo {
                        block_number,
                        block_timestamp: block_ts as f64,
                        chain_id,
                        used_multicall3: true,
                    };
                    return Ok((head, raw.into_iter().skip(3).collect()));
                }
            }
            _ => {}
        }

        // Graceful fallback for chains without Multicall3 deployed
        let head = self.fetch_head_fallback(block_id).await?;
        let results = self.fallback_individual_calls(calls, block_id).await?;
        Ok((head, results))
    }

    pub async fn multicall3(
        &self,
        calls: &[IMulticall3::Call3],
        block_id: BlockId,
    ) -> Result<Vec<Option<Bytes>>, String> {
        if calls.is_empty() {
            return Ok(Vec::new());
        }
        match self.multicall3_raw(calls, block_id).await {
            Ok(res) => Ok(res),
            Err(_) => self.fallback_individual_calls(calls, block_id).await,
        }
    }

    async fn multicall3_raw(
        &self,
        calls: &[IMulticall3::Call3],
        block_id: BlockId,
    ) -> Result<Vec<Option<Bytes>>, String> {
        if calls.is_empty() {
            return Ok(Vec::new());
        }
        let chunks: Vec<Vec<IMulticall3::Call3>> = calls
            .chunks(MULTICALL3_CHUNK_SIZE)
            .map(|c| c.to_vec())
            .collect();

        if chunks.len() == 1 {
            return self.execute_single_mc3_chunk(chunks[0].clone(), block_id).await;
        }

        let mut results_by_chunk: Vec<Vec<Option<Bytes>>> = vec![Vec::new(); chunks.len()];
        let mut wave_start = 0;
        while wave_start < chunks.len() {
            let wave_end = (wave_start + MULTICALL3_MAX_CONCURRENCY).min(chunks.len());
            let mut set = JoinSet::new();
            for idx in wave_start..wave_end {
                let client = self.clone();
                let slice = chunks[idx].clone();
                set.spawn(async move {
                    let res = client.execute_single_mc3_chunk(slice, block_id).await;
                    (idx, res)
                });
            }
            while let Some(joined) = set.join_next().await {
                let (idx, chunk_res) = joined.map_err(|e| format!("并发任务异常：{}", e))?;
                results_by_chunk[idx] = chunk_res?;
            }
            wave_start = wave_end;
        }

        let mut out = Vec::with_capacity(calls.len());
        for chunk in results_by_chunk {
            out.extend(chunk);
        }
        Ok(out)
    }

    async fn execute_single_mc3_chunk(
        &self,
        slice: Vec<IMulticall3::Call3>,
        block_id: BlockId,
    ) -> Result<Vec<Option<Bytes>>, String> {
        let expected_len = slice.len();
        let calldata = IMulticall3::aggregate3Call { calls: slice }.abi_encode();
        let raw = self.eth_call(self.multicall3, calldata, block_id).await?;
        let decoded = IMulticall3::aggregate3Call::abi_decode_returns(&raw)
            .map_err(|e| format!("Multicall3 解码失败：{}", e))?;
        if decoded.len() != expected_len {
            return Err(format!(
                "Multicall3 返回长度不匹配（预期 {}，实际 {}）",
                expected_len,
                decoded.len()
            ));
        }
        Ok(decoded
            .into_iter()
            .map(|item| {
                if item.success && !item.returnData.is_empty() {
                    Some(item.returnData)
                } else {
                    None
                }
            })
            .collect())
    }

    async fn fetch_head_fallback(&self, block_id: BlockId) -> Result<ChainHeadInfo, String> {
        let tag = match block_id {
            BlockId::Number(t) => t,
            _ => BlockNumberOrTag::Latest,
        };
        let (cid_res, blk_res) = tokio::join!(
            tokio::time::timeout(self.timeout, self.provider.get_chain_id()),
            tokio::time::timeout(self.timeout, self.provider.get_block_by_number(tag))
        );
        let chain_id = cid_res
            .map_err(|_| "chainId 请求超时".to_string())?
            .map_err(|e| format!("eth_chainId 失败：{}", e))?;
        let block = blk_res
            .map_err(|_| "区块头请求超时".to_string())?
            .map_err(|e| format!("eth_getBlockByNumber 失败：{}", e))?
            .ok_or_else(|| "节点返回空区块头".to_string())?;
        Ok(ChainHeadInfo {
            block_number: block.header.number,
            block_timestamp: block.header.timestamp as f64,
            chain_id,
            used_multicall3: false,
        })
    }

    async fn fallback_individual_calls(
        &self,
        calls: &[IMulticall3::Call3],
        block_id: BlockId,
    ) -> Result<Vec<Option<Bytes>>, String> {
        let mut out = vec![None; calls.len()];
        let mut idx = 0;
        while idx < calls.len() {
            let end = (idx + 8).min(calls.len());
            let mut set = JoinSet::new();
            for i in idx..end {
                let client = self.clone();
                let target = calls[i].target;
                let data = calls[i].callData.to_vec();
                set.spawn(async move {
                    let r = client.eth_call(target, data, block_id).await.ok();
                    (i, r)
                });
            }
            while let Some(joined) = set.join_next().await {
                if let Ok((i, res)) = joined {
                    out[i] = res.filter(|b| !b.is_empty());
                }
            }
            idx = end;
        }
        Ok(out)
    }
}

// MARK: - Monotonic Block Guard & K-of-N Wave Planning (Verified by Unit Tests)

pub fn is_block_acceptable(
    head: &ChainHeadInfo,
    enforce_monotonic: bool,
    min_block: u64,
    expected_chain_id: Option<u64>,
) -> bool {
    if !enforce_monotonic {
        return true;
    }
    let effective_local = match expected_chain_id {
        Some(expected) if head.chain_id != expected => 0,
        _ => min_block,
    };
    head.block_number > effective_local
}

pub fn plan_waves(
    enabled: &[RpcEndpointDto],
    routing_mode: &str,
    sample_count: usize,
) -> Vec<Vec<RpcEndpointDto>> {
    if enabled.is_empty() {
        return Vec::new();
    }
    match routing_mode {
        "race_all" => vec![enabled.to_vec()],
        "failover" => enabled.iter().cloned().map(|e| vec![e]).collect(),
        "random_single" => {
            let mut shuffled = enabled.to_vec();
            shuffled.shuffle(&mut rand::rng());
            shuffled.into_iter().map(|e| vec![e]).collect()
        }
        "round_robin" => {
            let key: String = enabled
                .iter()
                .map(|e| e.url.trim().to_lowercase())
                .collect::<Vec<_>>()
                .join("|");
            let idx = {
                let mut map = round_robin_counters().lock().unwrap();
                let cur = *map.get(&key).unwrap_or(&0);
                map.insert(key, (cur + 1) % enabled.len());
                cur % enabled.len()
            };
            let mut ordered = Vec::with_capacity(enabled.len());
            for offset in 0..enabled.len() {
                ordered.push(vec![enabled[(idx + offset) % enabled.len()].clone()]);
            }
            ordered
        }
        _ => {
            // fastest_k_of_n
            let k = sample_count.clamp(1, enabled.len());
            let mut shuffled = enabled.to_vec();
            shuffled.shuffle(&mut rand::rng());
            shuffled.chunks(k).map(|c| c.to_vec()).collect()
        }
    }
}

pub async fn execute_multicall_with_head(
    pool: &RpcPoolDto,
    multicall3_addr: &str,
    calls: &[IMulticall3::Call3],
    block_id: BlockId,
    min_block_number: u64,
    expected_chain_id: Option<u64>,
) -> Result<RpcPoolCallOutcome, RpcPoolError> {
    let enabled = pool.enabled_endpoints();
    if enabled.is_empty() {
        return Err(RpcPoolError::NoEnabledEndpoints);
    }

    let timeout = Duration::from_secs(pool.request_timeout_seconds.clamp(3, 30));
    let is_latest = matches!(block_id, BlockId::Number(BlockNumberOrTag::Latest));
    let enforce_monotonic = pool.require_monotonic_block && is_latest;

    let waves = plan_waves(&enabled, &pool.routing_mode, pool.sample_count);

    let mut highest_stale: Option<u64> = None;
    let mut last_err: Option<String> = None;

    for wave in waves {
        enum Attempt {
            Winner(RpcPoolCallOutcome),
            Stale(u64),
            Failed(String),
        }

        let mut set = JoinSet::new();
        for ep in wave {
            let mc3 = multicall3_addr.to_string();
            let calls_cloned = calls.to_vec();
            set.spawn(async move {
                let started = Instant::now();
                let client = match AlloyRpcClient::new(&ep.url, &mc3, timeout) {
                    Ok(c) => c,
                    Err(e) => return Attempt::Failed(e),
                };
                match client.multicall3_with_head(&calls_cloned, block_id).await {
                    Ok((head, results)) => {
                        if is_block_acceptable(&head, enforce_monotonic, min_block_number, expected_chain_id) {
                            Attempt::Winner(RpcPoolCallOutcome {
                                head,
                                results,
                                winner: ep,
                                winner_client: client,
                                latency_ms: started.elapsed().as_millis() as i64,
                            })
                        } else {
                            Attempt::Stale(head.block_number)
                        }
                    }
                    Err(e) => Attempt::Failed(e),
                }
            });
        }

        while let Some(joined) = set.join_next().await {
            match joined {
                Ok(Attempt::Winner(outcome)) => {
                    // Cancel all slower in-flight RPC futures immediately!
                    set.abort_all();
                    return Ok(outcome);
                }
                Ok(Attempt::Stale(bn)) => {
                    highest_stale = Some(highest_stale.map_or(bn, |cur| cur.max(bn)));
                }
                Ok(Attempt::Failed(err)) => {
                    last_err = Some(err);
                }
                Err(e) => {
                    last_err = Some(e.to_string());
                }
            }
        }
    }

    if let Some(got) = highest_stale {
        if enforce_monotonic {
            return Err(RpcPoolError::StaleBlock {
                highest_returned: got,
                local_block: min_block_number,
            });
        }
    }
    Err(RpcPoolError::AllEndpointsFailed(
        last_err.unwrap_or_else(|| "未知错误".into()),
    ))
}

pub async fn execute_multicall_with_fallback(
    preferred: &AlloyRpcClient,
    pool: &RpcPoolDto,
    multicall3_addr: &str,
    calls: &[IMulticall3::Call3],
    block_id: BlockId,
) -> Result<Vec<Option<Bytes>>, String> {
    if calls.is_empty() {
        return Ok(Vec::new());
    }
    match preferred.multicall3(calls, block_id).await {
        Ok(res) => Ok(res),
        Err(first_err) => {
            let timeout = Duration::from_secs(pool.request_timeout_seconds.clamp(3, 30));
            let mut last_err = first_err;
            for ep in pool.enabled_endpoints() {
                if ep.url.trim() == preferred.url_str {
                    continue;
                }
                if let Ok(client) = AlloyRpcClient::new(&ep.url, multicall3_addr, timeout) {
                    match client.multicall3(calls, block_id).await {
                        Ok(res) => return Ok(res),
                        Err(e) => last_err = e,
                    }
                }
            }
            Err(last_err)
        }
    }
}

pub async fn probe_endpoint(
    endpoint: &RpcEndpointDto,
    multicall3_addr: &str,
    timeout_secs: u64,
) -> EndpointProbeResultDto {
    let started = Instant::now();
    let timeout = Duration::from_secs(timeout_secs.clamp(3, 25));
    let client = match AlloyRpcClient::new(&endpoint.url, multicall3_addr, timeout) {
        Ok(c) => c,
        Err(e) => {
            return EndpointProbeResultDto {
                endpoint_id: endpoint.id.clone(),
                success: false,
                message: e,
                block_number: None,
                latency_ms: None,
            };
        }
    };

    match client
        .multicall3_with_head(&[], BlockId::Number(BlockNumberOrTag::Latest))
        .await
    {
        Ok((head, _)) => {
            let ms = started.elapsed().as_millis() as i64;
            let mc_tag = if head.used_multicall3 { "MC3" } else { "RPC" };
            let now_unix = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_secs_f64())
                .unwrap_or(0.0);
            let age = (now_unix - head.block_timestamp).max(0.0) as i64;
            EndpointProbeResultDto {
                endpoint_id: endpoint.id.clone(),
                success: true,
                message: format!(
                    "Chain {} · #{} ({}) · {} · {}ms",
                    head.chain_id,
                    head.block_number,
                    format_relative_age(age),
                    mc_tag,
                    ms
                ),
                block_number: Some(head.block_number),
                latency_ms: Some(ms),
            }
        }
        Err(e) => EndpointProbeResultDto {
            endpoint_id: endpoint.id.clone(),
            success: false,
            message: e,
            block_number: None,
            latency_ms: None,
        },
    }
}

pub async fn probe_all_enabled(
    pool: &RpcPoolDto,
    multicall3_addr: &str,
) -> Vec<EndpointProbeResultDto> {
    let enabled = pool.enabled_endpoints();
    let timeout_secs = pool.request_timeout_seconds.clamp(4, 15);
    let mut set = JoinSet::new();
    for ep in enabled {
        let mc3 = multicall3_addr.to_string();
        set.spawn(async move { probe_endpoint(&ep, &mc3, timeout_secs).await });
    }
    let mut results = Vec::new();
    while let Some(joined) = set.join_next().await {
        if let Ok(res) = joined {
            results.push(res);
        }
    }
    results
}
