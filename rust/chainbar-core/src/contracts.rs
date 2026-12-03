use alloy::primitives::{keccak256, Address, Bytes, FixedBytes, Signed, U160, U256};
use alloy::sol;
use alloy::sol_types::{SolCall, SolValue};
use std::str::FromStr;

// Type-safe Solidity ABI bindings generated at compile time via alloy::sol!
sol! {
    interface IMulticall3 {
        struct Call3 {
            address target;
            bool allowFailure;
            bytes callData;
        }
        struct Result {
            bool success;
            bytes returnData;
        }
        function aggregate3(Call3[] calldata calls) external payable returns (Result[] memory returnData);
        function getBlockNumber() external view returns (uint256 blockNumber);
        function getCurrentBlockTimestamp() external view returns (uint256 timestamp);
        function getChainId() external view returns (uint256 chainid);
        function getEthBalance(address addr) external view returns (uint256 balance);
    }

    interface ICLFactory {
        function allPoolsLength() external view returns (uint256);
        function allPools(uint256 index) external view returns (address);
    }

    interface ICLPool {
        function gauge() external view returns (address);
        function token0() external view returns (address);
        function token1() external view returns (address);
        function tickSpacing() external view returns (int24);
        function slot0() external view returns (uint160 sqrtPriceX96, int24 tick);
    }

    interface ICLGaugeBase {
        function pool() external view returns (address);
        function stakedLength(address depositor) external view returns (uint256);
        function stakedValues(address depositor) external view returns (uint256[] memory);
        function deferredEmissions(address account) external view returns (uint256);
    }

    interface ICLGaugeEarnedDirect {
        function earned(address account) external view returns (uint256);
    }

    interface ICLGaugeEarnedArray {
        function earned(address account, uint256[] calldata tokenIds) external view returns (uint256);
    }

    interface ICLGaugeEarnedSingle {
        function earned(address account, uint256 tokenId) external view returns (uint256);
    }

    interface ICLGaugeClaim {
        function claimEmissions(address account, address recipient, uint256[] calldata tokenIds) external;
    }

    interface ICLGaugeLegacyClaim {
        function getReward(uint256 tokenId) external;
    }

    interface IOpGasPriceOracle {
        function getL1Fee(bytes calldata data) external view returns (uint256);
    }

    interface INonfungiblePositionManager {
        function positions(uint256 tokenId) external view returns (
            uint96 nonce,
            address operator,
            address token0,
            address token1,
            int24 tickSpacing,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );
    }

    interface IERC20 {
        function symbol() external view returns (string memory);
        function decimals() external view returns (uint8);
        function balanceOf(address account) external view returns (uint256);
    }

    interface IUniswapV4StateView {
        function getSlot0(bytes32 poolId) external view returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint24 protocolFee,
            uint24 lpFee
        );
    }

    interface IUniswapV2Pair {
        function getReserves() external view returns (
            uint112 reserve0,
            uint112 reserve1,
            uint32 blockTimestampLast
        );
        function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256);
    }

    interface ISlipstreamQuoterV2 {
        struct QuoteExactInputSingleParams {
            address tokenIn;
            address tokenOut;
            uint256 amountIn;
            int24 tickSpacing;
            uint160 sqrtPriceLimitX96;
        }
        function quoteExactInputSingle(QuoteExactInputSingleParams memory params) external returns (
            uint256 amountOut,
            uint160 sqrtPriceX96After,
            uint32 initializedTicksCrossed,
            uint256 gasEstimate
        );
    }
}

pub fn parse_address(raw: &str) -> Result<Address, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("请先在「配置」中填写要监控的钱包地址".into());
    }
    Address::from_str(trimmed).map_err(|_| format!("无效的以太坊地址：{}", trimmed))
}

pub fn parse_bytes32(raw: &str) -> Result<FixedBytes<32>, String> {
    let trimmed = raw.trim();
    FixedBytes::<32>::from_str(trimmed).map_err(|_| format!("无效的 32 字节 Pool ID：{}", trimmed))
}

pub fn parse_u256_decimal(raw: &str) -> Result<U256, String> {
    U256::from_str_radix(raw.trim(), 10).map_err(|_| format!("无效的十进制 uint256：{}", raw))
}

pub fn selector_from_signature_or_hex(input: &str) -> Result<[u8; 4], String> {
    let trimmed = input.trim();
    if let Some(hex_str) = trimmed.strip_prefix("0x").or_else(|| trimmed.strip_prefix("0X")) {
        if hex_str.len() != 8 || !hex_str.chars().all(|c| c.is_ascii_hexdigit()) {
            return Err(format!("无效的函数签名或选择器：{}", input));
        }
        let mut out = [0u8; 4];
        for i in 0..4 {
            out[i] = u8::from_str_radix(&hex_str[i * 2..i * 2 + 2], 16)
                .map_err(|_| format!("无效的选择器：{}", input))?;
        }
        return Ok(out);
    }
    if !trimmed.contains('(') || !trimmed.ends_with(')') {
        return Err(format!("无效的函数签名或选择器：{}", input));
    }
    let compact: String = trimmed.chars().filter(|c| !c.is_whitespace()).collect();
    let digest = keccak256(compact.as_bytes());
    let mut sel = [0u8; 4];
    sel.copy_from_slice(&digest[..4]);
    Ok(sel)
}

