// locsim：iOS 虚拟定位命令行工具，底层调用 go-ios。
// 支持 iOS 17+：自动启动 go-ios 的用户态隧道，再通过 LocationSimulation 服务下发坐标。

use std::env;
use std::fs::{self, OpenOptions};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

const TUNNEL_WAIT: Duration = Duration::from_secs(20);

// 前台模式下捕获 Ctrl+C，转发给 go-ios 让它执行 stopLocationSimulation
static INTERRUPTED: AtomicBool = AtomicBool::new(false);
extern "C" {
    fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
}
extern "C" fn on_sigint(_sig: i32) {
    INTERRUPTED.store(true, Ordering::SeqCst);
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help" | "help") {
        print_help();
        return;
    }
    let code = match args[0].as_str() {
        "devices" | "list" => cmd_devices(),
        "set" => cmd_set(&args[1..]),
        "clear" | "reset" => cmd_clear(&args[1..]),
        "status" => cmd_status(),
        "tunnel" => cmd_tunnel(&args[1..]),
        "stop" => cmd_stop(),
        other => {
            eprintln!("未知命令: {other}\n");
            print_help();
            2
        }
    };
    std::process::exit(code);
}

fn print_help() {
    println!(
        "locsim — 给连接的 iPhone 设置虚拟定位（基于 go-ios）

用法:
  locsim devices                     列出已连接的设备
  locsim set <纬度> <经度> [选项]    设置虚拟定位并保持会话（Ctrl+C 结束）
  locsim clear [选项]                清除虚拟定位，恢复真实位置
  locsim status                      查看隧道状态和当前定位
  locsim tunnel [选项]               把隧道切到指定手机并确保其已启动
  locsim stop                        停止隧道进程

选项:
  --udid <UDID>   指定设备（只连了一台时可省略）
  --detach        下发后在后台保持会话，命令立即返回
  --wgs84         坐标按设备坐标（WGS-84）直接下发，不做 GCJ-02 换算
  -h, --help      显示帮助

坐标说明:
  set 的经纬度默认按地图坐标理解：中国大陆为 GCJ-02（高德、苹果地图中国区），
  下发前自动换算成设备使用的 WGS-84；中国大陆以外不做换算。
  status 输出的「定位中: <udid> <纬度> <经度>」同样是地图坐标。

示例:
  locsim tunnel --udid 00008020-001608260198003A
  locsim set 34.367014 108.858294
  locsim set 34.367014 108.858294 --udid 00008020-001608260198003A
  locsim set 34.368544 108.853674 --wgs84
  locsim clear

环境变量:
  GO_IOS_BIN      go-ios 可执行文件路径（默认在 PATH 和 ~/go/bin 中查找）"
    );
}

fn go_ios_bin() -> Result<PathBuf, String> {
    if let Ok(p) = env::var("GO_IOS_BIN") {
        return Ok(PathBuf::from(p));
    }
    if let Ok(path) = env::var("PATH") {
        for dir in env::split_paths(&path) {
            let c = dir.join("go-ios");
            if c.is_file() {
                return Ok(c);
            }
        }
    }
    if let Ok(home) = env::var("HOME") {
        let c = PathBuf::from(home).join("go/bin/go-ios");
        if c.is_file() {
            return Ok(c);
        }
    }
    Err("找不到 go-ios，请先安装（go install github.com/danielpaulus/go-ios@latest）或设置 GO_IOS_BIN".into())
}

fn is_dash_arg(s: &str) -> bool {
    s.starts_with("--")
}

/// 命令行选项
#[derive(Debug, PartialEq)]
struct Opts {
    udid: Option<String>,
    detach: bool,
    /// 输入坐标已经是设备坐标（WGS-84），不做 GCJ-02 换算
    wgs84: bool,
}

/// 解析 --udid、--detach、--wgs84
fn parse_opts(args: &[String]) -> Result<Opts, String> {
    let mut o = Opts { udid: None, detach: false, wgs84: false };
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--udid" => {
                i += 1;
                o.udid = Some(args.get(i).ok_or("--udid 需要一个参数")?.clone());
            }
            "--detach" => o.detach = true,
            "--wgs84" => o.wgs84 = true,
            other => return Err(format!("未知选项: {other}")),
        }
        i += 1;
    }
    Ok(o)
}

// MARK: - 坐标转换（GCJ-02 / WGS-84）
//
// 苹果地图、高德地图在中国大陆使用 GCJ-02 坐标，而 iPhone 的定位服务（go-ios 下发的坐标）
// 使用 WGS-84。两者在大陆相差约 300~600 米，所以命令行默认把输入当作地图坐标（GCJ-02），
// 下发前换算成 WGS-84；中国大陆以外不做偏移。算法与 App 的 CoordinateTransform.swift 一致。

const GCJ_A: f64 = 6378245.0;
const GCJ_EE: f64 = 0.00669342162296594323;

/// 是否在中国大陆范围之外（范围外不做偏移）
fn out_of_china(lat: f64, lon: f64) -> bool {
    lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271
}

fn transform_lat(x: f64, y: f64) -> f64 {
    let mut r = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * x.abs().sqrt();
    r += (20.0 * (6.0 * x * std::f64::consts::PI).sin() + 20.0 * (2.0 * x * std::f64::consts::PI).sin()) * 2.0 / 3.0;
    r += (20.0 * (y * std::f64::consts::PI).sin() + 40.0 * (y / 3.0 * std::f64::consts::PI).sin()) * 2.0 / 3.0;
    r += (160.0 * (y / 12.0 * std::f64::consts::PI).sin() + 320.0 * (y * std::f64::consts::PI / 30.0).sin()) * 2.0 / 3.0;
    r
}

fn transform_lon(x: f64, y: f64) -> f64 {
    let mut r = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * x.abs().sqrt();
    r += (20.0 * (6.0 * x * std::f64::consts::PI).sin() + 20.0 * (2.0 * x * std::f64::consts::PI).sin()) * 2.0 / 3.0;
    r += (20.0 * (x * std::f64::consts::PI).sin() + 40.0 * (x / 3.0 * std::f64::consts::PI).sin()) * 2.0 / 3.0;
    r += (150.0 * (x / 12.0 * std::f64::consts::PI).sin() + 300.0 * (x / 30.0 * std::f64::consts::PI).sin()) * 2.0 / 3.0;
    r
}

/// WGS-84 → GCJ-02（设备坐标 → 大陆地图坐标）
fn wgs84_to_gcj02(lat: f64, lon: f64) -> (f64, f64) {
    if out_of_china(lat, lon) {
        return (lat, lon);
    }
    let mut dlat = transform_lat(lon - 105.0, lat - 35.0);
    let mut dlon = transform_lon(lon - 105.0, lat - 35.0);
    let rad_lat = lat / 180.0 * std::f64::consts::PI;
    let mut magic = rad_lat.sin();
    magic = 1.0 - GCJ_EE * magic * magic;
    let sqrt_magic = magic.sqrt();
    dlat = (dlat * 180.0) / ((GCJ_A * (1.0 - GCJ_EE)) / (magic * sqrt_magic) * std::f64::consts::PI);
    dlon = (dlon * 180.0) / (GCJ_A / sqrt_magic * rad_lat.cos() * std::f64::consts::PI);
    (lat + dlat, lon + dlon)
}

/// GCJ-02 → WGS-84（大陆地图坐标 → 设备坐标）
/// 没有精确的解析逆变换，用迭代法逼近：反复用正向变换修正差值，直到误差小于 1e-12 度（约 0.1 毫米）
fn gcj02_to_wgs84(lat: f64, lon: f64) -> (f64, f64) {
    if out_of_china(lat, lon) {
        return (lat, lon);
    }
    let (mut wlat, mut wlon) = (lat, lon);
    for _ in 0..30 {
        let (glat, glon) = wgs84_to_gcj02(wlat, wlon);
        let dlat = glat - lat;
        let dlon = glon - lon;
        wlat -= dlat;
        wlon -= dlon;
        if dlat.abs() < 1e-12 && dlon.abs() < 1e-12 {
            break;
        }
    }
    (wlat, wlon)
}

/// 保留 6 位小数（约 0.1 米），避免下发和显示时出现一长串浮点尾数
fn round6(v: f64) -> f64 {
    (v * 1e6).round() / 1e6
}

