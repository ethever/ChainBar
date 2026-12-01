import Foundation

enum NetworkTransport {
    /// Single lightweight shared URLSession reused across all RPC calls (no external APIs, zero cache/cookie overhead).
    static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 45
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()
}

enum RPCError: LocalizedError, Sendable {
    case invalidURL(String)
    case httpError(Int, String)
    case rpcFailure(Int, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let s): return "无效的 RPC 节点地址：\(s)"
        case .httpError(let code, let body): return "节点 HTTP 错误 (\(code))：\(body.prefix(120))"
        case .rpcFailure(let code, let msg): return "节点 RPC 错误 (\(code))：\(msg)"
        case .invalidResponse(let detail): return "无法解析节点响应：\(detail)"
        }
    }
}

struct EthCallRequest: Sendable {
    let to: String
    let data: String
    let blockTag: String

    init(to: String, data: String, blockTag: String = "latest") {
        self.to = to
        self.data = data
        self.blockTag = blockTag
    }
}

struct ChainHeadInfo: Sendable {
    let blockNumber: UInt64
    let blockTimestamp: TimeInterval
    let chainID: UInt64
    let usedMulticall3: Bool
}

struct EthereumRPC: Sendable {
    let url: URL
    let multicall3Address: String
    let timeout: TimeInterval

