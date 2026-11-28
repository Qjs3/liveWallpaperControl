# Live Wallpaper Control

动态壁纸控制。

![screenshot](screenshot.png)

DMS 控制中心磁贴，用来控制正在运行的 **linux-wallpaperengine-gui**：

- 开 / 关动态壁纸
- 上一个 / 下一个
- 从壁纸库中选择壁纸（带搜索和预览图）
- 壁纸列表本地缓存；右上角按钮手动刷新

插件不自己启动 `linux-wallpaperengine`，所有操作都通过 GUI 的本地 socket 完成，所以不会和 GUI 抢进程。

## 依赖

- DMS（dux-shell）>= 2.1.0
- `linux-wallpaperengine-gui` 正在运行（托盘或窗口都行）
- GUI 版本需要带控制 socket（当前 r335 已支持）
- `linux-wallpaperengine` 引擎
- Steam 创意工坊 431960 里有壁纸

> 如果同时启用了 `linuxWallpaperEngine` 插件，建议先停用它，避免两个插件同时管理引擎。

## 安装 / 启用

插件目录：

```text
~/.config/dms/plugins/liveWallpaperControl/
```

1. `dms ipc call plugin-scan scan`
2. 设置 → 插件 → 启用 **Live Wallpaper Control**
3. 打开控制中心编辑模式，添加 **Live Wallpaper Control** 磁贴
4. 点击磁贴开关；点展开箭头进入详情页

## 工作方式

GUI 会在下面这个位置提供控制 socket：

```text
$TMPDIR/linux-wallpaperengine-gui.sock
```

（通常就是 `/tmp/linux-wallpaperengine-gui.sock`）

插件使用以下 GUI 方法：

| 方法 | 用途 |
| --- | --- |
| `get-config` | 读取屏幕和当前壁纸 |
| `load-wallpapers` | 获取壁纸列表、标题和预览图 |
| `get-screens` | 获取已连接屏幕 |
| `write-config` | 写回选中的壁纸 |
| `apply-wallpapers` | 应用壁纸 |
| `kill-all-wallpapers` | 关闭壁纸 |

插件还会监听：

```text
~/.config/linux-wallpaperengine-gui/config.json
```

在 GUI 里换壁纸后，DMS 磁贴会自动更新标题。

## 切换规则

“上一个 / 下一个”会：

1. 按标题排序壁纸库；
2. 以第一块已连接屏幕当前壁纸为起点；
3. 把所有已连接屏幕的 `wallpaper` 都改成目标壁纸；
4. 如果当前是开启状态，立即调用 `apply-wallpapers`；如果已关闭，只保存选择。

非连接屏幕的配置保持不变，重新接上显示器时不会被覆盖。

## 选择壁纸

详情页下方是壁纸列表，支持：

- 标题 / Workshop ID 搜索
- 预览图
- 当前壁纸高亮
- 点击即应用（会同时开启动态壁纸）

## 缓存与刷新

- 第一次打开时会从 GUI 读取完整壁纸库，并缓存到 DMS 插件设置里。
- 之后每次打开控制中心直接读取缓存，列表立即显示，不再等待 `load-wallpapers` 扫描。
- 每次 DMS 启动后的第一次打开，会在后台静默刷新一次缓存（不阻塞界面）。
- 详情页右上角的刷新按钮会手动重新扫描壁纸库；在 Steam 新增或删除壁纸后点它。
- 手动刷新成功后会提示“壁纸列表已刷新”。

缓存键名：`liveWallpaperControl.wallpaperCache`（在 `~/.config/dms/plugin_settings.json` 中）。

## 状态判断

“是否开启”通过扫描 `/proc/*/exe` 判断是否存在 basename 为 `linux-wallpaperengine` 的进程（排除 `linux-wallpaperengine-gui`）。

## 翻译

插件自带：

```text
translations/zh_CN.json
translations/en.json
```

所有文案都通过 `I18n.trFor("liveWallpaperControl", ...)` 读取，跟随 DMS 语言设置切换。

## 常见问题

**磁贴显示 “GUI 未运行”**

先启动 `linux-wallpaperengine-gui`。插件不会自动拉起 Electron 程序。

**切换后 GUI 窗口里还是旧壁纸**

控制 socket 只负责应用壁纸，GUI 界面不一定会实时刷新；重新打开 GUI 或切换页面即可。

**关闭后壁纸又回来了**

GUI 里如果有正在运行的播放列表，定时器会再次应用壁纸；先在 GUI 里停止播放列表。

**GUI 版本更新后失效**

控制 socket 是 GUI 的内部接口，升级后方法签名可能变化。先确认 socket 存在：

```bash
ls -l /tmp/linux-wallpaperengine-gui.sock
```

## 关于代码

本插件的部分代码由生成式 AI 辅助编写，并经过本地实际测试与调整。使用或修改前建议自行审查代码。
