import Foundation

enum ABICodecError: LocalizedError, Sendable {
    case invalidAddress(String)
    case invalidBytes32(String)
    case invalidHex(String)
    case invalidResponseLength(expected: Int, actual: Int)
    case invalidSignature(String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress(let addr):
            return addr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "请先在「配置」中填写要监控的钱包地址"
                : "无效的以太坊地址：\(addr)"
        case .invalidBytes32(let b): return "无效的 32 字节 Pool ID：\(b)"
        case .invalidHex(let hex): return "无效的十六进制数据：\(hex.prefix(24))"
        case .invalidResponseLength(let exp, let act): return "合约返回数据长度不足（预期至少 \(exp) 字节，实际 \(act) 字节）"
        case .invalidSignature(let sig): return "无效的函数签名或选择器：\(sig)"
        }
    }
}

struct Multicall3Call: Sendable {
    let target: String
    let allowFailure: Bool
    let callData: String

    init(target: String, allowFailure: Bool = true, callData: String) {
        self.target = target
        self.allowFailure = allowFailure
        self.callData = callData
    }
}

struct Multicall3Result: Sendable {
    let success: Bool
    let returnData: String?
}

enum ABICodec {
    // MARK: - Multicall3 Selectors (verified via cast sig)
    static let selAggregate3 = "82ad56cb"                 // aggregate3((address,bool,bytes)[])
    static let selGetBlockNumber = "42cbb15c"             // getBlockNumber()
    static let selGetCurrentBlockTimestamp = "0f28c97d"   // getCurrentBlockTimestamp()
    static let selGetChainId = "3408e470"                 // getChainId()
    static let selGetEthBalance = "4d2301cc"              // getEthBalance(address)

    // MARK: - Protocol / ERC-20 / DEX Selectors (verified via cast sig)
    static let selAllPoolsLength = "efde4e64"             // allPoolsLength()
    static let selAllPools = "41d1de97"                   // allPools(uint256)
    static let selToken0 = "0dfe1681"                     // token0()
    static let selToken1 = "d21220a7"                     // token1()
    static let selTickSpacing = "d0c93a7c"                // tickSpacing()
    static let selGauge = "a6f19c84"                      // gauge()
    static let selSlot0 = "3850c7bd"                      // slot0()
    static let selV4GetSlot0 = "c815641c"                 // getSlot0(bytes32) on Uniswap V4 StateView
    static let selGetReserves = "0902f1ac"                // getReserves() on V2 pairs
    static let selSlipstreamQuoteExactInputSingle = "9e7defe6" // quoteExactInputSingle((address,address,uint256,int24,uint160))
    static let selAeroV2GetAmountOut = "f140a35a"         // getAmountOut(uint256,address) on Aerodrome V2 Pair
    static let selStakedLength = "ae775c32"               // stakedLength(address)
    static let selStakedValues = "4b937763"               // stakedValues(address)
    static let selEarnedAddress = "008cc262"              // earned(address)
    static let selEarnedAddressTokenId = "3e491d47"       // earned(address,uint256)
    static let selEarnedAddressTokenIds = "d942be03"      // earned(address,uint256[])
    static let selDeferredEmissions = "ba135be9"          // deferredEmissions(address)
    static let selPool = "16f0115b"                       // pool()
    static let selPositions = "99fbab88"                  // positions(uint256)
    static let selSymbol = "95d89b41"                     // symbol()
    static let selDecimals = "313ce567"                   // decimals()
    static let selBalanceOf = "70a08231"                  // balanceOf(address)

    // MARK: - Normalization & Encoding

    static func cleanHex(_ value: String) -> String {
        let s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("0x") || s.hasPrefix("0X") {
            return String(s.dropFirst(2)).lowercased()
        }
        return s.lowercased()
    }

    static func normalizeAddress(_ address: String) throws -> String {
        let h = cleanHex(address)
        guard h.count == 40, h.allSatisfy({ $0.isHexDigit }) else {
            throw ABICodecError.invalidAddress(address)
        }
        return "0x" + h
    }