/// Exact arbitrary-precision scaling of a human decimal amount (e.g. `1.0`, `1234.5`) by `10^decimals`
/// into an alloy `U256` with zero `u64` overflow.
pub fn scale_amount_to_u256(amount: f64, decimals: i32) -> Result<U256, String> {
    if !amount.is_finite() || amount <= 0.0 {
        return Ok(U256::ZERO);
    }
    let safe_dec = decimals.clamp(0, 30) as usize;
    let frac_digits = safe_dec.min(8);
    let formatted = format!("{:.*}", frac_digits, amount);
    let mut parts = formatted.splitn(2, '.');
    let int_part = parts.next().unwrap_or("0");
    let frac_part = parts.next().unwrap_or("");
    let trailing_zeros = "0".repeat(safe_dec.saturating_sub(frac_part.len()));
    let raw = format!("{}{}{}", int_part, frac_part, trailing_zeros);
    let trimmed = raw.trim_start_matches('0');
    let decimal_str = if trimmed.is_empty() { "0" } else { trimmed };
    U256::from_str_radix(decimal_str, 10).map_err(|e| format!("U256 缩放失败：{}", e))
}

pub fn u256_to_f64_scaled(val: U256, decimals: i32) -> f64 {
    let as_f64 = u256_to_f64(val);
    as_f64 / 10f64.powi(decimals)
}

pub fn u256_to_f64(val: U256) -> f64 {
    // Use limbs for exact IEEE-754 f64 conversion across full 256-bit range
    let limbs = val.as_limbs();
    let mut acc = 0.0_f64;
    let mut scale = 1.0_f64;
    for &limb in limbs {
        acc += (limb as f64) * scale;
        scale *= 18446744073709551616.0_f64; // 2^64
    }
    acc
}

pub fn decode_u256_word(bytes: &[u8]) -> Option<U256> {
    if bytes.len() < 32 {
        return None;
    }
    Some(U256::from_be_slice(&bytes[..32]))
}

pub fn decode_slot0_head(bytes: &[u8]) -> Option<(f64, i32)> {
    // Both Uniswap V3 (7 words) and Aerodrome CL (6 words) place sqrtPriceX96 at word 0 and int24 tick at word 1.
    if bytes.len() < 64 {
        return None;
    }
    let (sqrt_price, tick): (U160, Signed<24, 1>) =
        <(U160, Signed<24, 1>)>::abi_decode_params(&bytes[..64]).ok()?;
    let sqrt_p = u256_to_f64(U256::from(sqrt_price)) / 2f64.powi(96);
    let tick_i32 = tick.as_i32();
    Some((sqrt_p, tick_i32))
}

pub fn decode_erc20_symbol(bytes: &[u8]) -> String {
    if let Ok(sym) = IERC20::symbolCall::abi_decode_returns(bytes) {
        let cleaned: String = sym
            .chars()
            .filter(|c| !c.is_control())
            .collect::<String>()
            .trim()
            .to_string();
        if !cleaned.is_empty() {
            return cleaned;
        }
    }
    // Fallback for legacy bytes32 symbol() tokens (e.g. MKR)
    if bytes.len() >= 32 {
        let slice = &bytes[..32];
        let end = slice.iter().position(|&b| b == 0).unwrap_or(32);
        if let Ok(s) = std::str::from_utf8(&slice[..end]) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    "?".into()
}

pub fn decode_position_ticks_and_liquidity(bytes: &[u8]) -> Option<(i32, i32, f64)> {
    if bytes.len() < 256 {
        return None;
    }
    if let Ok(pos) = INonfungiblePositionManager::positionsCall::abi_decode_returns(bytes) {
        return Some((
            pos.tickLower.as_i32(),
            pos.tickUpper.as_i32(),
            pos.liquidity as f64,
        ));
    }
    // Fallback word decode (words 5, 6, 7) in case a custom PM varies trailing fields
    let tl = Signed::<24, 1>::abi_decode(&bytes[160..192]).ok()?.as_i32();
    let tu = Signed::<24, 1>::abi_decode(&bytes[192..224]).ok()?.as_i32();
    let liq = u256_to_f64(U256::from_be_slice(&bytes[224..256]));
    Some((tl, tu, liq))
}

pub fn build_mc3_call(target: Address, call_data: Vec<u8>) -> IMulticall3::Call3 {
    IMulticall3::Call3 {
        target,
        allowFailure: true,
        callData: Bytes::from(call_data),
    }
}
