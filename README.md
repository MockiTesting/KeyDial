# KeyDial

一个免费、开源的 macOS 14.4+ 工具，为**任何**音频输出补上一个真正可由键盘驱动的软件主音量——
包括那些固定电平的专业声卡和 DAC（例如 Focusrite Scarlett 2i2），在它们上面 macOS 的音量键
只会显示打叉的"无音量"HUD。

KeyDial 不安装驱动，不装内核扩展，不需要管理员权限。它使用无驱动的 Core Audio process tap
（macOS 14.4+）：一个常驻守护进程接管所有 App 的输出、静音直连通路，再通过软件增益把混音重新
渲染到你的输出设备。对于本身音量可调的输出（例如内置扬声器），KeyDial 直接驱动设备音量并
**双向同步**；此时软件增益只用于静音。对于固定电平输出，它按设备记住你的音量，切回声卡时
恢复你上次离开时的电平。

它 **fail-open（失败即放行）**：守护进程一旦退出，macOS 会立即恢复正常的直连音频通路，
所以崩溃永远不会让你变成哑巴。

> English version: [README.en.md](README.en.md)。架构与契约参考见 [BUILD.md](BUILD.md)，
> 设计取舍与历史决策见 [DECISIONS.md](DECISIONS.md)。

---

## 目录