/// 把用户输入的坐标换算成下发给设备的坐标（WGS-84）。
/// 默认输入是地图坐标（大陆为 GCJ-02）；wgs84 为 true 或在中国大陆以外时原样返回。
fn device_coords(lat: f64, lon: f64, wgs84: bool) -> (f64, f64) {
    if wgs84 {
        return (lat, lon);
    }
    let (a, b) = gcj02_to_wgs84(lat, lon);
    (round6(a), round6(b))
}

/// 执行 go-ios 短命令并限时返回：超时直接杀掉子进程，避免设备无响应时把状态刷新/隧道检查拖死
fn run_quiet(bin: &Path, args: &[&str]) -> Result<String, String> {
    run_quiet_timeout(bin, args, Duration::from_secs(8))
}

fn run_quiet_timeout(bin: &Path, args: &[&str], timeout: Duration) -> Result<String, String> {
    let mut child = Command::new(bin)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("执行 go-ios 失败: {e}"))?;
    let start = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(st)) => {
                // 进程已退出，读取剩余标准输出
                use std::io::Read;
                let mut s = String::new();
                if let Some(mut out) = child.stdout.take() {
                    let _ = out.read_to_string(&mut s);
                }
                if st.success() {
                    return Ok(s);
                }
                return Err(format!("go-ios {} 失败（退出码 {:?}）", args.join(" "), st.code()));
            }
            Ok(None) => {
                if start.elapsed() >= timeout {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(format!("go-ios {} 超时（{} 秒）", args.join(" "), timeout.as_secs()));
                }
                thread::sleep(Duration::from_millis(50));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("等待 go-ios 失败: {e}"));
            }
        }
    }
}

fn list_udids(bin: &Path) -> Result<Vec<String>, String> {
    let out = run_quiet(bin, &["list"])?;
    let mut v: Vec<String> = Vec::new();
    let rest = out.as_str();
    while let Some(p) = rest.find("\"deviceList\":[") {
        let after = &rest[p + 14..];
        let Some(end) = after.find(']') else { break };
        for part in after[..end].split(',') {
            let id = part.trim().trim_matches('"');
            if !id.is_empty() && !v.contains(&id.to_string()) {
                v.push(id.to_string());
            }
        }
        break;
    }
    if v.is_empty() {
        return Err("没有找到已连接的设备，请用数据线连接 iPhone 并信任这台电脑".into());
    }
    Ok(v)
}

fn pick_udid(bin: &Path, udid: Option<String>) -> Result<String, String> {
    let ids = list_udids(bin)?;
    match udid {
        Some(u) => {
            if ids.contains(&u) {
                Ok(u)
            } else {
                Err(format!("设备 {u} 未连接。当前已连接: {}", ids.join(", ")))
            }
        }
        None => {
            if ids.len() == 1 {
                Ok(ids.into_iter().next().unwrap())
            } else {
                Err(format!(
                    "连接了多台设备，请用 --udid 指定: {}",
                    ids.join(", ")
                ))
            }
        }
    }
}

fn cmd_devices() -> i32 {
    let bin = match go_ios_bin() {
        Ok(b) => b,
        Err(e) => return fail(&e),
    };
    let ids = match list_udids(&bin) {
        Ok(v) => v,
        Err(e) => return fail(&e),
    };
    println!("{:<26} {:<16} {:<16} {}", "UDID", "名称", "型号", "系统版本");
    for id in ids {
        // info 限时 4 秒：某台手机无响应时也不阻塞其它手机的显示
        let info = run_quiet_timeout(&bin, &["info", &format!("--udid={id}")], Duration::from_secs(4)).unwrap_or_default();
        println!(
            "{:<26} {:<16} {:<16} {}",
            id,
            json_str(&info, "DeviceName").unwrap_or_else(|| "?".into()),
            json_str(&info, "ProductType").unwrap_or_else(|| "?".into()),
            json_str(&info, "ProductVersion").unwrap_or_else(|| "?".into()),
        );
    }
    0
}

/// 从 go-ios 输出的单行 JSON 中取字符串字段
fn json_str(json: &str, key: &str) -> Option<String> {
    let pat = format!("\"{key}\":\"");
    let p = json.find(&pat)?;
    let rest = &json[p + pat.len()..];
    let end = rest.find('"')?;
    Some(rest[..end].to_string())
}

/// 返回已建立隧道的设备列表（udid），查的是默认 tunnel-info 端口（60105）
fn active_tunnels(bin: &Path) -> Vec<String> {
    let out = run_quiet_timeout(bin, &["tunnel", "ls"], Duration::from_secs(4)).unwrap_or_default();
    parse_tunnel_list(&out)
}

/// 从 `tunnel ls` 输出里提取 udid 列表
fn parse_tunnel_list(out: &str) -> Vec<String> {
    let mut v = Vec::new();
    for part in out.split("\"udid\":\"").skip(1) {
        if let Some(end) = part.find('"') {
            v.push(part[..end].to_string());
        }
    }
    v
}

/// 正在运行的 go-ios tunnel start 进程：(pid, --udid 指定的设备或 None)。
/// 只列出可执行文件为 bin 的进程，避免误伤用户手动用其它 go-ios 启动的隧道。
fn tunnel_agents(bin: &Path) -> Vec<(i32, Option<String>)> {
    let exe_path = bin.to_string_lossy();
    let mut v = Vec::new();
    if let Ok(o) = Command::new("ps").args(["-axo", "pid=,command="]).output() {
        let s = String::from_utf8_lossy(&o.stdout);
        for line in s.lines() {
            let mut parts = line.trim_start().split_whitespace();
            let Some(pid) = parts.next().and_then(|p| p.parse::<i32>().ok()) else {
                continue;
            };
            let exe = parts.next().unwrap_or("");
            let sub = parts.next().unwrap_or("");
            let mode = parts.next().unwrap_or("");
            if exe != exe_path.as_ref() || sub != "tunnel" || mode != "start" {
                continue;
            }
            let udid = line
                .split("--udid=")
                .nth(1)
                .and_then(|rest| rest.split_whitespace().next())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string());
            v.push((pid, udid));
        }
    }
    v
}

/// 停止非目标设备的隧道 agent（以及不带 --udid 的全局隧道 agent），释放它们占用的 60105 端口。
/// 先发 SIGINT 让它们关闭用户态网络，超时未退再 SIGKILL。
fn stop_other_tunnel_agents(bin: &Path, udid: &str) {
    let others: Vec<i32> = tunnel_agents(bin)
        .into_iter()
        .filter(|(_, u)| u.as_deref() != Some(udid))
        .map(|(pid, _)| pid)
        .collect();
    if others.is_empty() {
        return;
    }
    send_signal("-INT", &others);
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(3) {
        let alive = alive_among(&others);
        if alive.is_empty() {
            return;
        }
        thread::sleep(Duration::from_millis(100));
    }
    let alive = alive_among(&others);
    if !alive.is_empty() {
        send_signal("-9", &alive);
        thread::sleep(Duration::from_millis(200));
    }
}

/// 在 pid 列表里筛出当前仍存活的进程（用 kill -0 判断，不依赖 ps 命令行格式）
fn alive_among(pids: &[i32]) -> Vec<i32> {
    pids.iter()
        .copied()
        .filter(|p| {
            Command::new("/bin/kill")
                .args(["-0", &p.to_string()])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
        })
        .collect()
}

fn spawn_tunnel_agent(bin: &Path, udid: &str, dir: &Path) -> std::io::Result<std::process::Child> {
    let log_path = dir.join("tunnel.log");
    let log = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)?;
    let log2 = log.try_clone()?;
    Command::new(bin)
        .args(["tunnel", "start", "--userspace", &format!("--udid={udid}")])
        .stdin(Stdio::null())
        .stdout(log)
        .stderr(log2)
        .process_group(0) // 脱离当前进程组，终端关闭后仍可继续运行
        .current_dir(dir) // go-ios 会把 selfIdentity.plist 写到当前目录，固定放在 ~/.locsim
        .spawn()
}

