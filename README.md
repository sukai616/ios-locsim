# LocSim

给连接的 iPhone 设置虚拟定位的 macOS 小工具：命令行 `locsim` + 菜单栏 App `LocSim`。底层调用 [go-ios](https://github.com/danielpaulus/go-ios)，支持 iOS 17+（用户态隧道 + LocationSimulation 服务）。

## 功能

- 在地图上选点或输入经纬度，把 iPhone 定位到指定位置
- 一键恢复真实位置
- 记住上一次的虚拟定位位置，下次打开 App 自动带出
- 收藏常用位置
- 命令行同样可用，适合脚本调用

## 环境要求

- macOS 13 及以上，已安装 Xcode 命令行工具
- 已安装 Rust（`cargo`）
- 已安装 go-ios：`go install github.com/danielpaulus/go-ios@latest`，并确保在 `PATH` 或 `~/go/bin` 中
- iPhone 通过数据线连接并信任这台电脑，已开启开发者模式

## 构建

```bash
# 编译 Rust 命令行和 Swift 界面，打包出 macos/LocSim.app
./macos/build.sh

# 安装到 /Applications（先删掉旧版本，避免嵌套）
rm -rf /Applications/LocSim.app
cp -R macos/LocSim.app /Applications/LocSim.app
```

## 命令行用法

```bash
locsim devices                           # 列出已连接的设备
locsim set 34.367014 108.858294          # 前台设置并保持会话，Ctrl+C 结束
locsim set 34.367014 108.858294 --detach # 后台保持会话，命令立即返回
locsim set 34.368545 108.853675 --wgs84  # 按设备坐标（WGS-84）直接下发，不做换算
locsim clear                             # 清除虚拟定位，恢复真实位置
locsim status                            # 查看隧道和当前定位状态
locsim tunnel --udid <UDID>              # 把隧道切到指定手机并启动
locsim stop                              # 停止隧道和定位会话
```

选项：`--udid <UDID>` 指定设备（只连一台时可省略；连接多台设备时必须指定）；`--wgs84` 不做坐标换算。环境变量 `GO_IOS_BIN` 可指定 go-ios 路径。

### 多设备与隧道

隧道只跟当前选中的那台手机走：App 里点击左侧的手机列表切换设备时，会自动执行 `locsim tunnel --udid <新设备>`。切机时会先让原手机正在进行的定位会话优雅停止（恢复真实位置），再停掉其它隧道进程释放默认端口 60105，然后为选中手机建立隧道（约 3 秒）。因此不会同时给两台手机下发定位。

### 坐标说明（中国大陆）

苹果地图、高德地图在中国大陆使用 **GCJ-02** 坐标，iPhone 的定位服务使用 **WGS-84**，两者相差约 300～600 米。

- `locsim set` 和 App 的输入默认按**地图坐标**理解：中国大陆范围内自动换算成 WGS-84 再下发，中国大陆以外原样下发。
- `locsim status` 输出的「定位中: <udid> <纬度> <经度>」同样是地图坐标（由状态文件里的设备坐标换算而来）。
- 已经拿到 WGS-84 坐标（例如 GPS 原始数据）时，用 `--wgs84` 跳过换算。

## 测试

```bash
# Rust 命令行单元测试
cargo test --release

# Swift 刷新逻辑单元测试
./macos/test.sh
```

## 已知限制

- 只有 go-ios 收到 SIGINT 并正常执行 `stopLocationSimulation` 才会恢复真实位置；进程被强杀不会自动恢复，需要再执行一次 `locsim clear`。
- 状态记录在 `~/.locsim/state.txt`（保存的是设备坐标 WGS-84），App 数据在 `~/Library/Application Support/LocSim/`（保存地图坐标 GCJ-02）。

## 许可

[MIT](LICENSE)