    static func normalizeBytes32(_ value: String) throws -> String {
        let h = cleanHex(value)
        guard h.count == 64, h.allSatisfy({ $0.isHexDigit }) else {
            throw ABICodecError.invalidBytes32(value)
        }
        return h
    }

    static func isZeroAddress(_ address: String) -> Bool {
        cleanHex(address) == String(repeating: "0", count: 40)
    }

    static func encodeAddressWord(_ address: String) throws -> String {
        let h = cleanHex(try normalizeAddress(address))
        return String(repeating: "0", count: 24) + h
    }

    static func encodeUInt64Word(_ value: UInt64) -> String {
        let hex = String(value, radix: 16)
        return String(repeating: "0", count: max(0, 64 - hex.count)) + hex
    }

    static func encodeInt24Word(_ value: Int) -> String {
        if value >= 0 {
            return encodeUInt64Word(UInt64(value))
        }
        let bits = UInt64(bitPattern: Int64(value))
        let hex = String(bits, radix: 16)
        return String(repeating: "f", count: max(0, 64 - hex.count)) + hex
    }

    /// Encode a human decimal token amount (e.g. `1.0`, `25.5`, `1234.5678`) scaled by `10^decimals` into a 32-byte uint256 word without UInt64 overflow.
    static func encodeScaledAmountWord(_ amount: Double, decimals: Int) throws -> String {
        guard amount.isFinite, amount > 0 else {
            return encodeUInt64Word(0)
        }
        let safeDecimals = max(0, min(30, decimals))
        let fracDigits = min(safeDecimals, 8)
        let formatted = String(format: "%.\(fracDigits)f", amount)
        let parts = formatted.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let intPart = parts.first.map(String.init) ?? "0"
        let fracPart = parts.count > 1 ? String(parts[1]) : ""
        let trailingZeros = String(repeating: "0", count: max(0, safeDecimals - fracPart.count))
        let rawDigits = intPart + fracPart + trailingZeros
        let trimmed = String(rawDigits.drop(while: { $0 == "0" }))
        let decimalInteger = trimmed.isEmpty ? "0" : trimmed
        return try encodeDecimalUInt256Word(decimalInteger)
    }