/// 找出可执行文件为 bin 的、正在运行的 go-ios setlocation 会话的 udid（去重）
fn all_session_udids(bin: &Path) -> Vec<String> {
    let exe_path = bin.to_string_lossy();
    let mut v = Vec::new();
    if let Ok(o) = Command::new("ps").args(["-axo", "pid=,command="]).output() {
        let s = String::from_utf8_lossy(&o.stdout);
        for line in s.lines() {
            let mut parts = line.trim_start().split_whitespace();
            let _pid = parts.next();
            let exe = parts.next().unwrap_or("");
            let sub = parts.next().unwrap_or("");
            if exe != exe_path.as_ref() || sub != "setlocation" {
                continue;
            }
            if let Some(rest) = line.split("--udid=").nth(1) {
                if let Some(u) = rest.split_whitespace().next() {
                    if !u.is_empty() && !v.contains(&u.to_string()) {
                        v.push(u.to_string());
                    }
                }
            }
        }
    }
    v
}

/// 切走其他设备的隧道前，先把它们正在运行的定位会话优雅停掉（让它们恢复真实位置）。
/// 隧道一旦停掉，旧手机的会话再发 SIGINT 也无法执行 stopLocationSimulation 了。
fn stop_other_sessions(bin: &Path, udid: &str, dir: &Path) {
    for other in all_session_udids(bin) {
        if other == udid {
            continue;
        }
        if interrupt_sessions_in(&other, dir) == InterruptResult::Stopped {
            // 旧手机已恢复真实位置；若状态记录里写的正是它，清掉以免误报
            if let Some((su, _, _)) = read_state_in(dir) {
                if su == other {
                    clear_state_in(dir);
                }
            }
        }
    }
}

/// 确保只有目标设备这台手机的隧道在运行：
/// 1. 先停掉其他手机正在进行的定位会话，再停掉其他设备的隧道 agent（它们会占住默认 60105 端口）；
/// 2. 若目标设备隧道还没建立，则拉起该设备的 go-ios tunnel start --userspace；
/// 3. 若目标设备的 agent 刚退出（例如旧进程刚释放端口前重启），在等待窗口内自动重拉。
fn ensure_tunnel(bin: &Path, udid: &str) -> Result<(), String> {
    ensure_tunnel_in(bin, udid, &data_dir(), TUNNEL_WAIT)
}

fn ensure_tunnel_in(bin: &Path, udid: &str, dir: &Path, wait: Duration) -> Result<(), String> {
    let up = active_tunnels(bin);
    let has_agent = tunnel_agents(bin).iter().any(|(_, u)| u.as_deref() == Some(udid));
    if up.iter().any(|u| u == udid) && has_agent {
        // 目标隧道已经在运行；顺手收掉其它残留的其他设备隧道会话和 agent
        stop_other_sessions(bin, udid, dir);
        stop_other_tunnel_agents(bin, udid);
        return Ok(());
    }
    stop_other_sessions(bin, udid, dir);
    stop_other_tunnel_agents(bin, udid);
    fs::create_dir_all(dir).map_err(|e| format!("创建日志目录失败: {e}"))?;
    let log_path = dir.join("tunnel.log");

    let mut starts = 0;
    let mut last_spawn: Option<Instant> = None;
    let start = Instant::now();
    while start.elapsed() < wait {
        let agents_for_udid = tunnel_agents(bin)
            .into_iter()
            .filter(|(_, u)| u.as_deref() == Some(udid))
            .count();
        if active_tunnels(bin).iter().any(|u| u == udid) {
            return Ok(());
        }
        // 没有在跑的 agent，或刚拉起的 agent 立即退出（例如端口未释放），隔 1.5 秒重拉，最多 3 次
        let should_spawn = if agents_for_udid == 0 {
            match last_spawn {
                None => true,
                Some(t) => t.elapsed() >= Duration::from_millis(1500),
            }
        } else {
            false
        };
        if should_spawn && starts < 3 {
            spawn_tunnel_agent(bin, udid, dir).map_err(|e| format!("启动 go-ios 隧道失败: {e}"))?;
            starts += 1;
            last_spawn = Some(Instant::now());
        }
        thread::sleep(Duration::from_millis(500));
    }
    Err(format!(
        "等待隧道超时（{} 秒）。请确认手机已解锁、已信任本电脑、已开启开发者模式，日志见 {}",
        wait.as_secs(),
        log_path.display()
    ))
}

fn cmd_tunnel(args: &[String]) -> i32 {
    let opts = match parse_opts(args) {
        Ok(v) => v,
        Err(e) => return fail(&e),
    };
    let bin = match go_ios_bin() {
        Ok(b) => b,
        Err(e) => return fail(&e),
    };
    let udid = match pick_udid(&bin, opts.udid) {
        Ok(u) => u,
        Err(e) => return fail(&e),
    };
    match ensure_tunnel(&bin, &udid) {
        Ok(()) => {
            println!("隧道已就绪：设备 {udid}");
            0
        }
        Err(e) => fail(&e),
    }
}

fn cmd_set(args: &[String]) -> i32 {
    let mut pos = Vec::new();
    let mut opt_args = Vec::new();
    let mut i = 0;
    // 先取出位置参数（纬度、经度），其余交给选项解析
    while i < args.len() {
        if is_dash_arg(&args[i]) {
            opt_args.push(args[i].clone());
            if args[i] == "--udid" {
                i += 1;
                if let Some(v) = args.get(i) {
                    opt_args.push(v.clone());
                }
            }
        } else {
            pos.push(args[i].clone());
        }
        i += 1;
    }
    if pos.len() != 2 {
        eprintln!("用法: locsim set <纬度> <经度> [--udid <UDID>] [--detach] [--wgs84]");
        return 2;
    }
    let (lat, lon) = match (pos[0].parse::<f64>(), pos[1].parse::<f64>()) {
        (Ok(a), Ok(b)) if (-90.0..=90.0).contains(&a) && (-180.0..=180.0).contains(&b) => (a, b),
        _ => {
            eprintln!("经纬度无效: {} {}", pos[0], pos[1]);
            return 2;
        }
    };
    let opts = match parse_opts(&opt_args) {
        Ok(v) => v,
        Err(e) => return fail(&e),
    };
    let bin = match go_ios_bin() {
        Ok(b) => b,
        Err(e) => return fail(&e),
    };
    let udid = match pick_udid(&bin, opts.udid) {
        Ok(u) => u,
        Err(e) => return fail(&e),
    };
    if let Err(e) = ensure_tunnel(&bin, &udid) {
        return fail(&e);
    }
    // 输入的默认是地图坐标（大陆为 GCJ-02），换算成设备使用的 WGS-84；--wgs84 时直接使用
    let (dlat, dlon) = device_coords(lat, lon, opts.wgs84);
    let lat_arg = format!("--lat={dlat}");
    let lon_arg = format!("--lon={dlon}");
    let udid_arg = format!("--udid={udid}");
    let data_dir = data_dir();
    if let Err(e) = fs::create_dir_all(&data_dir) {
        return fail(&format!("创建数据目录失败: {e}"));
    }
    let mut cmd = Command::new(&bin);
    cmd.args(["setlocation", &udid_arg, &lat_arg, &lon_arg])
        .current_dir(&data_dir);
    if opts.wgs84 || out_of_china(lat, lon) {
        println!("正在把设备 {udid} 定位到纬度 {lat}、经度 {lon}（WGS-84）…");
    } else {
        println!("正在把设备 {udid} 定位到纬度 {lat}、经度 {lon}（GCJ-02 → 设备坐标 {dlat}, {dlon}）…");
    }
    // 先让该设备上已有的会话正常停止（go-ios 收到 SIGINT 会执行 stopLocationSimulation），避免多个会话叠加
    interrupt_sessions(&udid);

    if opts.detach {
        // 后台保持会话：把 setlocation 的输出写到日志，父进程立刻退出。
        // 用 sh 包一层记录 go-ios 的退出码：go-ios 只有收到 SIGINT 并正常执行完
        // stopLocationSimulation 才会以 0 退出；如果 SIGINT 在它装好信号处理器之前到达
        // （启动后约半秒内）或进程被强杀，退出码非 0，手机仍停在虚拟位置。
        // clear 据此判断是否真的恢复了真实位置，必要时重新建立会话来停止模拟。
        let log_path = data_dir.join("setlocation.log");
        let log = match OpenOptions::new().create(true).append(true).open(&log_path) {
            Ok(f) => f,
            Err(e) => return fail(&format!("打开日志失败: {e}")),
        };
        let log2 = log.try_clone().unwrap();
        let exit_path = session_exit_path(&udid);
        let _ = fs::remove_file(&exit_path);
        let script = detach_script(&bin, &udid, dlat, dlon, &exit_path);
        match Command::new("/bin/sh")
            .args(["-c", &script])
            .current_dir(&data_dir)
            .stdin(Stdio::null())
            .stdout(log)
            .stderr(log2)
            .process_group(0)
            .spawn()
        {
            Ok(child) => {
                // 状态文件记录设备实际坐标（WGS-84），恢复真实位置时重建会话要用它
                write_state(&udid, dlat, dlon);
                println!("已转入后台保持定位（PID {}），日志 {}。用 `locsim clear` 恢复真实位置。", child.id(), log_path.display());
                0
            }
            Err(e) => fail(&format!("执行 go-ios 失败: {e}")),
        }
    } else {
        // 前台模式：go-ios 放在独立进程组，Ctrl+C 由本程序捕获后转发 SIGINT，
        // 这样 go-ios 能执行 stopLocationSimulation 并正常退出。
        unsafe {
            signal(2, on_sigint);
        }
        INTERRUPTED.store(false, Ordering::SeqCst);
        match cmd
            .stdin(Stdio::inherit())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit())
            .process_group(0)
            .spawn()
        {
            Ok(mut child) => {
                write_state(&udid, dlat, dlon);
                println!("定位已下发。保持窗口不要关闭，按 Ctrl+C 结束（结束后手机回到真实位置）。");
                let pid = child.id() as i32;
                loop {
                    if INTERRUPTED.load(Ordering::SeqCst) {
                        send_signal("-INT", &[pid]);
                        break;
                    }
                    match child.try_wait() {
                        Ok(Some(status)) => {
                            clear_state();
                            if status.success() {
                                println!("定位会话已结束，手机已恢复真实位置。");
                                return 0;
                            }
                            eprintln!("go-ios 异常退出: {status}");
                            return 1;
                        }
                        Ok(None) => thread::sleep(Duration::from_millis(100)),
                        Err(e) => {
                            clear_state();
                            return fail(&format!("等待 go-ios 失败: {e}"));
                        }
                    }
                }
                let _ = child.wait();
                clear_state();
                println!("定位会话已结束，手机已恢复真实位置。");
                0
            }
            Err(e) => fail(&format!("执行 go-ios 失败: {e}")),
        }
    }
}

