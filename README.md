# UlanziDriver — 不用 Ulanzi Studio 驱动 VibeKey (AU05)

Ulanzi VibeKey 是一个 AI 语音输入小键盘：1 个旋钮 + 3 个键（语音 / 确认 / 取消），通过 USB-C 接收器连接。
官方的 Ulanzi Studio 有 600 多 MB。这个仓库用一个约 130 KB 的守护程序 **vibekeyd** 取而代之。

- 每秒向接收器发心跳，解密按键事件（协议见 [docs/PROTOCOL.md](docs/PROTOCOL.md)）
- 按**前台应用**把按键映射成键盘快捷键，配置文件改完立即生效
- 语音键用**本地 whisper.cpp 模型**识别（中英混说比系统听写准），也可以改成接 macOS 系统听写
- 需要『辅助功能』权限（发按键），本地识别还要『麦克风』权限；不需要『输入监控』，不联网

> 仅在 macOS 27 / Apple Silicon（Mac mini）上测试过。

## 默认映射

| VibeKey | 发送 |
|---|---|
| 确认 | Return |
| 取消（短按） | Esc |
| 取消（长按 ≥0.6 秒） | 清空输入框：Claude App 里发 ⌘A ⌫，终端里发 ⌃E ⌃U |
| 旋钮右转 / 左转 | ↓ / ↑ |
| 旋钮按下 | Shift+Tab（Claude Code 里用来切换模式） |
| 语音 | 开始 / 结束录音，本地识别后粘贴（`voice_mode: "keys"` 时改为发 ⌃⌥⌘D 接系统听写） |

## 安装

```bash
git clone https://github.com/ycremar/UlanziDriver.git
cd UlanziDriver
./install.sh
```

前提：

1. **先退出 Ulanzi Studio**（或者直接卸载它）。它和 vibekeyd 同时运行会互相抢设备。
2. 有 Swift 编译器。没有的话先运行 `xcode-select --install`。

`install.sh` 会做这些事：

| 内容 | 位置 |
|---|---|
| 程序（和源码副本） | `~/Library/Application Support/vibekeyd/` |
| 开机自启 | `~/Library/LaunchAgents/com.local.vibekeyd.plist`（登录启动，崩溃后 5 秒内自动重启） |
| 配置（已存在则保留） | `~/.config/vibekey/config.json` |
| 日志 | `~/Library/Logs/vibekeyd.log` |

### 授予辅助功能权限

首次启动时系统会弹窗。请到 **系统设置 → 隐私与安全性 → 辅助功能**，打开 `vibekeyd`。
然后重启一次 vibekeyd：

```bash
launchctl kickstart -k gui/$(id -u)/com.local.vibekeyd
```

日志里出现「辅助功能权限: 已授予」就表示可以用了。

> **签名与授权**：`install.sh` 会自动用钥匙串里有效的 Apple Development 证书签名（跳过已吊销的；也可用 `VIBEKEYD_SIGN_ID=<SHA-1>` 指定），
> 这样重新编译后授权仍然有效，只需授权一次。查看证书：`security find-identity -v -p codesigning`。
> 没有证书时会退回临时签名，那样**每次重新编译后授权都会失效**，要在辅助功能列表里用「−」删掉 vibekeyd 再「+」重新添加，然后 kickstart。
> ⚠️ 不要用已吊销的证书签名：macOS 会把程序当成恶意软件直接杀掉并移进废纸篓。

### 语音键：本地识别（默认）

```bash
brew install whisper-cpp
mkdir -p "$HOME/Library/Application Support/vibekeyd/models"
curl -L -o "$HOME/Library/Application Support/vibekeyd/models/ggml-large-v3-turbo-q5_0.bin" \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin   # 约 550 MB
```

想要更准一点可以换完整版 `ggml-large-v3-turbo.bin`（约 1.6 GB），把配置里 `whisper.model` 改成它。

第一次按语音键时系统会请求**麦克风**权限，允许后再按一次。

| 操作 | 效果 |
|---|---|
| 按一下语音键 | 「叮」开始录音（用 AU05 接收器上的麦克风） |
| 说话中 | **草稿直接出现在输入框里**，用系统语音识别（和系统听写同一个引擎）一个字一个字地出 |
| 再按一下 | 「啵」结束；对整段录音重新识别一次，约 1 秒后用**准确版替换草稿**（剪贴板原内容会恢复） |
| 按住语音键说话（超过 1.5 秒），松手 | 同上（`whisper.hold_to_talk_seconds` 可调，0 = 关闭） |
| 录音中按**确认** | 结束、粘贴，然后自动回车发送 |
| 录音中按**取消** | 放弃这段录音，并删掉已经打出的草稿 |

