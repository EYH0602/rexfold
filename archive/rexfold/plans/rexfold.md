# RexFold：macOS 本地服务与 CLI 分发计划

**Date:** 2026-11-30
**Status:** Approved（2026-11-30）

## TL;DR

把 Refuto 原型做成 RexFold，提供 `rexfold` CLI 和本地后台服务。Rex.app 只添加一次 **Projects** Host；以后在左上角按项目切换，顶部继续用原生 Tab 和窗格。终端进程留在各自机器上的 Rex Server，远端不用装新程序。公开发布前，必须确认原型复用的 Herdrex 协议代码可以再分发，或按公开协议独立实现替代代码。

## Problem（现状与目标）

同一个项目可能在本机和多台远端机器上同时运行。Rex 先按机器（Host）分组，再列出每台机器的会话（Session）。用户要从一个项目会话里直接打开各台机器的 Tab，不必逐台切换或搜索。

Refuto 原型用一个 Go 进程提供虚拟 Rex Host 和一个项目 Session。它读取来源会话，用 Tab 和窗格 ID 找到对应的机器，再通过 Rex 协议转发输入、输出和操作。原型位于 `~/.local/share/rex-projects-poc.CcF48A`。目前通过启动参数指定来源，还没有多项目配置、来源重连或安装流程。

## Constraints（边界）

