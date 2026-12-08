# PortBridge

PortBridge 通过 SSH 本地端口转发，让你在客户端电脑的浏览器里访问服务器上的服务。一个窗口可以管理多条转发规则，每条规则都能单独连接、断开或删除。比如，Jupyter 只监听服务器的 `127.0.0.1:8888`，你仍然可以在自己的电脑上通过 `http://localhost:18888/` 打开它。

<img src="docs/preview.png" alt="macOS 上的 PortBridge 主窗口，将本地 18888 端口转发到 my-server 的 8888 端口" width="703">

## 📦&ensp;下载

从 [Releases](https://github.com/ChuanyangMa/PortBridge/releases/latest) 下载对应版本。

| 平台 | 下载 |
| --- | --- |
| Windows x64 | [下载 EXE](https://github.com/ChuanyangMa/PortBridge/releases/latest/download/PortBridge.exe) |
| Mac（Apple 芯片和 Intel） | [下载 DMG](https://github.com/ChuanyangMa/PortBridge/releases/latest/download/PortBridge.macOS-universal.dmg) |

Windows 版支持 Windows 10 和 11，需要 .NET Framework 4.8 和 OpenSSH 客户端。下载后双击 `PortBridge.exe` 即可运行。

Mac 版需要 macOS 14 或更高版本。打开 DMG，将左侧的 PortBridge 拖入右侧的「应用程序」。PortBridge 是个人开发的小工具。Apple 公证需要按年支付开发者会员费，所以 Mac 版目前采用 ad hoc 签名，暂时还没做公证。如果是从本项目的 GitHub 发布页下载的，首次打开时可能会看到「Apple 无法验证」的提示。先点「完成」，再到「系统设置 → 隐私与安全性」里找到 PortBridge，点「仍要打开」。

## 🔌&ensp;建立连接

1. 在客户端电脑的终端运行 `ssh my-server`，把 `my-server` 换成你的 SSH 主机别名或 `用户@主机`。首次连接时先核对服务器指纹。PortBridge 使用非交互式 SSH，配置好密钥或 SSH agent 后，可以用 `ssh -o BatchMode=yes my-server exit` 检查登录。
2. 在 **SSH 主机** 中选择或输入同一台服务器。以上面的 Jupyter 为例，**本地端口**填 `18888`，**远端端口**填 `8888`，**网页地址**保留 `/`。服务器上的服务需已启动，SSH 服务端需允许本地端口转发。
3. 点击 **连接转发**。状态变为「已连接」后，点击 **打开网页**，或在浏览器中访问 `http://localhost:18888/`。如果本地端口已被占用，换一个空闲的本地端口即可。

## 🗂️&ensp;管理转发

- 点击 **新增转发** 可以为同一台或另一台服务器配置端口。新规则沿用当前主机，端口留空，网页路径默认为 `/`。
- 点击 **−** 会先取消正在建立的连接或断开已建立的转发，再删除选中的规则。其他规则继续运行。如果本地已有匹配的独立 OpenSSH 转发，PortBridge 会只读复用它，删除规则后原有转发仍然可用。
- 关闭窗口或系统休眠时，PortBridge 会结束自己创建的转发。下次打开时会恢复规则和上次选中的项目，由你决定连接哪一条。

<details>
<summary>配置文件与默认值</summary>

主机列表来自客户端电脑上的 OpenSSH 配置，也可以直接输入主机名。首次使用时，主机和端口默认留空。如需自定义默认主机或网页路径，可以在 `PortBridge.app` 或 `PortBridge.exe` 旁新建 UTF-8 编码的 `PortBridge.ini`。

```ini
Host=my-server
PagePath=/
```

规则保存在当前用户的配置目录中。

| 平台 | 配置文件 |
| --- | --- |
| Windows | `%LOCALAPPDATA%\PortBridge\Forwardings.json` |
| macOS | `~/Library/Application Support/PortBridge/Forwardings.json` |

如果规则文件损坏或格式无法识别，PortBridge 会提示并保留原文件。修复文件，或将它移到别处备份，再打开 PortBridge 即可恢复保存。

</details>

## 🛠️&ensp;构建与测试

在仓库根目录运行以下命令。

**Windows** 使用 .NET SDK 构建（已验证 .NET 10 SDK）。项目从 NuGet 还原 .NET Framework 4.8 参考程序集，在 macOS 上也能交叉编译 Windows x64 版。输出文件为 `Windows-源码/bin/Release/net48/PortBridge.exe`。

```sh
dotnet build "Windows-源码/PortBridge.csproj" -c Release
dotnet run --project "Windows-源码/checks/ConfigurationTests.csproj"
```

**macOS** 需要 Xcode Command Line Tools。构建脚本生成通用应用 `macOS-源码/dist/PortBridge.app`，同时包含 Apple 芯片和 Intel 架构。

```sh
bash macOS-源码/build.sh
bash macOS-源码/checks/configuration.sh
```

如需制作与发布页相同布局的 DMG，在 Mac 上安装 `dmgbuild` 后可运行以下命令。

```sh
dmgbuild -s packaging/dmg.py PortBridge macOS-源码/dist/PortBridge.macOS-universal.dmg
```

## 📄&ensp;许可证

PortBridge 使用 [MIT 许可证](LICENSE)。