// MARK: - 状态记录与定位会话管理
//
// go-ios 的 setlocation 在 iOS 17+ 上通过 DTX 调用 LocationSimulation：
// 只有它收到 SIGINT 时才会执行 stopLocationSimulation；如果是被 SIGTERM/SIGKILL 杀掉或进程消失，
// 手机上的模拟定位不会自动恢复。因此这里用 ~/.locsim/state.txt 记录“当前手机所处的模拟位置”，
// 以它作为手机状态的真实来源，而不是看本地进程是否还活着。

fn data_dir() -> PathBuf {
    PathBuf::from(env::var("HOME").unwrap_or_else(|_| "/tmp".into())).join(".locsim")
}

// 下面这些函数都接收数据目录作为参数，生产代码传 data_dir()，测试传临时目录，避免污染真实状态
fn state_path_in(dir: &Path) -> PathBuf {
    dir.join("state.txt")
}

fn write_state_in(dir: &Path, udid: &str, lat: f64, lon: f64) {
    let _ = fs::create_dir_all(dir);
    let _ = fs::write(state_path_in(dir), format!("udid={udid}\nlat={lat}\nlon={lon}\n"));
}

fn write_state(udid: &str, lat: f64, lon: f64) {
    write_state_in(&data_dir(), udid, lat, lon);
}

fn read_state_in(dir: &Path) -> Option<(String, f64, f64)> {
    let s = fs::read_to_string(state_path_in(dir)).ok()?;
    let (mut udid, mut lat, mut lon) = (None, None, None);
    for line in s.lines() {
        if let Some(v) = line.strip_prefix("udid=") {
            udid = Some(v.to_string());
        }
        if let Some(v) = line.strip_prefix("lat=") {
            lat = v.parse::<f64>().ok();
        }
        if let Some(v) = line.strip_prefix("lon=") {
            lon = v.parse::<f64>().ok();
        }
    }
    Some((udid?, lat?, lon?))
}

fn read_state() -> Option<(String, f64, f64)> {
    read_state_in(&data_dir())
}

fn clear_state_in(dir: &Path) {
    let _ = fs::remove_file(state_path_in(dir));
}

fn clear_state() {
    clear_state_in(&data_dir());
}

/// 退出码文件按设备区分，避免多手机切机时误读另一台手机的退出码
fn session_exit_path(udid: &str) -> PathBuf {
    session_exit_path_in(&data_dir(), udid)
}

fn session_exit_path_in(dir: &Path, udid: &str) -> PathBuf {
    let safe: String = udid
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' })
        .collect();
    dir.join(format!("session-{safe}.exit"))
}

/// 生成后台会话的 sh 脚本：运行 go-ios setlocation，结束后把退出码写入 exit_path
fn detach_script(bin: &Path, udid: &str, lat: f64, lon: f64, exit_path: &Path) -> String {
    format!(
        "{} setlocation --udid={} --lat={} --lon={}; echo $? > {}",
        shell_quote(&bin.to_string_lossy()),
        udid,
        lat,
        lon,
        shell_quote(&exit_path.to_string_lossy()),
    )
}

/// 把字符串包成 sh 单引号字面量，避免路径或参数里的特殊字符被 shell 解释
fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// 读取后台会话记录下来的 go-ios 退出码（读完即删）
fn take_session_exit_code_in(dir: &Path, udid: &str) -> Option<i32> {
    let path = session_exit_path_in(dir, udid);
    let s = fs::read_to_string(&path).ok()?;
    let _ = fs::remove_file(&path);
    s.trim().parse::<i32>().ok()
}

/// 找出该设备上正在运行的 go-ios setlocation 进程
fn session_pids(udid: &str) -> Vec<i32> {
    let marker = format!("--udid={udid}");
    let mut v = Vec::new();
    if let Ok(o) = Command::new("ps").args(["-axo", "pid=,command="]).output() {
        let s = String::from_utf8_lossy(&o.stdout);
        for line in s.lines() {
            let mut parts = line.trim_start().split_whitespace();
            let Some(pid) = parts.next().and_then(|p| p.parse::<i32>().ok()) else {
                continue;
            };
            let exe = parts.next().unwrap_or("");
            let sub = parts.next().unwrap_or("");
            // 只匹配 go-ios 本体（排除包了一层的 /bin/sh，它的命令行里也带着这些字）
            if !(exe.ends_with("/go-ios") || exe == "go-ios") || sub != "setlocation" {
                continue;
            }
            if !line.contains(&marker) {
                continue;
            }
            v.push(pid);
        }
    }
    v
}

fn send_signal(sig: &str, pids: &[i32]) {
    if pids.is_empty() {
        return;
    }
    let mut cmd = Command::new("/bin/kill");
    cmd.arg(sig);
    for p in pids {
        cmd.arg(p.to_string());
    }
    let _ = cmd.status();
}

/// 中断已有会话的结果
#[derive(Debug, PartialEq)]
enum InterruptResult {
    /// 没有正在运行的会话
    NoSession,
    /// 会话收到 SIGINT 后以 0 退出：stopLocationSimulation 已执行，手机已恢复真实位置
    Stopped,
    /// 进程消失但退出码非 0（启动竞态被 SIGINT 直接杀死 / 被强杀）：手机可能仍停在虚拟位置
    NotStopped,
}

/// 给 setlocation 进程发 SIGINT 并等它退出，再用退出码确认是否真的执行了 stopLocationSimulation
fn interrupt_sessions_in(udid: &str, dir: &Path) -> InterruptResult {
    let pids = session_pids(udid);
    if pids.is_empty() {
        return InterruptResult::NoSession;
    }
    send_signal("-INT", &pids);
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(4) {
        if session_pids(udid).is_empty() {
            break;
        }
        thread::sleep(Duration::from_millis(100));
    }
    let mut forced = false;
    if !session_pids(udid).is_empty() {
        send_signal("-9", &session_pids(udid));
        forced = true;
        thread::sleep(Duration::from_millis(100));
    }
    if forced {
        return InterruptResult::NotStopped;
    }
    // 等 sh 包装层把退出码写出来
    let wait = Instant::now();
    while wait.elapsed() < Duration::from_secs(1) {
        if let Some(code) = take_session_exit_code_in(dir, udid) {
            return if code == 0 { InterruptResult::Stopped } else { InterruptResult::NotStopped };
        }
        thread::sleep(Duration::from_millis(50));
    }
    InterruptResult::NotStopped
}

