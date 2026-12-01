# ChainBar — macOS 原生状态栏链上数据监控工具

纯 **Swift 6 + SwiftUI + AppKit (`NSStatusItem` / `NSPopover` / `NSWindow`)** 开发的轻量级 macOS 状态栏工具，零第三方依赖、**零外部价格 API 联网**，全程通过 **Multicall3** 直连你配置的 EVM JSON-RPC 节点。

## 界面预览

| 状态栏与弹窗 | 主界面总览 |
| :---: | :---: |
| <img src="docs/screenshots/popover.png" width="320" alt="状态栏与弹窗" /> | <img src="docs/screenshots/dashboard.png" width="520" alt="主界面总览" /> |

| ① 仓位与链统一卡片（含数据流向图与节点测速） | ③ 状态栏与弹窗外观（上大下小 + 小猫图标） |
| :---: | :---: |
| <img src="docs/screenshots/rpc-pool.png" width="440" alt="仓位与链配置" /> | <img src="docs/screenshots/appearance.png" width="440" alt="状态栏与弹窗外观" /> |

## 核心特性

- **配置期扫描 + 运行期零全厂扫描**：点击「扫描链上仓位」仅在配置页执行一次全厂扫描并将勾选的 `(tokenID, pool, gauge)` 持久化锁定到 `config.json`；运行期（启动、轮询、开弹窗、点刷新）直连已锁定仓位发起单次极简 Multicall3，彻底告别重复扫描数百个池子。
- **可视化数据流向图 + 4 分组清晰配置页**：配置页拆分为 **① 仓位与链 → ② 价格来源 → ③ 状态栏外观 | ④ 通用与策略** 四个独立标签页，顶部置顶实时预览条 + 交互式数据流向图，统一以「链卡片」管理 Ethereum Aero / Base Aero / Base Aerodrome 旧版，底层合约地址与 RPC 节点折叠收纳、一目了然。

- **100% Multicall3 原子聚合查询**：单次 `eth_call` (`0xcA11bde05977b3631167028862bE2a173976CA11`) 同步获取 `blockNumber`、`blockTimestamp`、`chainId`、Aero 质押奖励与链上稳定币池价格（若节点所在链未部署 Multicall3 自动优雅回退）。
- **多链 / 多仓位聚合与精准筛选**：支持在同一监控项中并发聚合 **Ethereum Aero + Base Aerodrome** 等多条链（或不同钱包）的已质押 NFT 仓位，各链独立维护 RPC 节点池与区块水位；内置「扫描已质押仓位」一键扫描 Gauge 内质押 NFT，支持自由勾选单个或多个仓位汇总。
- **跨链纯链上取价 & QuoterV2 真实 Swap 询价（零外部 API）**：支持跨链配置独立 RPC 节点（例如主仓位在 Ethereum，价格直连 Base Aerodrome 深度池），支持 Uniswap V4 / CL 现货池以及 **Aerodrome Slipstream `QuoterV2.quoteExactInputSingle`** / **V2 `getAmountOut`** 真实 Swap 模拟询价，可指定固定询价输入（默认 `1 AERO` 单价）或按当前待领余额 `N` 计算真实滑点价。
- **多 RPC 节点池与竞速策略**：每个监控项支持配置多个 RPC URL（可单独启用/禁用、单点及一键测速），内置 5 种访问模式（随机选 K/N 竞速取最快、全节点竞速、按序主备故障转移、随机单节点、轮询均衡），竞速模式下收到首个有效响应即刻取消其余请求。
- **区块号严格单调递增保护**：默认仅采用 `blockNumber > 本地最新区块` 的返回（本地无记录时视为 `0`），防止延迟极低但卡块的节点抢先返回 `== 本地块号` 并取消其他更新鲜的竞速节点；支持一键重置水位。
- **区块新鲜度状态灯**：根据链上 `blockTimestamp` 与当前本机时间实时显示 `多久前` 与 **完整区块号**（如 `6秒前 · #26513816`）：绿点 `≤ 20s` / 黄点 `20–60s` / 红点 `> 60s` 或异常。
- **状态栏双层上大下小 + 小猫图标 + 自由混搭 + 置顶实时预览**：支持单行、**双层上大下小（AERO 余额大字在上 · USD 小字在下，支持上下行独立字号微调与副行亮度柔化）**、**双层等大**、**双层上小下大** 四种布局，新增原生 SF Symbol **小猫图标 (`cat.fill` / `cat`)**，设置页顶部固定 Sticky 预览条随滚动实时可见；弹窗默认隐藏钱包地址与 NFT ID，所有设置自动原子持久化至 `~/Library/Application Support/ChainBar/config.json`。
- **低资源节能**：后台仅发单次轻量 Multicall3（约 5ms），关闭主界面自动最小化到状态栏并释放视图树内存，系统休眠/显示器熄屏自动暂停轮询。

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

## 本地源码构建与截图生成

```bash
./build-app.sh --version 0.2.1 --zip       # 编译、生成图标并打包 Release zip + SHA256
./dist/ChainBar.app/Contents/MacOS/ChainBar --self-test
./dist/ChainBar.app/Contents/MacOS/ChainBar --test-base-price
./dist/ChainBar.app/Contents/MacOS/ChainBar --once
./dist/ChainBar.app/Contents/MacOS/ChainBar --render-screenshots docs/screenshots
```

### 自动发版（GitHub Actions）

推送 `v*` 标签（如 `git tag v0.2.1 && git push origin v0.2.1`）后，[release.yml](.github/workflows/release.yml) 会在 `macos-15` 上自动编译、执行 `--self-test` 并发布附带界面截图的 GitHub Release。若在仓库 Secrets 中配置了具有 `ethever/homebrew-tap` 写权限的 `HOMEBREW_TAP_TOKEN`，还会自动更新 Cask 版本号与 `sha256`。

## License

[MIT](LICENSE)
