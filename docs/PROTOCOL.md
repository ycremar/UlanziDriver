# Ulanzi VibeKey (AU05) USB 接收器协议笔记

基于 Ulanzi Studio v3.4.16（macOS）分析，接收器固件版本未知（2026-12 购买）。

## USB / HID 描述

| 项目 | 值 |
|---|---|
| VendorID / ProductID | `0xFFF1` / `0x00DD` |
| 产品名 / 厂商名 | `AU05` / `AU05` |
| 音频 | 标准 USB Audio 麦克风，2 声道 48 kHz（免驱） |

接收器有两个 HID 接口：

**接口 A — 标准复合设备**（macOS 自带驱动接管）

```
05 0C 09 01 A1 01 85 01 ...  Report 1: Consumer Control（16 位 usage）
05 01 09 02 A1 01 85 02 ...  Report 2: 鼠标（5 键 + X/Y + 滚轮 + 横向滚动）
05 01 09 06 A1 01 85 03 ...  Report 3: 标准 8 字节键盘
```

实测：只有「取消」键在**主机没有心跳时**会从这里发出 `Esc`（usage 0x29）。
其余按键都不经过这个接口。读取它需要『输入监控』权限。

**接口 B — 厂商自定义**（UsagePage `0xFFFC`，Usage `1`）

```
06 FC FF 09 01 A1 01 85 55 09 02 15 00 26 FF 00 75 08 95 3F 81 02
09 03 15 00 26 FF 00 75 08 95 3F 91 02 C0
```

Report ID `0x55`，输入 / 输出各 63 字节。macOS 上读写这个接口**不需要**『输入监控』权限。

## 加密

- 算法：标准 **TEA**，32 轮，delta `0x9E3779B9`，ECB 模式，小端 32 位字。
- 密钥：`Ulanzi_Studio.dylib` 中的 `_gaui_custom_encrypt_keys`（`__DATA,__data`）：

  ```
  k = { 0xCAA5BACA, 0xBC2A8A6D, 0xCA5A9EBA, 0x9BB88BCA }
  ```

- 相关函数：`_encode` / `_decode`（单块）、`_encrypt_data` / `_decrypt_data`（按 8 字节块循环）、
  `+[MessageHelper encodeMessage:]` / `decodeMessage:`。
- 发送：64 字节明文整体加密 → 前面加报告 ID `0x55` → 只发前 63 字节密文（最后一块被截断，
  因为内容都很短，不影响）。
- 接收：去掉 `0x55`，按 8 字节块解密前 56 字节即可。
- 自检：全零块加密后为 `38 90 C4 99 A3 60 AA AD`。

## 心跳（必须）

主机必须约每秒发送一次心跳，接收器才会转发按键事件。没有心跳时，接收器只每隔 3–10 秒发一条状态报文。

```
明文: 06 01 23 00 01 00 00 ... (共 64 字节)
来源: +[MessageHelper deviceHeartbeatMessage]
```

接收器会回显同样的明文 `06 01 23 00 01` 作为确认。

## 接收报文（明文）

| 前缀 | 含义 |
|---|---|
| `8B 10 cc ss ii` | 按键事件：`cc`=键码，`ss`=1 按下 / 0 松开，`ii`=物理序号 |
| `8B 0D 00 ...` | 语音键按下后偶尔出现，用途未知，忽略 |
| `06 01 23 00 01` | 心跳确认 |
| `0B 7B xx 0F 00 64 ...` | 设备状态（电量 / 连接等），未细究 |

按键码（恰好是 HID 键盘 usage F19–F24）：

| cc | 键 | ii | 事件 |
|---|---|---|---|
| `0x6E` | 旋钮按下 | 3 | 按下 + 松开 |
| `0x6F` | 语音 | 0 | 按下 + 松开（长按时两者间隔就是按住时长） |
| `0x70` | 确认 | 1 | 按下 + 松开 |
| `0x71` | 取消 | 2 | 按下 + 松开 |
| `0x72` | 旋钮右转 | 4 | 每格一次，只有按下 |
| `0x73` | 旋钮左转 | 5 | 每格一次，只有按下 |

## 其它已知但未用到的消息

均来自 `MessageHelper` / `KehwinDevice` 的符号名，供以后扩展：

- `getDeviceActiveMessage` — 明文 `06 03 0A 01 ...`
- `getDongleVersionMessage` — 明文 `06 02 03 01 ...`
- `dongleAuthMessage:` — 明文 `06 02 05 01 <n&0xF> <u32 LE> ...`
- 固件升级：`dongleUpgrade*` / `deviceUpgrade*` 一组消息
- `Ulanzi_Studio.dylib` 中的 ObjC 方法类型串里有完整的结构体布局
  （`st_small_base_com_msg`、`key_shortcut_mode_cfg_t`、`mic_sbc_data_t` 等），
  可以用 `strings -a Ulanzi_Studio.dylib | grep st_small_base_com_msg` 查看。

## 复现分析的方法

```bash
cd "/Applications/Ulanzi Studio.app/Contents/Frameworks"
nm -arch arm64 Ulanzi_Studio.dylib | grep -E 'MessageHelper|crypt|encode|decode'
otool -arch arm64 -tV Ulanzi_Studio.dylib > /tmp/dis.txt     # 反汇编
otool -arch arm64 -s __DATA __data Ulanzi_Studio.dylib | grep 4e748   # 密钥所在地址（随版本变化）
```

如果固件或 Studio 升级后按键失灵，优先检查：密钥是否变了（重新找 `_gaui_custom_encrypt_keys`）、
心跳明文是否变了（`deviceHeartbeatMessage`）、按键码是否变了（用 `tools/au05_proto.py` 看明文）。
