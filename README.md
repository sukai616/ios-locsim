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
locsim set 34.3706 108.8596              # 前台设置并保持会话，Ctrl+C 结束
locsim set 34.3706 108.8596 --detach     # 后台保持会话，命令立即返回
locsim clear                             # 清除虚拟定位，恢复真实位置
locsim status                            # 查看隧道和当前定位状态
locsim stop                              # 停止隧道和定位会话
```

选项：`--udid <UDID>` 指定设备（只连一台时可省略）。环境变量 `GO_IOS_BIN` 可指定 go-ios 路径。

## 测试

```bash
# Rust 命令行单元测试
cargo test --release

# Swift 刷新逻辑单元测试
./macos/test.sh
```

## 已知限制

- 只有 go-ios 收到 SIGINT 并正常执行 `stopLocationSimulation` 才会恢复真实位置；进程被强杀不会自动恢复，需要再执行一次 `locsim clear`。
- 状态记录在 `~/.locsim/state.txt`，App 数据在 `~/Library/Application Support/LocSim/`。

## 许可

仓库未附带许可证文件；如需在他人项目中复用代码，请先联系作者。