- 首发支持 macOS 上的 Rex.app。来源是用户已经能访问的 Rex Server：本机用 Unix socket，远端用已获授权的 Rex 地址。无需修改 Rex.app、开启 Remote Control 或给来源机器装额外组件。
- 服务只监听 `127.0.0.1`，只接受同一系统用户的连接，并拒绝浏览器发起的连接。客户端校验失败就拒绝，不提供关闭校验的选项。终端输入和关闭操作都能影响真实任务，不开放局域网或公网入口。
- 首发只聚合 Rex 终端 Tab，通过原生 Host 入口接入。非终端窗格、跨 Tab 拖窗格、跨机器迁移进程和多人共享不在首发范围内。
- 弹出关闭确认前记下要关闭的来源 Tab 或窗格 ID；确认后只关闭这个目标，即使期间焦点或顺序变了。取消、超时或断线都不触发关闭。来源未返回结果时，不自动重试。
- 分发前核对复用代码的许可证与版权声明。[Herdrex 仓库的 GitHub 元数据未标出许可证](https://api.github.com/repos/elonnzhang/Herdrex)。没有明确许可，不公开发布含该代码的源码或二进制。

## Proposed approach（方案）

### 一个 Host，多个项目 Session

每台 Mac 运行一个服务。Rex.app 看到 **Projects** Host，每个项目在这个 Host 下显示为一个 Session。创建项目时生成并保存稳定的 ID；改名、调顺序、加机器或重启都不更换 Host 或 Session ID。用户只在第一次用 [Add Remote Host](https://www.superlogical.com/rex/docs/reference/mac-actions#action-client-host-add) 添加 CLI 打印的地址，之后直接从左上角切项目。

项目配置保存名称，以及每个来源的别名、地址和会话 ID。向导列出来源会话供用户选择；保存后按 ID 连接，会话改名不影响查找。项目引用整个来源会话：在来源里新建的 Tab（包括直接在 Rex 原 Host 下新建的）会出现在所有引用它的项目末尾。同一个来源会话可以加入多个项目。各项目有自己的 Tab 顺序，改名、分屏和关闭则同步到所有引用该会话的项目。项目状态分开存储，写入时先写临时文件再替换。配置和状态不存终端内容、按键或凭据。

### 哪些操作只在项目里生效？

| 操作 | 预期行为 |
|---|---|
| 选中、拖动顶部 Tab | 焦点和排序只影响项目视图。顺序按项目保存，不改来源会话的 Tab 顺序。 |
| 自动标题与改名 | 自动标题显示机器别名、前台程序和工作目录。手动改名只把原始名称写回来源，清空后恢复自动标题。 |
| 新建 Tab | 在 Rex 的弹窗中选机器；新终端在对应的来源会话启动。 |
| 分屏、拖动分割线、拖动或交换窗格 | 将操作发给当前 Tab 的来源会话。同一 Tab 内移动窗格不会重启进程。 |
| 关闭 Tab 或窗格 | 确认后结束来源终端里的程序。关闭最后一个窗格时移除该 Tab，其他项目同步更新。 |

### CLI 和服务怎么运行？

下面的命令是拟议接口。`init` 生成配置并选定端口；`start` 注册 macOS 用户级 `launchd` 服务（登录后自动启动），并打印固定的连接地址。端口被占用时 `start` 报错退出，不换用随机端口，因为换端口会让 Rex.app 已添加的 Host 失效。`stop` 停止并取消自启动，只停本地中转，来源终端继续运行。`doctor` 分别报告来源地址、会话 ID、访问权限和协议版本的检查结果。

```sh
rexfold init
rexfold start
rexfold doctor
rexfold stop
```

每个来源独立连接。一台机器断线时，服务保留它的 Tab、标记离线并禁用写操作。其他来源继续工作。重连后读取来源会话和布局，再恢复操作；保留已有 Tab 的项目顺序，新 Tab 放到末尾。只有重新读到来源会话并确认 Tab 已消失后，才从项目里删除它。

## Alternatives considered（备选方案）

[Rex Lua](https://www.superlogical.com/rex/docs/customize/actions.md) 可以加命令、快捷键和选择框；[Block 插件](https://www.superlogical.com/rex/docs/reference/cli#rex-server-run) 可以扩展窗格类型。这两类公开接口都没有接管原生 Host / Session 列表的入口。插件以后可以作为启动或跳转入口，但不承担跨机器聚合，也不是安装前提。

用 Ghostty、libghostty 或 SSH/tmux 另做界面，需要自己实现项目切换、Tab 和窗格交互。这和保留 Rex 原生体验的目标相反，不走这条路。

## Tradeoffs（取舍）

本地服务保留了 Rex 原生界面，但它依赖 Rex 客户端与服务端的协议。发布版要标出已验证的版本，启动时检查能力，并用真实 Rex.app 补一次拖动、弹窗和重连验证。遇到不兼容版本，要明确拒绝受影响的操作，不把失败显示成成功。服务只声明自己实现的能力：原型的 `block_creator.list` 只返回终端一种窗格类型，不转发来源的完整列表。保留一条大回复用例，确认 Rex.app 收到能力列表后不会断线。

同一个真实 Tab 如果出现在两个项目里，关闭一次就会从两个项目消失。首发不支持只从某个项目隐藏 Tab 并保留任务。

访问控制分两层，缺一不可。第一层：原型用 macOS 的 `lsof` 确认 TCP 连接来自同一个系统用户，这能挡住其他用户，但挡不住同一用户运行的浏览器。第二层挡网页：原生 Rex 客户端握手时不带 `Origin`，浏览器的 WebSocket 握手一定带，所以服务拒绝所有带 `Origin` 的握手，并只接受 `Host` 为本服务地址的请求。发布前要确认真实 Rex.app 确实不发 `Origin`，并用测试验证其他用户、跨站网页和 DNS 重绑定页面都不能操作终端。

## Migration（迁移 Refuto）

把 Refuto 的来源别名、会话 ID 和 Tab 顺序导入首个项目。真实机器地址和个人路径只留在本机配置里，仓库示例用虚构值。切换前记录 Tab 和窗格 ID、顺序，以及当前中转地址。优先复用该地址和现有 Host / Session ID，让 Rex.app 重连后仍能打开 Refuto。

先用临时会话验收，再替换运行中的 Refuto 中转，不重启任何来源 Rex Server。切换后逐项比对布局和 ID，并确认 Rex.app 能连上。失败时恢复旧中转和顺序文件；回滚不关闭或重建任何真实终端。

## Next Steps

1. **解决授权并建独立仓库。** 仓库名用 `rexfold`。确定可以复用的代码范围，或替换无明确许可的协议实现。移除原型中的个人路径、Host 和 Session 绑定，保留已有集成用例作为回归基线。验收：仓库中每个文件的来源和许可证有记录；原型的集成用例在新仓库通过。
2. **交付多项目配置和本地 CLI。** 实现 `init`、`start`、`doctor`、`stop`；保留稳定的 Host / Session ID。验收：空配置的 Mac 可以添加两个独立项目，Rex.app 只注册一个 Host，重启后顺序和项目身份不变。
3. **补齐断线和权限测试。** 验收：一台来源断线时另一台仍能收发，重连后布局恢复；取消关闭不会影响任务；拖动保留原终端连接；其他系统用户和网页不能调用终端控制接口。
4. **迁移 Refuto 后再发布。** 在真实 Rex.app 验证新建、关闭、改名、排序、分屏、拖窗格和重连。先在 GitHub Releases 发布经 Developer ID 签名和 Apple 公证的 macOS 二进制、校验和与安装说明，未经公证的下载会被 Gatekeeper 拦下；再加 Homebrew 安装渠道。
