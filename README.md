# AutoLoad Excel (macOS)

专为 **AI 频繁写入 Excel 表格** 场景打造的 macOS 原生低功耗自动重载工具，深度联动 **Microsoft Excel** 与 **访达 (Finder)**。

当你在访达中选中任意 Excel / 表格文件时，右侧预览栏和右键「快速操作」会自动出现 **AutoLoad Excel** 选项。通过它打开的工作簿一旦被外部程序（如 AI、Python `openpyxl`/`pandas`、脚本等）修改并写入完成，就会自动在 Microsoft Excel 中无缝重载最新数据，无需手动关闭再重新打开。

---

## 核心特性与低功耗架构

- **访达原生三入口**：仅在选中表格文件（`.xlsx` / `.xlsm` / `.xls` / `.xlsb` / `.xltx` / `.xltm` / `.csv` / `.tsv` / `.ods`）时可用，不抢占双击默认打开方式（`LSHandlerRank = Alternate`）：
  1. **访达右键菜单** → `打开方式` → `AutoLoad Excel`
  2. **访达右键菜单** → `快速操作` → `AutoLoad Excel`
  3. **访达右侧预览栏底部** 的「快速操作」`AutoLoad Excel` 按钮
- **极致低 CPU / 内存 / 功耗**：
  - **纯原生 Swift 编译**（零 Python/Node/Electron 运行时依赖），单实例共享进程，物理内存占用仅约 **10 MB**。
  - **内核级 `FSEvents` 监听父目录**：空闲时 **0.0% CPU**，无轮询空转；并运行在 Apple Silicon 能效核（`.utility` / `.background` QoS），完全不阻碍系统睡眠与 App Nap。
  - **按需启动、用完即退**：利用 Microsoft Excel 的 `~$` 锁文件消失事件与 `NSWorkspace` 应用退出通知实现**零轮询关闭检测**；所有被监听的工作簿关闭或退出 Excel 后，后台进程自动退出（**空闲 0 MB 内存、0% CPU**）。
- **AI 写入场景深度防护**：
  - **兼容覆盖写与原子替换**：监听父目录而非单个文件描述符，无论是 `openpyxl` 原地覆写还是 `tmp + os.replace` 原子替换（inode 变更）都能稳定捕获。
  - **防半写入损坏**：对 `.xlsx`/`.xlsm`/`.xlsb`/`.ods` 执行 O(1) 级 ZIP 头与 EOCD 尾记录完整性校验，确保 AI 完全写完后才触发刷新，避免 Excel 报文件损坏。
  - **SHA-256 去重与防自刷新**：硬件加速流式 `CryptoKit.SHA256` 跳过无实质变更的元数据事件；识别 Excel 自身的 `.sb-` 安全保存过程，你在 Excel 里按 `Cmd+S` 不会触发多余重载。
  - **无损体验与防误覆盖**：
    - 重载时自动保留当前 **工作表（Sheet）**、**活动单元格**、**滚动位置**、**缩放比例** 与 **窗口位置大小**。
    - 重载采用 `NSWorkspace` 沙盒安全重开且**不抢占键盘焦点**（你在 AI 对话框打字时，旁边 Excel 静默刷新）。
    - **未保存更改保护**：若 Excel 中存在你手动编辑但未保存的内容（`saved == false`），自动跳过本次刷新并弹出系统通知，绝不覆盖你的修改。

---

## 安装与卸载

### 环境要求
- macOS 13+（支持 Apple Silicon 与 Intel）
- 已安装 **Microsoft Excel**（`/Applications/Microsoft Excel.app`）
- 已安装 Xcode Command Line Tools（系统自带 `swiftc`，如未安装可执行 `xcode-select --install`）

### 一键编译并安装

```zsh
git clone https://github.com/yottawong/Autoload_Excel.git
cd Autoload_Excel
./install.sh
```

脚本会自动完成：
1. 使用系统 `swiftc -O` 编译原生可执行文件并打包 `AutoLoadExcel.app`（`LSUIElement` 无 Dock 图标代理应用）
2. 安装至 `~/Applications/AutoLoadExcel.app`
3. 生成并安装 Finder 快速操作至 `~/Library/Services/AutoLoad Excel.workflow`
4. 在 `~/.local/bin/autoload-excel` 创建命令行软链接，并刷新 macOS Services 缓存

### 彻底卸载

```zsh
./uninstall.sh
```

---

## 使用方式

### 1. 访达（推荐）
1. 在访达中单击选中一个或多个 Excel 文件（建议按 `Shift + Command + P` 确保已开启访达右侧预览栏）。
2. 点击右侧预览栏底部的 **AutoLoad Excel** 按钮，或 **右键 → 快速操作 → AutoLoad Excel**。
3. 首次触发时，macOS 会弹出「AutoLoad Excel 想要控制 Microsoft Excel」授权提示，点击 **允许 / 好** 即可永久记住。

> 若在访达右侧预览栏未立刻看到按钮：点击预览栏右下角 **更多… → 自定义…**（或在 `系统设置 → 通用 → 登录项与扩展 → 访达` 中）勾选 **AutoLoad Excel** 即可。

### 2. 命令行（可选，也可供脚本或 AI 调用）

```zsh
autoload-excel open /path/to/report.xlsx      # 在 Excel 中打开并开启自动重载
autoload-excel watch /path/to/report.xlsx     # 对已打开的文件补充监听
autoload-excel status                         # 查看正在监听的文件、刷新次数与内存占用
autoload-excel unwatch /path/to/report.xlsx   # 取消单个文件的监听
autoload-excel stop                           # 停止后台监听并释放全部资源
autoload-excel doctor                         # 检查环境、Quick Action 与运行状态
```

---

## 高级环境变量（可选）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `AUTOLOAD_EXCEL_DEBOUNCE_MS` | `450` | 文件停止写入后的防抖等待时间（毫秒） |
| `AUTOLOAD_EXCEL_FS_LATENCY_MS` | `150` | 内核 FSEvents 事件合并窗口（毫秒） |
| `AUTOLOAD_EXCEL_DEBUG` | `0` | 设为 `1` 开启详细调试日志（写入 `~/Library/Logs/AutoLoadExcel.log`） |

---

## 运行自动化测试

```zsh
./Tests/run_tests.sh
```