- [从源码构建](#从源码构建)
- [首次运行](#首次运行)
- [选择你的前端](#选择你的前端)
- [显示器亮度](#显示器亮度菜单栏-appapple-silicon)
- [让守护进程脱离 App 常驻（LaunchAgent）](#让守护进程脱离-app-常驻launchagent)
- [`keydial` 命令](#keydial-命令)
- [脚本化：控制契约](#脚本化控制契约)
- [故障排查](#故障排查)
- [已知坑点](#已知坑点)
- [需要真机验证的部分](#需要真机验证的部分)
- [附录：用 Karabiner / BTT / skhd 绑定按键](#附录用-karabiner--btt--skhd-绑定按键)

---

## 从源码构建

需要 macOS 14.4+ 和 Xcode Command Line Tools（`xcode-select --install`），
因为 `build.sh` 会用到 `swiftc`、`codesign`、`iconutil` 和 `python3`。

```sh
./build.sh && open build/KeyDial.app
```

这一条命令会：从 SVG 母版重新生成图标 → 编译引擎（`build/keydial-helper`，**守护进程与 CLI
是同一个二进制**）→ 构建菜单栏 App → 把守护进程打包进 `build/KeyDial.app` → 签名。
`SKIP_ICONS=1 ./build.sh` 复用已提交的 `AppIcon.icns`。

构建会自动挑选可用的签名身份，优先级为：Developer ID Application（有则做 RELEASE 构建，
带 hardened runtime 与 entitlements）→ 本地自签名证书 `Local Dev` → `KeyDial Dev` → ad-hoc。

> **⚠️ ad-hoc 签名：每次重建后都要重新授权。** ad-hoc 签名下每次重建都会改变代码身份，
> macOS 会静默作废已授予的权限，而"系统设置"里的开关看起来仍是打开的。
> 用稳定的本地证书（首选 **"Local Dev"**，其次 **"KeyDial Dev"**）或 Developer ID 签名，
> `build.sh` 会自动识别，授权就能跨重建保留。已经构建好的版本可以用菜单里的
> **修复音量键…**（辅助功能）、**音量控制已关闭。请检查权限…**（系统音频录制）、
> **启用亮度键（输入监控）…**（输入监控）三个条目一键恢复。

契约测试（不需要音频硬件、不需要任何权限，约 1 秒）：

```sh
scripts/test.sh
```

## 首次运行

1. 打开 KeyDial，macOS 会询问两项权限。
2. 允许 **辅助功能（Accessibility）**——让 KeyDial 能使用你的音量键。
3. 允许 **系统音频录制（System Audio Recording）**——让 KeyDial 能改变音量。
   KeyDial 不录制、不保存任何声音。
4. 看菜单栏：出现 KeyDial 旋钮（指针角度固定，与应用图标一致）和旁边的实时音量百分比。
   若出现 ⚠︎，打开菜单查看要修什么。找不到图标就再打开一次 KeyDial 以弹出菜单。
5. 在菜单里打开 **登录时启动**，重启后音量键继续可用。
6. 只有接了外接显示器才需要：点 **启用亮度键（输入监控）…** 以使用亮度键。

终端里的可选自检：`build/KeyDial.app/Contents/MacOS/keydial-helper get`
会打印 `running=true pipeline=true` 和当前设备名。

## 选择你的前端

| 前端 | 需要什么 | 你得到什么 |
|---|---|---|
| **菜单栏 App**（`Sources/App/`） | 辅助功能 + 系统音频录制（亮度键还需输入监控） | 音量键可用（按住 **⇧ Shift** 为 1% 微调）；菜单栏里的旋钮 + 实时音量（出问题时显示 ⚠︎）；音量与亮度滑块、静音、HUD；登录时启动；自助修复入口 |
| **CLI**（`scripts/install-cli.sh`） | 音量命令需要守护进程在跑；`brightness` 和 `doctor` 什么都不需要 | 在任意终端或快捷键工具里用 `keydial up/down/mute/set/get/brightness/doctor` |
| **Karabiner / BTT / skhd** | 该工具 + CLI | 把任意按键绑到 CLI（配方见附录） |

所有前端都需要先构建一次引擎，`./build.sh` 就是唯一的构建命令。

**只运行一个守护进程。** 它用锁文件自我约束：从终端启动的第二个实例会立即退出；由 launchd
或 App 启动的实例会等待，并在前一个停止后接管。已安装 LaunchAgent 时菜单栏 App 优先使用它
（挂了就拉起），否则运行自己打包的那份守护进程。

### 显示器亮度（菜单栏 App，Apple Silicon）

接上支持 DDC 的外接显示器后，菜单栏 App 通过 DDC/CI 控制它的亮度（与 MonitorControl 同一
机制）；MacBook 自身的屏幕则通过 DisplayServices 驱动。两种写入都**不需要任何权限**：

- 硬件亮度键可以驱动它。默认按键跟随鼠标所在屏幕（MonitorControl 的路由方式）；关掉
  **亮度键跟随鼠标所在屏** 后，只有在内置屏幕不活动时才接管按键。整个功能用
  **使用亮度键** 开关。
- 抓取这些按键需要 **输入监控**（系统设置 → 隐私与安全性 → 输入监控），和其它授权一样，
  每次 ad-hoc 重建都会失效。菜单里的 **启用亮度键（输入监控）…** 条目恰好在缺这项授权时出现。
  滑块、快捷键和 CLI 都不需要它。
- 下拉菜单里会出现第二个滑块（太阳图标），亮度变化有独立的 HUD。
- 目前所有外接显示器一起联动。Intel Mac 上该功能隐藏。

**通用兜底方案：把 CLI 绑到快捷键。** 有些键盘根本抓不到按键（没有亮度键的键盘、带 Touch ID
的蓝牙妙控键盘、被厂商软件改道的按键）。对这些情况，把这个免权限的 CLI 绑到任意快捷键：

```sh
keydial brightness up                        # 外接显示器 +6%（默认目标）
keydial brightness down --display internal   # MacBook 内屏
keydial brightness set 40 --display all      # 两块屏一起
keydial brightness get --display all         # external=88 internal=81
```

`--display`（或 `-d`）取值 `external`（默认，旧绑定不受影响）、`internal` 或 `all`，
可以放在参数任意位置。单一目标打印 `brightness=<n>`，`all` 打印 `external=<n> internal=<n>`。

### 让守护进程脱离 App 常驻（LaunchAgent）

```sh
scripts/install-daemon.sh     # 安装并启动；登出/重启后依然存活
scripts/uninstall-daemon.sh   # 干净卸载
```

安装脚本把 LaunchAgent 指向 **`build/KeyDial.app` 内部**的 helper，这样守护进程继承 App 的
Info.plist（TCC 使用说明）和签名，"系统音频录制"授权就归属到 KeyDial。App 尚未构建时它会
退回裸的 `build/keydial-helper` 并给出警告——那个二进制是独立的 responsible process，没有使用
说明，所以建议先构建 App。

日志写到 `~/.config/keydial/daemon.log`。

### `keydial` 命令

```sh
scripts/install-cli.sh        # 把 build/keydial-helper 软链为 ~/.local/bin/keydial
```

如果你是从 App 副本安装的，链接 bundle 里的那个二进制：

```sh
mkdir -p ~/.local/bin
ln -sfn /Applications/KeyDial.app/Contents/MacOS/keydial-helper ~/.local/bin/keydial
```

```
keydial up [step]     音量 += step（默认 6），取消静音，打印：gain=48 muted=false
keydial down [step]   音量 -= step（默认 6），取消静音，打印新电平
keydial mute [on|off] 显式设置静音；不带参数则切换；打印新电平
keydial set <0-100>   直接设定音量
keydial get           打印：gain=42 muted=false running=true pipeline=true device="Scarlett 2i2 USB"
keydial doctor        诊断守护进程、音频捕获权限、launchd 与冲突 App，并给出修复方法
keydial brightness up|down [step] | set <0-100> | get [--display external|internal|all]
                      显示器亮度（无需任何权限，可绑到任意按键）；
                      external = DDC 外接屏（默认），internal = MacBook 内屏
```

需要可重复触发的快捷键时，请用 `keydial mute on` / `keydial mute off`。不带 `on`/`off` 时
`mute` 仍然是切换，所以已有的按键绑定照常工作。

写入类子命令（`up`/`down`/`mute`/`set`）只写 `control.json` 后立即退出，运行中的守护进程在
100 ms 内生效。读取类（`get`）不写任何东西：优先读 `status.json`（守护进程实际生效的真相），
没有守护进程写过时才回退到 `control.json`。没有守护进程时执行写入子命令会在 stderr 打一条
警告：改动已保存，守护进程启动后生效。`brightness` 完全不需要守护进程，它直接通过 DDC 与
显示器通信。`doctor` 不会改动你在意的东西：它写一个探测文件再立即删除以证明配置目录可写，
绝不碰你的音量，发现问题时以非零退出。调试用：`KEYDIAL_METER=1 keydial-helper` 会以每秒
输入/输出 RMS 日志的方式运行守护进程（先停掉正常守护进程，因为单实例锁会让第二个退出）。

## 脚本化：控制契约

`~/.config/keydial/` 下的四个 JSON 文件就是全部 API，外加保护写入的锁文件：

- **`control.json`**：`{"gain": 0-100, "muted": bool}`。
  原子地写入它（同目录临时文件 + rename），守护进程 100 ms 内生效。在固定电平输出上，
  1 点 = 0.5 dB：100 为满电平，94 为 -3 dB，50 为 -25 dB，0 为静音。内容畸形会被忽略，
  守护进程保留上一次的好值。
  **前端**写入遇到畸形文件会拒绝覆盖而不是替换它：`control.json` 损坏时执行 `keydial set 50`
  会以非零退出并保持文件字节不变，因为把默认值写回去会把主音量重置成 100% 并取消静音。
  修好或删掉文件后重试。文件**缺失**仍按首次运行处理。
- **`control.lock`**：在"读—改—写"期间对它持有排他 `flock(2)`，然后做原子 rename。
  rename 能防止文件撕裂，但防不住丢失更新：另一个写入者在你读和 rename 之间写的电平会凭空
  消失。所有第一方前端都会取这把锁。等待有上限：约 0.5 秒后写入者打一条警告并**不持锁继续**。
  详见 `DECISIONS.md`。
- **`status.json`**：由守护进程在每次变化时写入。
  - `gain`、`muted`：实际生效的电平。
  - `running`：守护进程存活（干净退出后为 `false`）。读取方还应探测 `pid`：KeyDial 自己的前端
    在该进程消失时把文件视为 `running:false`，这样被强杀的守护进程不会留下撒谎的状态。
  - `pipeline`：只有真正在捕获并重新渲染音频时才为 `true`。`running:true, pipeline:false`
    几乎总是缺"系统音频录制"权限（或 `reason:"no-device"`：没有输出设备；
    `reason:"render stalled"`：渲染回调在有 App 播放时长时间无输出，守护进程已拆掉 tap 并在重建）。
  - `device`：当前输出设备名。`pid`：守护进程 pid。`reason`：管线为何中断（正常时省略）。
    `version` 与 `exe`：守护进程的构建号与二进制路径，`keydial doctor` 会与自己的比对。
- **`brightness.json`**：`{"percent": 0-100}`，最近一次施加的外接显示器亮度，由 `brightness.lock`
  保护。CLI 与菜单栏 App 每次施加都会写它。CLI 从它出发做步进；菜单栏 App 在启动、显示器变化
  以及**每次打开菜单时**重新读显示器（读不到才回退到这个文件），所以 CLI 改动在你打开菜单的
  那一刻就会显示，而不是一个过期的滑块。内置屏幕不在这个文件里：那个电平归 macOS 所有，
  总是从 DisplayServices 读回。
- **`devices.json`**：`{"<设备 UID>": {"gain": 0-100}}`，每个固定电平输出上次的主音量。
  由守护进程独占：切换设备和退出时保存离开设备的电平，进入时恢复。读可以，守护进程运行时别写。
- **`daemon.lock`**：守护进程终生持有的单实例锁。探测它是权威的存活检查（`keydial doctor`
  和菜单栏 App 都这么做）。

## 故障排查

先跑 `keydial doctor`。它检查配置目录（用一次真实的原子写）、守护进程（通过锁文件，不受残留
文件影响）及其构建、音频管线、launchd、已知冲突 App，并对每个问题打印确切的修复方法。
它不检查辅助功能或输入监控授权——那两项体现在菜单栏 App 里（⚠︎ 徽标与修复条目）。

- **音量键没反应，但辅助功能里 KeyDial 显示已启用。** 重建后的过期授权，见
  [从源码构建](#从源码构建) 下的 ad-hoc 警告。菜单 → **修复音量键…** 一键修复。
- **菜单提示"音量控制已关闭。请检查权限…"。** 守护进程建不出 tap，需要给运行守护进程的那个
  App 授予"系统音频录制"。在此之前音频照常播放（fail-open），音量键会故意放行给 macOS，
  让你看到原生打叉 HUD 而不是假的反馈。
- **菜单提示"音量控制正在重启"。** 音频通路停了，KeyDial 正在自行重建，最长可能 5 分钟。
  期间声音照常播放，只是没有 KeyDial 的音量控制。
- **按键时灵时不灵。** 另一个媒体键 App（MonitorControl、BeardedSpice）可能先抢到了按键，
  菜单会在它们运行时警告。关掉它的音量键处理，或在它之后启动 KeyDial。
- **菜单栏图标变灰。** KeyDial 当前没有在控制音频。打开菜单：出问题的条目会说明原因，
  通常可直接点击修复。
- **亮度键无响应。** 首先怀疑 **输入监控** 授权（每次 ad-hoc 重建都会失效），菜单的
  **启用亮度键（输入监控）…** 一键授予。之后再检查 **使用亮度键** 与
  **亮度键跟随鼠标所在屏** 两个开关。只要该行可见，菜单里的滑块始终可用。

## 已知坑点

- **把虚拟音频设备设为默认输出**（Background Music、把 BlackHole 设为默认、eqMac）：
  退出或卸载它们。KeyDial 接管默认输出并重新渲染回去，会重放这段音频的虚拟设备会形成
  反馈回路。KeyDial 用无驱动的方式覆盖了同样的"软件音量"需求，所以它**替代** Background Music
  而不是与之共存。
- **"系统音频录制"权限按 responsible process 授予**：LaunchAgent 下是守护进程本身；
  菜单栏 App 拉起守护进程时，弹窗显示的是**那个 App** 的名字。每个 App 身份授权一次。
  ad-hoc 签名意味着每次重建都要重来；稳定的 "KeyDial Dev" 证书可以免掉。
- 在固定电平输出上，除非使用菜单栏 App（它会用自己的 HUD 替换），macOS 的音量 HUD 仍然是
  打叉那个。Karabiner/BTT 绑定改音量时没有任何 HUD。
- **AirPlay 音箱可以作为系统输出。** 在控制中心 → 声音里选 AirPlay 设备，KeyDial 就能像控制
  其他输出一样控制它（自动跟随默认输出）。它**碰不到**的是 App 内 AirPlay：Safari 视频或
  音乐/TV App 里的 AirPlay 按钮直接推流到音箱，不经过 Mac 的音频输出。任何基于 tap 的工具都
  够不到那条路径。
- **tap 是聚合设备的最后一个输入缓冲。** 聚合设备的输入缓冲依次是子设备自身的输入，再加上
  按 `taps` 顺序每个 tap 一个缓冲；只有一个全局 tap 时就是最后一个缓冲。已在真机（HDMI 输出）
  上验证；`daemon.log` 里首次回调的形状行（`in=N buffers (last tap: …, taps=1)`）可用来在
  其他设备上做同样的检查。

## 需要真机验证的部分

以下内容都有代码路径覆盖，但无法在只有构建环境的地方证明（没有音频硬件权限、没有按键事件）：

1. **音频链路** —— tap → 聚合设备 → IOProc → 设备，包括增益/静音是否听得出来、设备切换，
   以及杀掉守护进程后直连通路是否恢复（fail-open）。
2. **自带输入流的设备上的输入布局** —— 在音频接口上查看 `~/.config/keydial/daemon.log` 里的
   `first IO callback: in=… (taps=1)` 行（tap 必须仍是最后一个输入缓冲）。
3. **TCC 权限** —— 守护进程 responsible process 的系统音频录制、按键 tap 的辅助功能、
   HID 亮度路由的输入监控。
4. **按键捕获** —— 音量键（及 ⇧ Shift 的 1% 步进）无原生 HUD、亮度键、
   `kCGEventTapDisabledByTimeout` 之后 tap 自动恢复。
5. **DDC 亮度**（外接显示器）与亮度 HUD。

## 附录：用 Karabiner / BTT / skhd 绑定按键

<details>
<summary>Karabiner-Elements 复杂修改（音量键 → KeyDial）</summary>

粘贴到 `~/.config/karabiner/assets/complex_modifications/keydial.json`，
然后在 Karabiner → Complex Modifications → Add rule 里启用：

```json
{
  "title": "KeyDial volume keys",
  "rules": [
    {
      "description": "Hardware volume keys → KeyDial (F10/F11/F12 positions: mute/down/up)",
      "manipulators": [
        {
          "type": "basic",
          "from": { "consumer_key_code": "volume_increment", "modifiers": { "optional": ["any"] } },
          "to": [{ "shell_command": "$HOME/.local/bin/keydial up" }]
        },
        {
          "type": "basic",
          "from": { "consumer_key_code": "volume_decrement", "modifiers": { "optional": ["any"] } },
          "to": [{ "shell_command": "$HOME/.local/bin/keydial down" }]
        },
        {
          "type": "basic",
          "from": { "consumer_key_code": "mute", "modifiers": { "optional": ["any"] } },
          "to": [{ "shell_command": "$HOME/.local/bin/keydial mute" }]
        }
      ]
    }
  ]
}
```

如果你的键盘发的是普通功能键（开启了"将 F1、F2 等键用作标准功能键"），
把每个 `from` 换成 `{ "key_code": "f12" }` / `"f11"` / `"f10"`。

外接显示器亮度同理（Karabiner 在 HID 层抓这些键，低于菜单栏 App 的 tap 丢失它们的位置）：

```json
{
  "type": "basic",
  "from": { "consumer_key_code": "display_brightness_increment", "modifiers": { "optional": ["any"] } },
  "to": [{ "shell_command": "$HOME/.local/bin/keydial brightness up" }]
},
{
  "type": "basic",
  "from": { "consumer_key_code": "display_brightness_decrement", "modifiers": { "optional": ["any"] } },
  "to": [{ "shell_command": "$HOME/.local/bin/keydial brightness down" }]
}
```

</details>

同样的单行命令适用于任何能跑 shell 命令的地方：BetterTouchTool（Execute Shell Script →
`~/.local/bin/keydial up`）、skhd（`f12 : ~/.local/bin/keydial up`），或 Raycast 脚本命令。