fn interrupt_sessions(udid: &str) -> InterruptResult {
    interrupt_sessions_in(udid, &data_dir())
}

/// 重建会话时每次尝试前等待 go-ios 启动的时间，逐步加长以覆盖机器繁忙时启动较慢的情况
const FRESH_SESSION_WAITS: [Duration; 3] = [
    Duration::from_millis(1200),
    Duration::from_millis(2000),
    Duration::from_millis(3000),
];

/// 重新建立一个定位会话，等 go-ios 装好 SIGINT 处理器后再中断它，
/// 并用子进程退出码确认 stopLocationSimulation 确实执行成功。
fn stop_via_fresh_session_in(bin: &Path, udid: &str, lat: f64, lon: f64, dir: &Path, waits: &[Duration]) -> bool {
    for wait in waits {
        let mut child = match Command::new(bin)
            .args([
                "setlocation",
                &format!("--udid={udid}"),
                &format!("--lat={lat}"),
                &format!("--lon={lon}"),
            ])
            .current_dir(dir)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            Ok(c) => c,
            Err(_) => return false,
        };
        thread::sleep(*wait);
        // 还没等我们发信号就自己退出了（启动失败），换个等待时间重试
        if let Ok(Some(_)) = child.try_wait() {
            continue;
        }
        // 等待 go-ios 完成启动再发 SIGINT：只要子进程还没退出，就认为信号处理器已就绪
        let pid = child.id() as i32;
        send_signal("-INT", &[pid]);
        let start = Instant::now();
        let status = loop {
            match child.try_wait() {
                Ok(Some(s)) => break Some(s),
                Ok(None) if start.elapsed() < Duration::from_secs(4) => {
                    thread::sleep(Duration::from_millis(50));
                }
                _ => break None,
            }
        };
        match status {
            Some(s) if s.success() => return true,
            Some(_) => continue,
            None => {
                let _ = child.kill();
                let _ = child.wait();
            }
        }
    }
    false
}

/// 让设备恢复真实位置。
/// 1. 有会话进程时先发 SIGINT，只有它以 0 退出（确实执行了 stopLocationSimulation）才算成功；
/// 2. 会话进程不存在或没有正常退出（被强杀、启动竞态、App 被杀）时，
///    按状态记录里的坐标重新建立一个会话再优雅中断它，触发设备端 stopLocationSimulation；
/// 3. 全部失败返回 Err，让界面显示失败而不是误报“已恢复”。
fn restore_location_in(bin: &Path, udid: &str, dir: &Path, waits: &[Duration], tunnel_wait: Duration) -> Result<bool, String> {
    match interrupt_sessions_in(udid, dir) {
        InterruptResult::Stopped => {
            clear_state_in(dir);
            return Ok(true);
        }
        InterruptResult::NotStopped => {}
        InterruptResult::NoSession => {}
    }
    if let Some((su, lat, lon)) = read_state_in(dir) {
        if su == udid {
            ensure_tunnel_in(bin, udid, dir, tunnel_wait)?;
            if stop_via_fresh_session_in(bin, udid, lat, lon, dir, waits) {
                clear_state_in(dir);
                return Ok(true);
            }
            return Err("设备未能恢复正常定位，请确认手机已解锁、隧道正常后重试".into());
        }
    }
    clear_state_in(dir);
    Ok(false)
}

fn restore_location(bin: &Path, udid: &str) -> Result<bool, String> {
    restore_location_in(bin, udid, &data_dir(), &FRESH_SESSION_WAITS, TUNNEL_WAIT)
}

fn cmd_clear(args: &[String]) -> i32 {
    let opts = match parse_opts(args) {
        Ok(v) => v,
        Err(e) => return fail(&e),
    };
    let bin = match go_ios_bin() {
        Ok(b) => b,
        Err(e) => return fail(&e),
    };
    let udid = match pick_udid(&bin, opts.udid) {
        Ok(u) => u,
        Err(e) => return fail(&e),
    };
    match restore_location(&bin, &udid) {
        Ok(true) => {
            println!("已清除虚拟定位，设备 {udid} 恢复真实位置。");
            0
        }
        Ok(false) => {
            println!("设备 {udid} 当前没有进行中的定位（本就处于真实位置）。");
            0
        }
        Err(e) => fail(&e),
    }
}

fn cmd_status() -> i32 {
    let bin = match go_ios_bin() {
        Ok(b) => b,
        Err(e) => return fail(&e),
    };
    let tunnels = active_tunnels(&bin);
    if tunnels.is_empty() {
        println!("隧道未运行");
    } else {
        println!("隧道运行中，已建立隧道的设备: {}", tunnels.join(", "));
    }
    // 顺带输出当前连接的设备 UDID（只查 go-ios list，不查 info，耗时极短），
    // 供 App 做轻量状态刷新并判断设备有没有插拔
    if let Ok(ids) = list_udids(&bin) {
        println!("设备: {}", ids.join(", "));
    }
    // 以状态记录为准：只要没有执行过 clear/stop，手机就仍处于模拟位置（即使本地会话进程已经不在了）。
    // 状态文件里是设备坐标（WGS-84），输出时换算成地图坐标（GCJ-02），与 set 的输入保持一致。
    if let Some((udid, lat, lon)) = read_state() {
        let (glat, glon) = wgs84_to_gcj02(lat, lon);
        println!("定位中: {udid} {} {}", round6(glat), round6(glon));
    }
    0
}

fn cmd_stop() -> i32 {
    let bin = match go_ios_bin() {
        Ok(b) => b,
        Err(e) => return fail(&e),
    };
    // 先正常停止所有设备的定位会话，让手机恢复真实位置
    let mut udids = active_tunnels(&bin);
    if let Some((u, _, _)) = read_state() {
        if !udids.contains(&u) {
            udids.push(u);
        }
    }
    for u in &udids {
        let _ = restore_location(&bin, u);
    }
    // 直接结束隧道进程（go-ios 的 stopagent 在没有 agent 时会一直挂住，不能用）
    let _ = Command::new("pkill").args(["-f", "go-ios tunnel start"]).status();
    println!("已停止隧道和定位会话，手机已恢复真实位置。");
    0
}