注意：录音期间不要手动打字或移动光标，草稿是靠「退格 + 粘贴」维护的，光标位置变了会删错字。
想要不碰输入框，把 `whisper.live` 改成 `"hud"`：草稿显示在屏幕上方的预览框里，说完后只粘贴准确版。

第一次用会弹「语音识别」权限（系统设置 → 隐私与安全性 → 语音识别）；没给权限时草稿自动改用 whisper（约每秒刷新一次）。`whisper.draft_engine` 设成 `"whisper"` 可以强制用 whisper 出草稿。

最近一次录音会存在 `~/Library/Application Support/vibekeyd/last.wav`（每次覆盖），识别出问题时可以用 `vibekeyd --transcribe` 复现。

提高准确度：把你常说的英文术语、人名、项目名写进配置的 `whisper.prompt`，模型会倾向于这样拼写。
还拼错的词用 `whisper.replace` 在识别后替换，例如 `{"Cloud Code": "Claude Code", "Chat GPT": "ChatGPT"}`
（不区分大小写、按整词匹配，`Claud` 不会误伤 `Claude`；如果你从来不说 cloud，也可以加 `"Cloud": "Claude"`）。
调试：`vibekeyd --transcribe 某个.wav` 直接识别一个文件；`vibekeyd --dry-run -v --simulate 某个.wav`（16 kHz 单声道）把文件当麦克风输入，演示草稿和最终替换；日志里有每次的录音时长和识别用时
（识别出的文字只在 `-v` / `--dry-run` 时写进日志）。

### 语音键接系统听写（`voice_mode: "keys"`）

1. 系统设置 → 键盘 → **听写**：打开；**麦克风来源**选 `AU05`（或"自动"）。
2. **快捷键** → **自定…** → 在实体键盘上按 **⌃⌥⌘D**（Control+Option+Command+D）。
   系统设置的录制框不接受单独的 F 键，所以用这个组合。
3. 之后按一下语音键开始说话，再按一下（或停顿一会儿）结束。

说错了想重来：**长按取消**清空输入框。

小贴士：要**等听写的麦克风图标消失后**再按确认。听写还没结束就回车，开着中文输入法时偶尔会让文字重复输入一次。

想换成别的方案（比如本地 whisper.cpp），把配置里的 `voice` 改成那个方案的快捷键就行。

## 验证

在「终端」App 里运行 `cat -v`，依次按各个键，应该看到：

| 键 | 显示 |
|---|---|
| 确认 | 换行 |
| 取消 | `^[`（只有一个，松手时出现） |
| 右转 / 左转 | `^[[B` / `^[[A` |
| 旋钮按下 | `^[[Z` |

## 配置

`~/.config/vibekey/config.json`（示例见 [config/config.example.json](config/config.example.json)）：

```json
{
  "default": {
    "voice": "ctrl+alt+cmd+d",
    "confirm": "return",
    "cancel": "escape",
    "knob_press": "shift+tab",
    "knob_right": "down",
    "knob_left": "up"
  },
  "long_press_ms": 600,
  "apps": {
    "com.anthropic.claudefordesktop": { "cancel_long": "cmd+a delete" },
    "com.apple.Terminal": { "cancel_long": "ctrl+e ctrl+u", "knob_press": "none" }
  }
}
```

- 程序会按前台应用的 **bundle id** 查 `apps`，某个键在那里没写，就回退到 `default`。
- 写法：`return` `escape` `tab` `space` `up` `down` `left` `right` `pageup` `pagedown` `home` `end`
  `f1`–`f20` `a`–`z` `0`–`9` 和常见符号；修饰键用 `cmd+` `shift+` `ctrl+` `alt+`（`opt+`）`fn+` 组合。
  `none` 表示不发送。
- 一个动作可以是**多个按键**，用空格分隔，依次发送：`"cmd+a delete"`。
- **长按**：给 `voice` / `confirm` / `cancel` / `knob_press` 加一个 `<控件>_long` 项（如 `cancel_long`），
  按住超过 `long_press_ms`（默认 600）就触发它。配了长按的键，短按的动作改成**松手时**发送；
  没配长按的键还是按下即发、可以按住。