    static func encodeDecimalUInt256Word(_ decimalString: String) throws -> String {
        let trimmed = decimalString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u64 = UInt64(trimmed) {
            return encodeUInt64Word(u64)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        for ch in trimmed {
            guard let digit = ch.wholeNumberValue else {
                throw ABICodecError.invalidHex(decimalString)
            }
            var carry = digit
            for i in stride(from: 31, through: 0, by: -1) {
                let val = Int(bytes[i]) * 10 + carry
                bytes[i] = UInt8(val & 0xFF)
                carry = val >> 8
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func encodeCall(selector: String, words: [String] = []) -> String {
        "0x" + cleanHex(selector) + words.joined()
    }

    static func encodeEarnedSingleTokenArray(account: String, tokenID: String) throws -> String {
        let addrWord = try encodeAddressWord(account)
        let offsetWord = encodeUInt64Word(64)
        let lenWord = encodeUInt64Word(1)
        let tidWord = try encodeDecimalUInt256Word(tokenID)
        return encodeCall(selector: selEarnedAddressTokenIds, words: [addrWord, offsetWord, lenWord, tidWord])
    }

    /// Encode Multicall3.aggregate3((address target, bool allowFailure, bytes callData)[])
    static func encodeAggregate3(_ calls: [Multicall3Call]) throws -> String {
        // Pre-encode each Call3 tuple
        var encodedTuples: [String] = []
        encodedTuples.reserveCapacity(calls.count)

        for c in calls {
            let targetWord = try encodeAddressWord(c.target)
            let allowWord = encodeUInt64Word(c.allowFailure ? 1 : 0)
            let dataOffsetWord = encodeUInt64Word(96) // 3 * 32 bytes
            let rawHex = cleanHex(c.callData)
            guard rawHex.count % 2 == 0 else {
                throw ABICodecError.invalidHex(c.callData)
            }
            let byteLen = rawHex.count / 2
            let lenWord = encodeUInt64Word(UInt64(byteLen))
            let rem = rawHex.count % 64
            let paddedData = rem == 0 ? rawHex : rawHex + String(repeating: "0", count: 64 - rem)
            encodedTuples.append(targetWord + allowWord + dataOffsetWord + lenWord + paddedData)
        }

        // Top-level head: offset to dynamic array (0x20), then array length N
        var out = "0x" + selAggregate3
        out += encodeUInt64Word(32)
        out += encodeUInt64Word(UInt64(calls.count))

        // Offsets table (relative to the start of the offsets table, in bytes)
        var currentOffsetBytes = UInt64(calls.count * 32)
        for tupleHex in encodedTuples {
            out += encodeUInt64Word(currentOffsetBytes)
            currentOffsetBytes += UInt64(tupleHex.count / 2)
        }

        // Tuple payloads
        for tupleHex in encodedTuples {
            out += tupleHex
        }

        return out
    }

    /// Decode Multicall3.aggregate3 return value: (bool success, bytes returnData)[]
    static func decodeAggregate3(hexResult: String) throws -> [Multicall3Result] {
        let w = try words(from: hexResult)
        guard w.count >= 2 else { return [] }
        let arrStartWord = Int(decodeUInt64(word: w[0])) / 32
        guard arrStartWord < w.count else { return [] }
        let count = Int(decodeUInt64(word: w[arrStartWord]))
        guard count > 0 else { return [] }

        let elemBase = arrStartWord + 1
        var results: [Multicall3Result] = []
        results.reserveCapacity(count)

        for i in 0..<count {
            guard elemBase + i < w.count else {
                results.append(Multicall3Result(success: false, returnData: nil))
                continue
            }
            let relOffsetBytes = Int(decodeUInt64(word: w[elemBase + i]))
            let tupleIdx = elemBase + (relOffsetBytes / 32)
            guard tupleIdx + 1 < w.count else {
                results.append(Multicall3Result(success: false, returnData: nil))
                continue
            }
            let ok = decodeUInt64(word: w[tupleIdx]) != 0
            let bytesRelOffset = Int(decodeUInt64(word: w[tupleIdx + 1]))
            let dataLenIdx = tupleIdx + (bytesRelOffset / 32)
            guard ok, dataLenIdx < w.count else {
                results.append(Multicall3Result(success: false, returnData: nil))
                continue
            }
            let byteLen = Int(decodeUInt64(word: w[dataLenIdx]))
            guard byteLen > 0 else {
                results.append(Multicall3Result(success: true, returnData: nil))
                continue
            }
            let wordCount = (byteLen + 31) / 32
            let dataStart = dataLenIdx + 1
            let dataEnd = min(w.count, dataStart + wordCount)
            let joined = w[dataStart..<dataEnd].joined()
            let exactHex = String(joined.prefix(byteLen * 2))
            results.append(Multicall3Result(success: true, returnData: "0x" + exactHex))
        }

        return results
    }

    static func selectorFromSignatureOrHex(_ input: String) throws -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            let h = cleanHex(trimmed)
            guard h.count == 8, h.allSatisfy({ $0.isHexDigit }) else {
                throw ABICodecError.invalidSignature(input)
            }
            return h
        }
        guard trimmed.contains("(") && trimmed.hasSuffix(")") else {
            throw ABICodecError.invalidSignature(input)
        }
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        let hash = Keccak256.hash(Array(compact.utf8))
        return hash.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Decoding

    static func words(from hexResult: String) throws -> [String] {
        let h = cleanHex(hexResult)
        guard !h.isEmpty, h.count % 2 == 0, h.allSatisfy({ $0.isHexDigit }) else {
            throw ABICodecError.invalidHex(hexResult)
        }
        var out: [String] = []
        var idx = h.startIndex
        while idx < h.endIndex {
            let end = h.index(idx, offsetBy: min(64, h.distance(from: idx, to: h.endIndex)))
            var chunk = String(h[idx..<end])
            if chunk.count < 64 {
                chunk += String(repeating: "0", count: 64 - chunk.count)
            }
            out.append(chunk)
            idx = end
        }
        return out
    }

    static func decodeAddress(word: String) -> String {
        "0x" + String(word.suffix(40)).lowercased()
    }

    static func decodeUInt64(word: String) -> UInt64 {
        UInt64(word.suffix(16), radix: 16) ?? 0
    }

    static func decodeInt(word: String) -> Int {
        let bits = UInt64(word.suffix(16), radix: 16) ?? 0
        return Int(Int64(bitPattern: bits))
    }

    static func decodeUInt256ToDouble(word: String) -> Double {
        var result = 0.0
        for ch in word {
            guard let v = ch.hexDigitValue else { return 0 }
            result = result * 16.0 + Double(v)
        }
        return result
    }

    static func decodeUInt256Scaled(hexResult: String, decimals: Int) throws -> Double {
        let w = try words(from: hexResult)
        guard let first = w.first else {
            throw ABICodecError.invalidResponseLength(expected: 32, actual: 0)
        }
        return decodeUInt256ToDouble(word: first) / pow(10.0, Double(decimals))
    }

    static func decodeUInt256DecimalString(word: String) -> String {
        if word.prefix(48).allSatisfy({ $0 == "0" }) {
            return String(decodeUInt64(word: word))
        }
        var digits: [UInt8] = [0]
        for ch in word {
            guard let v = ch.hexDigitValue else { return "0" }
            var carry = v
            for i in 0..<digits.count {
                let prod = Int(digits[i]) * 16 + carry
                digits[i] = UInt8(prod % 10)
                carry = prod / 10
            }
            while carry > 0 {
                digits.append(UInt8(carry % 10))
                carry /= 10
            }
        }
        return digits.reversed().map(String.init).joined()
    }

    static func decodeUInt256Array(hexResult: String) throws -> [String] {
        let w = try words(from: hexResult)
        guard w.count >= 2 else { return [] }
        let offsetBytes = Int(decodeUInt64(word: w[0]))
        let startIdx = offsetBytes / 32
        guard startIdx < w.count else { return [] }
        let count = Int(decodeUInt64(word: w[startIdx]))
        guard count > 0 else { return [] }
        let endIdx = min(w.count, startIdx + 1 + count)
        return (startIdx + 1 ..< endIdx).map { decodeUInt256DecimalString(word: w[$0]) }
    }

    static func decodeStringOrBytes32(hexResult: String) -> String {
        let h = cleanHex(hexResult)
        guard h.count >= 64 else { return "?" }
        guard let w = try? words(from: h) else { return "?" }

        if w.count >= 3, decodeUInt64(word: w[0]) == 32 {
            let len = Int(decodeUInt64(word: w[1]))
            if len >= 0 && len <= 128 {
                let payloadHex = w.dropFirst(2).joined()
                let bytes = hexToBytes(String(payloadHex.prefix(len * 2)))
                if let s = String(bytes: bytes, encoding: .utf8) {
                    let trimmed = s.trimmingCharacters(in: .controlCharacters.union(.whitespaces))
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }

        let bytes = hexToBytes(w[0]).prefix(while: { $0 != 0 })
        if let s = String(bytes: bytes, encoding: .utf8), !s.isEmpty {
            return s.trimmingCharacters(in: .controlCharacters.union(.whitespaces))
        }
        return "?"
    }

    static func hexToBytes(_ hex: String) -> [UInt8] {
        let chars = Array(hex)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i + 1 < chars.count {
            if let hi = chars[i].hexDigitValue, let lo = chars[i + 1].hexDigitValue {
                bytes.append(UInt8((hi << 4) | lo))
            }
            i += 2
        }
        return bytes
    }

    // MARK: - On-Chain Pool Price Helpers

    /// Build the Multicall3 sub-call for an on-chain price pool (V4 / V3-CL / V2 / Slipstream QuoterV2 / Aerodrome V2 Quote)
    static func pricePoolCall(for pool: OnChainPricePoolConfig, actualBalance: Double? = nil) -> Multicall3Call? {
        switch pool.poolType {
        case .disabled:
            return nil
        case .uniswapV4:
            guard let stateView = try? normalizeAddress(pool.poolOrStateViewAddress),
                  let poolID = try? normalizeBytes32(pool.v4PoolID) else { return nil }
            return Multicall3Call(target: stateView, allowFailure: true, callData: encodeCall(selector: selV4GetSlot0, words: [poolID]))
        case .uniswapV3OrCL:
            guard let poolAddr = try? normalizeAddress(pool.poolOrStateViewAddress) else { return nil }
            return Multicall3Call(target: poolAddr, allowFailure: true, callData: encodeCall(selector: selSlot0))
        case .uniswapV2:
            guard let poolAddr = try? normalizeAddress(pool.poolOrStateViewAddress) else { return nil }
            return Multicall3Call(target: poolAddr, allowFailure: true, callData: encodeCall(selector: selGetReserves))
        case .slipstreamQuoter:
            let amtIn = pool.effectiveInputAmount(forActualBalance: actualBalance)
            guard let quoterAddr = try? normalizeAddress(pool.poolOrStateViewAddress),
                  let tokenInWord = try? encodeAddressWord(pool.tokenInAddress),
                  let tokenOutWord = try? encodeAddressWord(pool.tokenOutAddress),
                  let amountInWord = try? encodeScaledAmountWord(amtIn, decimals: pool.baseDecimals) else { return nil }
            let tsWord = encodeInt24Word(pool.quoterTickSpacing)
            let sqrtLimitWord = encodeUInt64Word(0)
            let data = encodeCall(
                selector: selSlipstreamQuoteExactInputSingle,
                words: [tokenInWord, tokenOutWord, amountInWord, tsWord, sqrtLimitWord]
            )
            return Multicall3Call(target: quoterAddr, allowFailure: true, callData: data)
        case .aerodromeV2Quote:
            let amtIn = pool.effectiveInputAmount(forActualBalance: actualBalance)
            guard let poolAddr = try? normalizeAddress(pool.poolOrStateViewAddress),
                  let amountInWord = try? encodeScaledAmountWord(amtIn, decimals: pool.baseDecimals),
                  let tokenInWord = try? encodeAddressWord(pool.tokenInAddress) else { return nil }
            let data = encodeCall(
                selector: selAeroV2GetAmountOut,
                words: [amountInWord, tokenInWord]
            )
            return Multicall3Call(target: poolAddr, allowFailure: true, callData: data)
        }
    }

    /// Decode base-in-quote USD unit price from the returned hex of `pricePoolCall(for:actualBalance:)`
    static func decodePricePoolUSD(hexResult: String?, pool: OnChainPricePoolConfig, actualBalance: Double? = nil) -> Double? {
        guard let hexResult, let w = try? words(from: hexResult), !w.isEmpty else { return nil }
        switch pool.poolType {
        case .disabled:
            return nil
        case .uniswapV4, .uniswapV3OrCL:
            let sqrtP = decodeUInt256ToDouble(word: w[0]) / pow(2.0, 96.0)
            guard sqrtP > 0 else { return nil }
            let rawP1PerP0 = sqrtP * sqrtP
            if pool.baseIsToken0 {
                // token0 = base, token1 = quote (USDC/USDT)
                let price = rawP1PerP0 * pow(10.0, Double(pool.baseDecimals - pool.quoteDecimals))
                return price.isFinite && price > 0 ? price : nil
            } else {
                // token0 = quote (USDC/USDT), token1 = base
                let denom = rawP1PerP0 * pow(10.0, Double(pool.quoteDecimals - pool.baseDecimals))
                guard denom > 0 else { return nil }
                let price = 1.0 / denom
                return price.isFinite && price > 0 ? price : nil
            }
        case .uniswapV2:
            guard w.count >= 2 else { return nil }
            let r0 = decodeUInt256ToDouble(word: w[0])
            let r1 = decodeUInt256ToDouble(word: w[1])
            guard r0 > 0, r1 > 0 else { return nil }
            if pool.baseIsToken0 {
                let baseAmt = r0 / pow(10.0, Double(pool.baseDecimals))
                let quoteAmt = r1 / pow(10.0, Double(pool.quoteDecimals))
                let price = quoteAmt / baseAmt
                return price.isFinite && price > 0 ? price : nil
            } else {
                let quoteAmt = r0 / pow(10.0, Double(pool.quoteDecimals))
                let baseAmt = r1 / pow(10.0, Double(pool.baseDecimals))
                let price = quoteAmt / baseAmt
                return price.isFinite && price > 0 ? price : nil
            }
        case .slipstreamQuoter, .aerodromeV2Quote:
            let amountOutQuote = decodeUInt256ToDouble(word: w[0]) / pow(10.0, Double(pool.quoteDecimals))
            let inputBase = pool.effectiveInputAmount(forActualBalance: actualBalance)
            guard inputBase > 0, amountOutQuote > 0 else { return nil }
            let unitPrice = amountOutQuote / inputBase
            return unitPrice.isFinite && unitPrice > 0 ? unitPrice : nil
        }
    }
}

/// Pure-Swift Ethereum Keccak-256 (0x01 domain separator, NOT NIST SHA3-256)
enum Keccak256 {
    private static let rc: [UInt64] = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000,
        0x000000000000808b, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
        0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800a, 0x800000008000000a,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008
    ]

    private static let rotc: [UInt64] = [
        1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14,
        27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44
    ]

    private static let piln: [Int] = [
        10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4,
        15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1
    ]

    private static func rotl64(_ x: UInt64, _ y: UInt64) -> UInt64 {
        (x << y) | (x >> (64 - y))
    }

    private static func keccakF1600(_ st: inout [UInt64]) {
        var bc = [UInt64](repeating: 0, count: 5)
        for round in 0..<24 {
            for i in 0..<5 {
                bc[i] = st[i] ^ st[i + 5] ^ st[i + 10] ^ st[i + 15] ^ st[i + 20]
            }
            for i in 0..<5 {
                let t = bc[(i + 4) % 5] ^ rotl64(bc[(i + 1) % 5], 1)
                for j in stride(from: 0, to: 25, by: 5) {
                    st[j + i] ^= t
                }
            }
            var t = st[1]
            for i in 0..<24 {
                let j = piln[i]
                bc[0] = st[j]
                st[j] = rotl64(t, rotc[i])
                t = bc[0]
            }
            for j in stride(from: 0, to: 25, by: 5) {
                for i in 0..<5 { bc[i] = st[j + i] }
                for i in 0..<5 {
                    st[j + i] ^= (~bc[(i + 1) % 5]) & bc[(i + 2) % 5]
                }
            }
            st[0] ^= rc[round]
        }
    }

    static func hash(_ input: [UInt8]) -> [UInt8] {
        let rate = 136
        var state = [UInt64](repeating: 0, count: 25)

        var padded = input
        padded.append(0x01)
        while padded.count % rate != rate - 1 {
            padded.append(0x00)
        }
        padded.append(0x80)

        var offset = 0
        while offset < padded.count {
            for i in 0..<(rate / 8) {
                let base = offset + i * 8
                var lane: UInt64 = 0
                for b in 0..<8 {
                    lane |= UInt64(padded[base + b]) << (UInt64(b) * 8)
                }
                state[i] ^= lane
            }
            keccakF1600(&state)
            offset += rate
        }

        var out = [UInt8](repeating: 0, count: 32)
        for i in 0..<4 {
            let lane = state[i]
            for b in 0..<8 {
                out[i * 8 + b] = UInt8((lane >> (UInt64(b) * 8)) & 0xFF)
            }
        }
        return out
    }
}