    init(
        urlString: String,
        multicall3Address: String = MonitorItemConfig.canonicalMulticall3,
        timeout: TimeInterval = 10
    ) throws {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https") else {
            throw RPCError.invalidURL(urlString)
        }
        self.url = url
        self.multicall3Address = (try? ABICodec.normalizeAddress(multicall3Address)) ?? MonitorItemConfig.canonicalMulticall3
        self.timeout = timeout
    }

    // MARK: - Multicall3 (Single atomic eth_call!)

    /// Executes all calls in a single atomic Multicall3.aggregate3 eth_call (chunked in parallel if > chunkSize).
    /// Also prepends blockNumber, blockTimestamp, and chainId!
    func multicall3WithHead(
        _ calls: [Multicall3Call],
        blockTag: String = "latest",
        chunkSize: Int = 240
    ) async throws -> (head: ChainHeadInfo, results: [String?]) {
        let headCalls: [Multicall3Call] = [
            Multicall3Call(target: multicall3Address, allowFailure: true, callData: ABICodec.encodeCall(selector: ABICodec.selGetBlockNumber)),
            Multicall3Call(target: multicall3Address, allowFailure: true, callData: ABICodec.encodeCall(selector: ABICodec.selGetCurrentBlockTimestamp)),
            Multicall3Call(target: multicall3Address, allowFailure: true, callData: ABICodec.encodeCall(selector: ABICodec.selGetChainId))
        ]

        do {
            let combined = headCalls + calls
            let raw = try await multicall3Raw(combined, blockTag: blockTag, chunkSize: chunkSize)
            guard raw.count == combined.count,
                  let bnHex = raw[0], let tsHex = raw[1], let cidHex = raw[2],
                  let bnWord = try? ABICodec.words(from: bnHex).first,
                  let tsWord = try? ABICodec.words(from: tsHex).first,
                  let cidWord = try? ABICodec.words(from: cidHex).first else {
                throw RPCError.invalidResponse("Multicall3 head decode failed")
            }
            let head = ChainHeadInfo(
                blockNumber: ABICodec.decodeUInt64(word: bnWord),
                blockTimestamp: TimeInterval(ABICodec.decodeUInt64(word: tsWord)),
                chainID: ABICodec.decodeUInt64(word: cidWord),
                usedMulticall3: true
            )
            return (head, Array(raw.dropFirst(3)))
        } catch {
            // Graceful fallback for chains without Multicall3 deployed
            let head = try await fetchHeadFallback(blockTag: blockTag)
            let batchCalls = calls.map { EthCallRequest(to: $0.target, data: $0.callData, blockTag: blockTag) }
            let res = try await batchEthCall(batchCalls)
            return (head, res)
        }
    }

    func multicall3(
        _ calls: [Multicall3Call],
        blockTag: String = "latest",
        chunkSize: Int = 240
    ) async throws -> [String?] {
        guard !calls.isEmpty else { return [] }
        do {
            return try await multicall3Raw(calls, blockTag: blockTag, chunkSize: chunkSize)
        } catch {
            let batchCalls = calls.map { EthCallRequest(to: $0.target, data: $0.callData, blockTag: blockTag) }
            return try await batchEthCall(batchCalls)
        }
    }

    private func multicall3Raw(
        _ calls: [Multicall3Call],
        blockTag: String,
        chunkSize: Int
    ) async throws -> [String?] {
        var chunks: [[Multicall3Call]] = []
        var start = 0
        while start < calls.count {
            let end = min(start + chunkSize, calls.count)
            chunks.append(Array(calls[start..<end]))
            start = end
        }
        guard !chunks.isEmpty else { return [] }

        if chunks.count == 1 {
            return try await executeSingleMulticall3Chunk(chunks[0], blockTag: blockTag)
        }

        // Execute chunks concurrently in bounded waves of 4 so large factories (700–4000 pools)
        // complete in ~1–2s without overwhelming public RPC rate limits.
        var resultsByChunk = [[String?]](repeating: [], count: chunks.count)
        let maxConcurrency = 4
        var waveStart = 0
        while waveStart < chunks.count {
            let waveEnd = min(waveStart + maxConcurrency, chunks.count)
            try await withThrowingTaskGroup(of: (Int, [String?]).self) { group in
                for idx in waveStart..<waveEnd {
                    let slice = chunks[idx]
                    group.addTask {
                        let res = try await self.executeSingleMulticall3Chunk(slice, blockTag: blockTag)
                        return (idx, res)
                    }
                }
                for try await (idx, res) in group {
                    resultsByChunk[idx] = res
                }
            }
            waveStart = waveEnd
        }

        var out: [String?] = []
        out.reserveCapacity(calls.count)
        for chunkRes in resultsByChunk {
            out.append(contentsOf: chunkRes)
        }
        return out
    }

    private func executeSingleMulticall3Chunk(_ slice: [Multicall3Call], blockTag: String) async throws -> [String?] {
        let calldata = try ABICodec.encodeAggregate3(slice)
        let hexRes = try await ethCall(EthCallRequest(to: multicall3Address, data: calldata, blockTag: blockTag))
        let decoded = try ABICodec.decodeAggregate3(hexResult: hexRes)
        guard decoded.count == slice.count else {
            throw RPCError.invalidResponse("Multicall3 returned \(decoded.count) items, expected \(slice.count)")
        }
        return decoded.map { $0.success ? $0.returnData : nil }
    }

    // MARK: - Basic RPC methods & fallback

    func fetchHeadFallback(blockTag: String = "latest") async throws -> ChainHeadInfo {
        async let cidTask = chainID()
        async let blkTask = blockHeader(blockTag: blockTag)
        let (cid, blk) = try await (cidTask, blkTask)
        return ChainHeadInfo(
            blockNumber: blk.number,
            blockTimestamp: TimeInterval(blk.timestamp),
            chainID: cid,
            usedMulticall3: false
        )
    }

    func chainID() async throws -> UInt64 {
        let hex: String = try await sendSingle(method: "eth_chainId", params: [])
        return parseHexUInt64(hex)
    }

    func blockHeader(blockTag: String) async throws -> (number: UInt64, timestamp: UInt64) {
        let raw = try await sendSingleRaw(method: "eth_getBlockByNumber", params: [blockTag, false])
        guard let dict = raw as? [String: Any],
              let numHex = dict["number"] as? String,
              let tsHex = dict["timestamp"] as? String else {
            throw RPCError.invalidResponse("missing block header fields")
        }
        return (parseHexUInt64(numHex), parseHexUInt64(tsHex))
    }

    func getBalance(address: String, blockTag: String = "latest") async throws -> String {
        let norm = try ABICodec.normalizeAddress(address)
        return try await sendSingle(method: "eth_getBalance", params: [norm, blockTag])
    }

    func ethCall(_ call: EthCallRequest) async throws -> String {
        let callObj: [String: String] = ["to": call.to, "data": call.data]
        return try await sendSingle(method: "eth_call", params: [callObj, call.blockTag])
    }

    func batchEthCall(_ calls: [EthCallRequest], chunkSize: Int = 40) async throws -> [String?] {
        guard !calls.isEmpty else { return [] }
        var results: [String?] = []
        results.reserveCapacity(calls.count)

        var start = 0
        while start < calls.count {
            let end = min(start + chunkSize, calls.count)
            let slice = Array(calls[start..<end])
            let chunkResults = try await executeBatchChunk(slice)
            results.append(contentsOf: chunkResults)
            start = end
        }
        return results
    }

    // MARK: - Private transport

    private func sendSingle(method: String, params: [Any]) async throws -> String {
        let raw = try await sendSingleRaw(method: method, params: params)
        guard let str = raw as? String else {
            throw RPCError.invalidResponse("expected string result for \(method)")
        }
        return str
    }

    private func sendSingleRaw(method: String, params: [Any]) async throws -> Any {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params
        ]
        let data = try await postJSON(payload)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RPCError.invalidResponse("non-object JSON")
        }
        if let err = obj["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? -1
            let msg = err["message"] as? String ?? "unknown error"
            throw RPCError.rpcFailure(code, msg)
        }
        guard let result = obj["result"] else {
            throw RPCError.invalidResponse("missing result for \(method)")
        }
        return result
    }

    private func executeBatchChunk(_ calls: [EthCallRequest]) async throws -> [String?] {
        let payload: [[String: Any]] = calls.enumerated().map { idx, c in
            [
                "jsonrpc": "2.0",
                "id": idx,
                "method": "eth_call",
                "params": [["to": c.to, "data": c.data], c.blockTag]
            ]
        }
        let data = try await postJSON(payload)
        let parsed = try JSONSerialization.jsonObject(with: data)
        if let errObj = parsed as? [String: Any], let err = errObj["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? -1
            let msg = err["message"] as? String ?? "batch error"
            throw RPCError.rpcFailure(code, msg)
        }
        guard let arr = parsed as? [[String: Any]] else {
            throw RPCError.invalidResponse("expected batch JSON array")
        }
        var out = [String?](repeating: nil, count: calls.count)
        for item in arr {
            guard let id = item["id"] as? Int, id >= 0, id < calls.count else { continue }
            if item["error"] != nil {
                out[id] = nil
            } else if let res = item["result"] as? String, res != "0x" {
                out[id] = res
            } else {
                out[id] = nil
            }
        }
        return out
    }

    private func postJSON(_ object: Any) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("ChainBar/1.0", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: object)

        let (data, resp) = try await NetworkTransport.sharedSession.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw RPCError.httpError(http.statusCode, body)
        }
        return data
    }

    private func parseHexUInt64(_ hex: String) -> UInt64 {
        UInt64(ABICodec.cleanHex(hex), radix: 16) ?? 0
    }
}