- `voice_mode`：`whisper` 本地识别；`keys` 语音键只发 `voice` 里的快捷键。
- `whisper`：`model` 模型路径、`language`（`zh` / `en` / `auto`）、`prompt` 提示词、`mic` 麦克风名称（包含即可，找不到用系统默认）、`max_seconds` 单次最长录音（默认 120）、`replace` 识别后替换表、`hold_to_talk_seconds` 按住说话的判定时长（默认 1.5）、`live` 草稿显示方式（`inline` 输入框里 / `hud` 预览框 / `off` 不显示，默认 inline）、`draft_engine` 草稿引擎（`apple` 系统语音识别 / `whisper`，默认 apple）、`apple_locale` 系统识别的语言（默认 `zh-CN`）、`preview_interval` whisper 草稿的刷新间隔秒数（默认 1）、`pause_ms` 草稿断句的停顿（默认 600，停顿前的句子草稿定下来不再反复识别）、`max_segment_seconds` 单句最长（默认 15）、`cli` whisper-cli 路径（默认自动找）。
- 查某个应用的 bundle id：`osascript -e 'id of app "应用名"'`
- 保存后**下一次按键时**自动重新加载，不用重启。

控件名：`voice` `confirm` `cancel` `knob_press` `knob_right` `knob_left`，以及前四个的 `_long` 版本。

## 日常使用与维护

```bash
# 状态
launchctl print gui/$(id -u)/com.local.vibekeyd | grep -E 'state|pid'
tail -f ~/Library/Logs/vibekeyd.log

# 重启 / 停止 / 重新启用
launchctl kickstart -k gui/$(id -u)/com.local.vibekeyd
launchctl bootout   gui/$(id -u)/com.local.vibekeyd
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.local.vibekeyd.plist

# 调试：前台运行，打印每个按键和前台应用，不真正发送按键
launchctl bootout gui/$(id -u)/com.local.vibekeyd
"$HOME/Library/Application Support/vibekeyd/vibekeyd" --dry-run -v

# 卸载（配置保留；加 --purge 一并移到废纸篓）
./uninstall.sh
```

命令行参数：`-v` 打印所有报文；`--dry-run` 只打印不发送；`--selftest` 只做 TEA 自检；`--transcribe 文件.wav` 只做一次识别。

`uninstall.sh` 会把安装目录（包括 `models/` 里的模型）一起移到废纸篓。

### 升级固件

固件升级只能通过 Ulanzi Studio 完成：

1. `launchctl bootout gui/$(id -u)/com.local.vibekeyd`
2. 从 Ulanzi 官网安装 Studio，完成升级后退出（也可以再卸载）
3. `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.local.vibekeyd.plist`
4. 用 `cat -v` 验证。如果失灵，看下面的排查。

### 故障排查

| 现象 | 排查 |
|---|---|
| 按键完全没反应 | 看日志：是否「接收器已连接」？Ulanzi Studio 是不是又在运行（`pgrep -x UlanziDeck`）？设备是不是在待机？（按任意键唤醒） |
| 语音键只响「咚」（错误音） | 看日志：缺 whisper-cli / 模型，或没有麦克风权限（系统设置 → 隐私与安全性 → 麦克风） |
| 识别出来是繁体或全英文 | 调整 `whisper.prompt`，或把 `language` 固定为 `zh` |
| 日志正常但不出字 | 辅助功能权限失效了：在设置里用「−」删掉 vibekeyd 再「+」重新添加，然后 kickstart |
| 某个应用里行为不对 | 用 `--dry-run -v` 看前台 bundle id 和实际发送的键，再调整 `apps` |
| 固件升级后失灵 | 停掉 vibekeyd，运行 `python3 tools/au05_proto.py 60` 看明文。如果解出来是乱码，说明密钥或协议变了，参考 [docs/PROTOCOL.md](docs/PROTOCOL.md) 重新分析 |

## tools/ 调试脚本

都只依赖系统自带的 Python 3（用 ctypes 调用 IOKit，不需要 pip）。运行前先停掉 vibekeyd。

| 脚本 | 作用 | 权限 |
|---|---|---|
| `au05_sniff.py [秒]` | 读两个 HID 接口的输入值（键盘 / 媒体键 / 厂商） | 需要给运行它的终端开『输入监控』 |
| `au05_raw.py [秒]` | 打印厂商接口的原始密文 | 无 |
| `au05_proto.py [秒]` | 发心跳并解密，打印按键事件 | 无 |

## 声明

与 Ulanzi 无关，非官方。协议是为了在自己的设备上实现互操作，通过分析官方软件得出的。使用风险自负。
