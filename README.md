# ChainBar — macOS 原生状态栏链上数据监控工具

采用 **Rust + [Alloy](https://github.com/alloy-rs/alloy) 静态链接链上核心 (`libchainbar_core.a`) + Swift 6 / SwiftUI / AppKit 原生 macOS UI 壳** 开发的轻量级状态栏工具，**零外部价格 API 联网**，全程通过 **Multicall3** 直连你配置的 EVM JSON-RPC 节点。

## 界面预览

| 状态栏与弹窗 | 主界面总览 |
| :---: | :---: |
| <img src="docs/screenshots/popover.png" width="320" alt="状态栏与弹窗" /> | <img src="docs/screenshots/dashboard.png" width="520" alt="主界面总览" /> |

| ① 仓位与链统一卡片（含数据流向图与节点测速） | ③ 外观与弹窗（状态栏布局 + 独立隐私控制） |
| :---: | :---: |
| <img src="docs/screenshots/rpc-pool.png" width="440" alt="仓位与链配置" /> | <img src="docs/screenshots/appearance.png" width="440" alt="外观与弹窗配置" /> |

## 架构概览（v0.3.0+）

- **Rust + Alloy 链上引擎 (`rust/chainbar-core`)**：使用 `alloy::sol!` 编译期类型安全 ABI 编解码、任意精度 `U256` 数学、Tokio 多线程并发 K-of-N RPC 竞速（获胜即刻取消慢节点）、并行 240-call 分片 `Multicall3.aggregate3`、Aero/Aerodrome 仓位扫描与直连查询、跨链 Slipstream `QuoterV2` / V4 / CL / V2 链上询价，通过 `reqwest-native-tls` 复用 macOS 原生 `Security.framework`（零 OpenSSL 依赖、自动兼容系统代理）。
- **单二进制静态链接**：`libchainbar_core.a` 通过极薄 C FFI（`Sources/CChainBarCore` + `RustCoreBridge.swift`）直接静态编译进单个 `ChainBar.app/Contents/MacOS/ChainBar`，Swift 侧只保留原生 `NSStatusItem` / `NSPopover` / `SwiftUI` 界面与 `config.json` 持久化。

## 核心特性

- **按链三档 Claim Gas 实时估算（慢 / 中 / 快）**：通过 Rust + Alloy 并发调用每条已启用链的 `eth_estimateGas`（针对 Aero `claimEmissions` / 旧版 Aerodrome `getReward` 真实测算 Gas 消耗）、`eth_feeHistory`（近 10 区块 `P10 / P50 / P90` 中位数）、OP Stack L1 数据费（`GasPriceOracle.getL1Fee`）与链上 ETH/USDC 池汇率，在弹窗与总览逐链展示慢/中/快三档美元与 Gwei 成本，独立刷新间隔可配置（默认 2 分钟，支持 30s–10m 或仅手动），实时显示「多久前更新」。
- **配置期扫描 + 运行期零全厂扫描**：点击「扫描链上仓位」仅在配置页执行一次全厂扫描并将勾选的 `(tokenID, pool, gauge)` 持久化锁定到 `config.json`；运行期（启动、轮询、开弹窗、点刷新）直连已锁定仓位发起单次极简 Multicall3，彻底告别重复扫描数百个池子。
- **可视化数据流向图 + 4 分组清晰配置页**：配置页拆分为 **① 仓位与链 → ② 价格来源 → ③ 外观与弹窗 | ④ 通用与策略** 四个独立标签页，顶部置顶实时预览条 + 交互式数据流向图，将「③ 状态栏数值内容」与「④ 弹窗与总览显示（隐私控制）」清晰分离。
- **100% Multicall3 原子聚合查询**：单次 `eth_call` (`0xcA11bde05977b3631167028862bE2a173976CA11`) 同步获取 `blockNumber`、`blockTimestamp`、`chainId`、Aero 质押奖励与链上稳定币池价格（若节点所在链未部署 Multicall3 自动优雅回退）。
- **多链 / 多仓位聚合与精准筛选**：支持在同一监控项中并发聚合 **Ethereum Aero + Base Aerodrome** 等多条链（或不同钱包）的已质押 NFT 仓位，各链独立维护 RPC 节点池与区块水位；内置「扫描已质押仓位」一键扫描 Gauge 内质押 NFT，支持自由勾选单个或多个仓位汇总。
- **跨链纯链上取价 & QuoterV2 真实 Swap 询价（零外部 API）**：支持跨链配置独立 RPC 节点（例如主仓位在 Ethereum，价格直连 Base Aerodrome 深度池），支持 Uniswap V4 / CL 现货池以及 **Aerodrome Slipstream `QuoterV2.quoteExactInputSingle`** / **V2 `getAmountOut`** 真实 Swap 模拟询价，可指定固定询价输入（默认 `1 AERO` 单价）或按当前待领余额 `N` 计算真实滑点价。
- **多 RPC 节点池与竞速策略**：每个监控项支持配置多个 RPC URL（可单独启用/禁用、单点及一键测速），内置 5 种访问模式（随机选 K/N 竞速取最快、全节点竞速、按序主备故障转移、随机单节点、轮询均衡），竞速模式下收到首个有效响应即刻取消其余请求。
- **区块号严格单调递增保护**：默认仅采用 `blockNumber > 本地最新区块` 的返回（本地无记录时视为 `0`），防止延迟极低但卡块的节点抢先返回 `== 本地块号` 并取消其他更新鲜的竞速节点；支持一键重置水位。
- **明确区分的 3 类状态栏告警图标**：
  - 红色三角 `exclamationmark.triangle.fill`：RPC 断开或区块滞后超过 60s
  - 黄色时钟 `clock.badge.exclamationmark.fill`：节点延迟（20–60s）或部分链同步异常
  - 紫色双向区间标 `arrow.left.and.right.circle.fill`：LP 仓位超出价格区间（可在「外观与弹窗」独立开关）
- **状态栏双层上大下小 + 小猫图标 + 自由混搭 + 置顶实时预览**：支持单行、双层上大下小、双层等大、双层上小下大四种布局与上下行独立字号微调，内置原生 SF Symbol 小猫图标 (`cat.fill` / `cat`)；弹窗与总览默认隐藏钱包地址与 NFT ID，所有设置自动原子持久化至 `~/Library/Application Support/ChainBar/config.json`。
- **低资源节能**：后台仅发单次轻量 Multicall3，关闭主界面自动最小化到状态栏并释放视图树内存，系统休眠/显示器熄屏自动暂停轮询。

## 通过 Homebrew 安装

```bash
# 1. 挂载 Tap（Homebrew 7+ 首次需 trust）并安装到 /Applications/ChainBar.app
brew tap ethever/tap
brew trust ethever/tap
brew install --cask ethever/tap/chainbar

# 升级（以后每次只需这一条命令）
brew upgrade --cask chainbar

# 卸载（保留本地配置；加 --zap 可连配置一并删除）
brew uninstall --cask chainbar
```

## 本地源码构建与测试

需安装 Xcode Command Line Tools (Swift 6) 与 Rust 工具链（`rustup` / `cargo`，Rust ≥ 1.91）。

```bash
cargo test --manifest-path rust/chainbar-core/Cargo.toml   # Rust + Alloy 核心单元测试
./build-app.sh --version 0.4.0 --zip                       # 编译 Rust 静态库 + Swift 壳并打包 Release zip + SHA256
./dist/ChainBar.app/Contents/MacOS/ChainBar --self-test
./dist/ChainBar.app/Contents/MacOS/ChainBar --test-base-price
./dist/ChainBar.app/Contents/MacOS/ChainBar --test-gas
./dist/ChainBar.app/Contents/MacOS/ChainBar --once
./dist/ChainBar.app/Contents/MacOS/ChainBar --render-screenshots docs/screenshots
```

### 自动发版（GitHub Actions）

推送 `v*` 标签（如 `git tag v0.4.0 && git push origin v0.4.0`）后，[release.yml](.github/workflows/release.yml) 会在 `macos-15` 上自动运行 `cargo test`、编译 Rust + Swift 混合单二进制、执行 `--self-test` 并发布附带界面截图的 GitHub Release。若在仓库 Secrets 中配置了具有 `ethever/homebrew-tap` 写权限的 `HOMEBREW_TAP_TOKEN`，还会自动更新 Cask 版本号与 `sha256`。

## License

[MIT](LICENSE)