fn fail(msg: &str) -> i32 {
    eprintln!("错误: {msg}");
    1
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Child;
    use std::sync::atomic::AtomicUsize;

    // 假 go-ios：模拟真实 go-ios 的启动竞态——启动 ready_ms 毫秒后才安装 SIGINT 处理器，
    // 之前收到 SIGINT 会被默认处理直接杀死（退出码 130，不执行 stopLocationSimulation）；
    // 之后收到 SIGINT 才会写 marker 文件并以 0 退出（相当于执行了 stopLocationSimulation）。
    // 配置从 /tmp/locsim-fake-<udid>.cfg 读取，由每个测试用例各自写入。
    const FAKE_GO_IOS_C: &str = r#"
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <limits.h>
#include <unistd.h>

static char marker[512];
static char ready_path[512];
static char lock_path[512];
static char current_path[512];

static void on_int(int sig) {
    (void)sig;
    if (marker[0]) {
        FILE *f = fopen(marker, "w");
        if (f) { fputs("stopped", f); fclose(f); }
    }
    _exit(0);
}

static void read_cfg_value(const char *line, const char *key, char *dst, size_t cap) {
    size_t k = strlen(key);
    if (strncmp(line, key, k) == 0) {
        strncpy(dst, line + k, cap - 1);
        dst[cap - 1] = 0;
        dst[strcspn(dst, "\n")] = 0;
    }
}

static int read_udid_cfg(const char *udid, int *ready_ms, int *never_ok, int *fail_first, char *launches_path) {
    char cfg_path[600];
    snprintf(cfg_path, sizeof(cfg_path), "/tmp/locsim-fake-%s.cfg", udid);
    FILE *cfg = fopen(cfg_path, "r");
    if (!cfg) return -1;
    char line[600];
    while (fgets(line, sizeof(line), cfg)) {
        if (strncmp(line, "ready_ms=", 9) == 0) *ready_ms = atoi(line + 9);
        else if (strncmp(line, "never_ok=", 9) == 0) *never_ok = atoi(line + 9);
        else if (strncmp(line, "fail_first=", 11) == 0) *fail_first = atoi(line + 11);
        read_cfg_value(line, "marker=", marker, sizeof(marker));
        read_cfg_value(line, "ready=", ready_path, sizeof(ready_path));
        read_cfg_value(line, "launches=", launches_path, 512);
    }
    fclose(cfg);
    return 0;
}

int main(int argc, char **argv) {
    const char *udid = "";
    for (int i = 1; i < argc; i++) {
        if (strncmp(argv[i], "--udid=", 7) == 0) udid = argv[i] + 7;
    }
    // 不靠命令行取 udid 时（如 tunnel ls），从 locsim 传入的工作目录里的 fake_udid 读取
    static char udid_buf[128];
    char cwd[512];
    if (getcwd(cwd, sizeof(cwd)) != NULL) {
        char udid_path[700];
        snprintf(udid_path, sizeof(udid_path), "%s/fake_udid", cwd);
        FILE *uf = fopen(udid_path, "r");
        if (uf) {
            if (fgets(udid_buf, sizeof(udid_buf), uf)) udid_buf[strcspn(udid_buf, "\n")] = 0;
            fclose(uf);
            if (udid[0] == 0) udid = udid_buf;
        }
    }
    // 隧道端口锁和当前持有者记录跟着 go-ios 可执行文件路径走：同一测试环境共享一个二进制，
    // 不同测试环境二进制路径不同、互不影响，也不依赖 tunnel ls 的工作目录
    realpath(argv[0], lock_path);
    strcat(lock_path, ".port.lock");
    snprintf(current_path, sizeof(current_path), "%s.current", lock_path);

    int ready_ms = 300, never_ok = 0, fail_first = 0;
    char launches_path[512] = "";
    read_udid_cfg(udid, &ready_ms, &never_ok, &fail_first, launches_path);

    if (argc > 1 && strcmp(argv[1], "tunnel") == 0) {
        if (argc > 2 && strcmp(argv[2], "ls") == 0) {
            char cur[256] = "";
            if (current_path[0]) {
                FILE *cf = fopen(current_path, "r");
                if (cf) { if (fgets(cur, sizeof(cur), cf)) cur[strcspn(cur, "\n")] = 0; fclose(cf); }
            }
            if (cur[0]) printf("[{\"udid\":\"%s\"}]\n", cur);
            else printf("[]\n");
            return 0;
        }
        // tunnel start：用 flock 模拟 60105 端口。已被其它设备占用时像真实 go-ios 一样绑定失败退出。
        signal(SIGINT, SIG_DFL);
        if (!lock_path[0]) {
            for (;;) pause();
        }
        int fd = open(lock_path, O_CREAT | O_RDWR, 0644);
        if (fd < 0) return 4;
        if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
            // 绑定失败：退出前稍作停留模拟真实失败开销
            usleep(200 * 1000);
            return 4;
        }
        if (current_path[0]) {
            FILE *cf = fopen(current_path, "w");
            if (cf) { fprintf(cf, "%s\n", udid); fclose(cf); }
        }
        for (;;) pause();
    }
    if (argc > 1 && strcmp(argv[1], "setlocation") != 0) return 3;
    // 记录启动次数，用于模拟前 fail_first 次启动失败
    int n = 0;
    if (launches_path[0]) {
        FILE *lf = fopen(launches_path, "r");
        if (lf) { if (fscanf(lf, "%d", &n) != 1) n = 0; fclose(lf); }
        n++;
        lf = fopen(launches_path, "w");
        if (lf) { fprintf(lf, "%d", n); fclose(lf); }
    }
    if (n <= fail_first) return 3;
    usleep(ready_ms * 1000);
    if (!never_ok) {
        signal(SIGINT, on_int);
        // 装好信号处理器后写 ready 文件，测试据此同步，避免机器繁忙时自身的时序抖动
        if (ready_path[0]) {
            FILE *rf = fopen(ready_path, "w");
            if (rf) { fputs("ready", rf); fclose(rf); }
        }
    }
    for (;;) pause();
}
"#;

    struct FakeEnv {
        udid: String,
        tmp: PathBuf,
        bin: PathBuf,
        data: PathBuf,
        marker: PathBuf,
        ready: PathBuf,
        launches: PathBuf,
        lock: PathBuf,
        current: PathBuf,
        cfg: PathBuf,
    }

    impl Drop for FakeEnv {
        fn drop(&mut self) {
            // 清理本测试环境拉起的所有假进程（只匹配本 env 自己的 bin 路径，不碰别的测试和真实 go-ios）
            let mut pids = session_pids(&self.udid);
            pids.extend(tunnel_agents(&self.bin).into_iter().map(|(p, _)| p));
            send_signal("-9", &pids);
            let _ = fs::remove_file(&self.cfg);
            let _ = fs::remove_dir_all(&self.tmp);
        }
    }

    fn fake_env(name: &str, ready_ms: u32, never_ok: bool, fail_first: u32) -> FakeEnv {
        static N: AtomicUsize = AtomicUsize::new(0);
        let n = N.fetch_add(1, Ordering::SeqCst);
        let udid = format!("TEST-{}-{}-{}", std::process::id(), n, name);
        let tmp = PathBuf::from(format!("/tmp/locsim-t-{udid}"));
        let _ = fs::remove_dir_all(&tmp);
        let data = tmp.join("data");
        fs::create_dir_all(&data).unwrap();
        let src = tmp.join("fake.c");
        fs::write(&src, FAKE_GO_IOS_C).unwrap();
        let bin = tmp.join("go-ios");
        let st = Command::new("cc")
            .arg("-O0")
            .arg("-o")
            .arg(&bin)
            .arg(&src)
            .status()
            .expect("测试需要 cc 来编译假的 go-ios");
        assert!(st.success(), "编译假 go-ios 失败");
        let marker = tmp.join("stopped");
        let ready = tmp.join("ready");
        let launches = tmp.join("launches");
        let lock = PathBuf::from(format!("{}.port.lock", bin.display()));
        let current = PathBuf::from(format!("{}.current", lock.display()));
        fs::write(data.join("fake_udid"), &udid).unwrap();
        let cfg = PathBuf::from(format!("/tmp/locsim-fake-{udid}.cfg"));
        write_cfg(&cfg, ready_ms, never_ok, fail_first, &marker, &ready, &launches, &lock, &current);
        FakeEnv { udid, tmp, bin, data, marker, ready, launches, lock, current, cfg }
    }

    #[allow(clippy::too_many_arguments)]
    fn write_cfg(cfg: &Path, ready_ms: u32, never_ok: bool, fail_first: u32, marker: &Path, ready: &Path, launches: &Path, lock: &Path, current: &Path) {
        fs::write(
            cfg,
            format!(
                "ready_ms={ready_ms}\nnever_ok={}\nfail_first={fail_first}\nmarker={}\nready={}\nlaunches={}\nlock={}\ncurrent={}\n",
                never_ok as u32,
                marker.display(),
                ready.display(),
                launches.display(),
                lock.display(),
                current.display()
            ),
        )
        .unwrap();
    }

    /// 在已有 FakeEnv 上再注册一台手机（共用同一个假 go-ios 二进制和“60105 端口锁”，但各自的坐标 marker 独立）
    fn add_phone(env: &FakeEnv, tag: &str, ready_ms: u32) -> (String, PathBuf, PathBuf) {
        let udid = format!("{}-{}", env.udid, tag);
        let marker = env.tmp.join(format!("stopped-{tag}"));
        let ready = env.tmp.join(format!("ready-{tag}"));
        let launches = env.tmp.join(format!("launches-{tag}"));
        let cfg = PathBuf::from(format!("/tmp/locsim-fake-{udid}.cfg"));
        write_cfg(&cfg, ready_ms, false, 0, &marker, &ready, &launches, &env.lock, &env.current);
        (udid, marker, cfg)
    }

    /// 按生产代码的方式（detach_script + /bin/sh -c）启动一个后台会话
    fn spawn_detached_udid(env: &FakeEnv, udid: &str) -> Child {
        let exit_path = session_exit_path_in(&env.data, udid);
        let _ = fs::remove_file(&exit_path);
        let script = detach_script(&env.bin, udid, 34.37, 108.86, &exit_path);
        Command::new("/bin/sh")
            .args(["-c", &script])
            .current_dir(&env.data)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
            .unwrap()
    }

    fn spawn_detached(env: &FakeEnv) -> Child {
        spawn_detached_udid(env, &env.udid)
    }

    /// 等待某设备在“60105 端口锁”下成为当前隧道持有者
    fn current_tunnel(env: &FakeEnv) -> Option<String> {
        active_tunnels(&env.bin).into_iter().next()
    }

    /// 等假 go-ios 进程出现在进程表里（只表示进程已启动，不表示已装好信号处理器）
    fn wait_session(env: &FakeEnv) -> Vec<i32> {
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(3) {
            let pids = session_pids(&env.udid);
            if !pids.is_empty() {
                // 再确认一次进程名确实是 go-ios 且已稳定存在
                thread::sleep(Duration::from_millis(20));
                let again = session_pids(&env.udid);
                if !again.is_empty() {
                    return again;
                }
            }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("假 go-ios 没有启动");
    }

    /// 等假 go-ios 装好 SIGINT 处理器（写入 ready 文件）
    fn wait_ready(env: &FakeEnv) {
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(5) {
            if env.ready.exists() {
                return;
            }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("假 go-ios 没有就绪");
    }

    fn wait_gone(env: &FakeEnv) {
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(3) && !session_pids(&env.udid).is_empty() {
            thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn shell_quote_preserves_every_special_char() {
        for s in [
            "/Applications/LocSim.app/Contents/Resources/go-ios",
            "a b",
            "it's",
            "x'\\''y",
            "$HOME `id` \"q\" ; rm -rf / *",
        ] {
            let out = Command::new("/bin/sh")
                .args(["-c", &format!("printf %s {}", shell_quote(s))])
                .output()
                .unwrap();
            assert!(out.status.success());
            assert_eq!(String::from_utf8_lossy(&out.stdout), s);
        }
    }

    #[test]
    fn session_pids_matches_only_go_ios_not_the_sh_wrapper() {
        let env = fake_env("pids", 100, false, 0);
        let _child = spawn_detached(&env);
        let pids = wait_session(&env);
        assert_eq!(pids.len(), 1, "应只匹配 go-ios 本体，不匹配包了一层的 /bin/sh: {pids:?}");
    }

    #[test]
    fn graceful_sigint_reports_stopped() {
        let env = fake_env("graceful", 50, false, 0);
        let _child = spawn_detached(&env);
        wait_session(&env);
        wait_ready(&env);
        assert_eq!(interrupt_sessions_in(&env.udid, &env.data), InterruptResult::Stopped);
        assert!(env.marker.exists(), "go-ios 应已执行 stopLocationSimulation");
    }

    // 复现原 Bug：set 之后立刻 clear，SIGINT 在 go-ios 装好信号处理器之前到达，
    // go-ios 以非 0 退出码直接死亡、没有执行 stopLocationSimulation，手机仍停在虚拟位置。
    // 修复后 clear 不能误报成功，必须重建会话并优雅中断，确保 stopLocationSimulation 真正执行。
    #[test]
    fn sigint_before_go_ios_ready_is_not_reported_as_restored() {
        let env = fake_env("race", 1500, false, 0);
        write_state_in(&env.data, &env.udid, 34.37, 108.86);
        let _child = spawn_detached(&env);
        wait_session(&env); // 远早于 go-ios 就绪（1500ms）
        // 先单独验证 interrupt_sessions 不会把“进程没了”当成功
        let first = interrupt_sessions_in(&env.udid, &env.data);
        assert_eq!(first, InterruptResult::NotStopped);
        assert!(!env.marker.exists(), "竞态下 go-ios 来不及执行停止");
        // 再验证完整的 restore_location 会走重建会话的兜底并真正恢复
        let r = restore_location_in(&env.bin, &env.udid, &env.data, &[Duration::from_millis(2500)], Duration::from_secs(2));
        assert_eq!(r, Ok(true));
        assert!(env.marker.exists(), "兜底会话应真正执行 stopLocationSimulation");
        assert!(read_state_in(&env.data).is_none(), "成功后应清除状态记录");
    }

    #[test]
    fn end_to_end_clear_right_after_detach_recovers() {
        let env = fake_env("e2e", 1500, false, 0);
        write_state_in(&env.data, &env.udid, 34.37, 108.86);
        let _child = spawn_detached(&env);
        wait_session(&env);
        // 直接调用生产入口 restore_location_in：内部先 SIGINT（竞态失败），再重建会话兜底
        let r = restore_location_in(&env.bin, &env.udid, &env.data, &[Duration::from_millis(2500)], Duration::from_secs(2));
        assert_eq!(r, Ok(true));
        assert!(env.marker.exists());
        assert!(read_state_in(&env.data).is_none());
    }

    #[test]
    fn hard_killed_session_triggers_fallback_and_recovers() {
        let env = fake_env("killed", 50, false, 0);
        write_state_in(&env.data, &env.udid, 34.37, 108.86);
        let _child = spawn_detached(&env);
        let pids = wait_session(&env);
        wait_ready(&env);
        send_signal("-9", &pids);
        wait_gone(&env);
        let r = restore_location_in(&env.bin, &env.udid, &env.data, &[Duration::from_millis(800)], Duration::from_secs(2));
        assert_eq!(r, Ok(true));
        assert!(env.marker.exists(), "被强杀的会话没执行停止，兜底会话应真正执行");
        assert!(read_state_in(&env.data).is_none());
    }

    #[test]
    fn no_session_with_state_uses_fallback() {
        let env = fake_env("nosession", 50, false, 0);
        write_state_in(&env.data, &env.udid, 34.37, 108.86);
        let r = restore_location_in(&env.bin, &env.udid, &env.data, &[Duration::from_millis(800)], Duration::from_secs(2));
        assert_eq!(r, Ok(true));
        assert!(env.marker.exists());
        assert!(read_state_in(&env.data).is_none());
    }

    #[test]
    fn no_session_and_no_state_means_not_located() {
        let env = fake_env("none", 50, false, 0);
        let r = restore_location_in(&env.bin, &env.udid, &env.data, &[Duration::from_millis(100)], Duration::from_secs(2));
        assert_eq!(r, Ok(false));
    }

    #[test]
    fn fallback_failure_returns_error_and_keeps_state() {
        // go-ios 永远装不上信号处理器：每次 SIGINT 都以非 0 退出，无法执行停止
        let env = fake_env("fail", 50, true, 0);
        write_state_in(&env.data, &env.udid, 34.37, 108.86);
        let r = restore_location_in(&env.bin, &env.udid, &env.data, &[Duration::from_millis(150), Duration::from_millis(150)], Duration::from_secs(2));
        assert!(r.is_err(), "全部失败时应报错而不是误报已恢复: {r:?}");
        assert!(!env.marker.exists());
        assert!(read_state_in(&env.data).is_some(), "失败时不能清除状态记录");
    }

    #[test]
    fn fresh_session_retries_after_early_exit() {
        let env = fake_env("retry", 50, false, 1);
        let ok = stop_via_fresh_session_in(
            &env.bin,
            &env.udid,
            34.37,
            108.86,
            &env.data,
            &[Duration::from_millis(800), Duration::from_millis(800)],
        );
        assert!(ok, "第一次启动失败后应重试并成功");
        assert!(env.marker.exists());
        assert_eq!(fs::read_to_string(&env.launches).unwrap().trim(), "2");
    }

    #[test]
    fn gcj02_wgs84_known_vectors() {
        let (glat, glon) = wgs84_to_gcj02(39.915, 116.404);
        assert!((glat - 39.91640428150164).abs() < 1e-9);
        assert!((glon - 116.41024449916938).abs() < 1e-9);
        let (wlat, wlon) = gcj02_to_wgs84(39.915, 116.404);
        assert!((wlat - 39.913596235609404).abs() < 1e-9);
        assert!((wlon - 116.39775575457485).abs() < 1e-9);
    }

    #[test]
    fn gcj02_out_of_china_is_unchanged() {
        for (lat, lon) in [(40.7128, -74.0060), (51.5074, -0.1278), (35.6762, 139.6503), (-33.8688, 151.2093)] {
            assert_eq!(gcj02_to_wgs84(lat, lon), (lat, lon));
            assert_eq!(wgs84_to_gcj02(lat, lon), (lat, lon));
        }
    }

    #[test]
    fn gcj02_roundtrip_error_is_tiny() {
        let mut max_err = 0.0_f64;
        let mut lat_i = 18;
        while lat_i <= 53 {
            let mut lon_i = 74;
            while lon_i <= 134 {
                let lat = lat_i as f64 + 0.37;
                let lon = lon_i as f64 + 0.61;
                let (glat, glon) = wgs84_to_gcj02(lat, lon);
                let (blat, blon) = gcj02_to_wgs84(glat, glon);
                max_err = max_err.max((blat - lat).abs()).max((blon - lon).abs());
                let (wlat, wlon) = gcj02_to_wgs84(lat, lon);
                let (alat, alon) = wgs84_to_gcj02(wlat, wlon);
                max_err = max_err.max((alat - lat).abs()).max((alon - lon).abs());
                lon_i += 7;
            }
            lat_i += 5;
        }
        assert!(max_err < 1e-9, "往返误差过大: {max_err}");
    }

    #[test]
    fn device_coords_converts_by_default_and_honors_wgs84_flag() {
        // 用户地图选点 34.367014, 108.858294（GCJ-02）→ 设备坐标约 34.368545, 108.853675
        let (lat, lon) = device_coords(34.367014, 108.858294, false);
        assert_eq!((lat, lon), (34.368545, 108.853675));
        // --wgs84：原样下发
        assert_eq!(device_coords(34.367014, 108.858294, true), (34.367014, 108.858294));
        // 大陆以外：不换算
        assert_eq!(device_coords(40.7128, -74.0060, false), (40.7128, -74.0060));
        // 换算后再转回地图坐标（status 的输出）应与原始选点一致
        let (glat, glon) = wgs84_to_gcj02(lat, lon);
        assert_eq!((round6(glat), round6(glon)), (34.367014, 108.858294));
    }

    #[test]
    fn parse_opts_accepts_wgs84_and_rejects_unknown() {
        let o = parse_opts(&[
            "--udid".into(), "ABC".into(), "--detach".into(), "--wgs84".into(),
        ])
        .unwrap();
        assert_eq!(o, Opts { udid: Some("ABC".into()), detach: true, wgs84: true });
        let o = parse_opts(&[]).unwrap();
        assert_eq!(o, Opts { udid: None, detach: false, wgs84: false });
        assert!(parse_opts(&["--bogus".into()]).is_err());
    }

    // 复现原 Bug：另一台手机（00008120…）的隧道 agent 占着默认 60105 端口，
    // 切换到本机（00008020…）时新 agent 因端口冲突一直起不来，最终报“等待隧道超时（20 秒）”。
    // 修复后 ensure_tunnel 应先停掉其它设备的隧道 agent（占用 60105 的那个），再为本机建立隧道。
    #[test]
    fn tunnel_switch_reclaims_port_from_other_device() {
        let env = fake_env("tunA", 50, false, 0);
        let (udid_b, _marker_b, cfg_b) = add_phone(&env, "b", 50);
        // 先给手机 A 建立隧道
        ensure_tunnel_in(&env.bin, &env.udid, &env.data, Duration::from_secs(5)).unwrap();
        assert_eq!(current_tunnel(&env).as_deref(), Some(env.udid.as_str()));

        // 模拟“端口被占但隧道不可用”的卡死状态：A 的 agent 还在占着 60105，但隧道信息里没有条目
        fs::remove_file(&env.current).unwrap();
        assert_eq!(current_tunnel(&env), None);

        // 切到手机 B：必须在超时前（这里限 6 秒，原来会等满超时失败）把 B 的隧道建好
        ensure_tunnel_in(&env.bin, &udid_b, &env.data, Duration::from_secs(6))
            .expect("切机时应该能收回 60105 端口并建立新隧道，而不是超时");
        assert_eq!(current_tunnel(&env).as_deref(), Some(udid_b.as_str()));
        // 手机 A 的隧道 agent 应该已经被停掉
        assert!(tunnel_agents(&env.bin).iter().all(|(_, u)| u.as_deref() != Some(env.udid.as_str())));
        let _ = fs::remove_file(cfg_b);
    }

    #[test]
    fn tunnel_switches_between_two_devices() {
        let env = fake_env("swA", 50, false, 0);
        let (udid_b, _m, cfg_b) = add_phone(&env, "b", 50);
        ensure_tunnel_in(&env.bin, &env.udid, &env.data, Duration::from_secs(5)).unwrap();
        assert_eq!(current_tunnel(&env).as_deref(), Some(env.udid.as_str()));
        ensure_tunnel_in(&env.bin, &udid_b, &env.data, Duration::from_secs(6)).unwrap();
        assert_eq!(current_tunnel(&env).as_deref(), Some(udid_b.as_str()));
        // 再切回 A 也能正常切回
        ensure_tunnel_in(&env.bin, &env.udid, &env.data, Duration::from_secs(6)).unwrap();
        assert_eq!(current_tunnel(&env).as_deref(), Some(env.udid.as_str()));
        let _ = fs::remove_file(cfg_b);
    }

    // 切走手机 A 的隧道前，如果 A 正在模拟定位，必须先让 A 的会话优雅停止（恢复真实位置）。
    // 如果直接停隧道，A 就会一直停在虚拟位置而收不到 stopLocationSimulation。
    #[test]
    fn switching_tunnel_restores_previous_phone_location() {
        let env = fake_env("prevA", 50, false, 0);
        let (udid_b, _m, cfg_b) = add_phone(&env, "b", 50);
        ensure_tunnel_in(&env.bin, &env.udid, &env.data, Duration::from_secs(5)).unwrap();
        write_state_in(&env.data, &env.udid, 34.37, 108.86);
        // 在 A 上启动一个正在运行的定位会话并等它就绪
        let _child = spawn_detached(&env);
        wait_session(&env);
        wait_ready(&env);
        assert!(session_pids(&env.udid).len() == 1);

        // 切到手机 B：A 的会话应先被停止
        ensure_tunnel_in(&env.bin, &udid_b, &env.data, Duration::from_secs(6)).unwrap();
        assert!(env.marker.exists(), "切换隧道前应先让原手机执行 stopLocationSimulation");
        assert!(session_pids(&env.udid).is_empty(), "原手机的定位会话应该已经退出");
        assert_eq!(current_tunnel(&env).as_deref(), Some(udid_b.as_str()));
        // 状态文件属于 A，已恢复真实位置，不应再保留
        assert!(read_state_in(&env.data).is_none());
        let _ = fs::remove_file(cfg_b);
    }

    #[test]
    fn tunnel_exit_codes_are_stored_per_udid() {
        let env = fake_env("exitsep", 50, false, 0);
        let a = session_exit_path_in(&env.data, "00008020-AAAA");
        let b = session_exit_path_in(&env.data, "00008120-BBBB");
        assert_ne!(a, b);
        fs::write(&a, "0").unwrap();
        fs::write(&b, "137").unwrap();
        assert_eq!(take_session_exit_code_in(&env.data, "00008120-BBBB"), Some(137));
        assert_eq!(take_session_exit_code_in(&env.data, "00008020-AAAA"), Some(0));
    }

    // 复现“状态刷新不实时”的隐患：go-ios info / tunnel ls 卡死时，不带超时的 output() 会一直挂住，
    // 把定时刷新队列堵死。加上限时后超时必须返回 Err 且及时杀掉子进程。
    #[test]
    fn run_quiet_timeout_kills_hung_command() {
        let d = PathBuf::from(format!("/tmp/locsim-hang-{}", std::process::id()));
        let _ = fs::create_dir_all(&d);
        let script = d.join("go-ios");
        fs::write(&script, "#!/bin/sh\nsleep 30\n").unwrap();
        let mut perm = fs::metadata(&script).unwrap().permissions();
        use std::os::unix::fs::PermissionsExt;
        perm.set_mode(0o755);
        fs::set_permissions(&script, perm).unwrap();

        let t0 = Instant::now();
        let r = run_quiet_timeout(&script, &["info"], Duration::from_millis(300));
        assert!(r.is_err(), "挂起命令应在超时后返回错误: {r:?}");
        assert!(t0.elapsed() < Duration::from_secs(3), "超时返回太慢: {:?}", t0.elapsed());

        // 正常命令不受影响
        fs::write(&script, "#!/bin/sh\necho '{\"ok\":1}'\n").unwrap();
        let r2 = run_quiet_timeout(&script, &["info"], Duration::from_secs(2));
        assert_eq!(r2.unwrap(), "{\"ok\":1}\n");
        let _ = fs::remove_dir_all(&d);
    }
}
