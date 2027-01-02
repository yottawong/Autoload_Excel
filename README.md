# AutoLoad Excel (macOS)

专为 **AI 频繁写入 Excel 表格** 场景打造的 macOS 原生低功耗自动重载工具，深度联动 **Microsoft Excel** 与 **访达 (Finder)**。

当你在访达中选中任意 Excel / 表格文件时，右侧预览栏和右键「快速操作」会自动出现 **AutoLoad Excel** 选项。通过它打开的工作簿一旦被外部程序（如 AI、Python `openpyxl`/`pandas`、脚本等）修改并写入完成，就会自动在 Microsoft Excel 中无缝重载最新数据，无需手动关闭再重新打开。

---

## 核心特性与低功耗架构

- **访达原生三入口**：仅在选中表格文件（`.xlsx` / `.xlsm` / `.xls` / `.xlsb` / `.xltx` / `.xltm` / `.csv` / `.tsv` / `.ods`）时可用，不抢占双击默认打开方式（`LSHandlerRank = Alternate`）：
  1. **访达右键菜单** → `打开方式` → `AutoLoad Excel`
  2. **访达右键菜单** → `快速操作` → `AutoLoad Excel`
  3. **访达右侧预览栏底部** 的「快速操作」`AutoLoad Excel` 按钮
- **资源占用**
  - 原生 Swift 单实例运行，多个工作簿共用一个进程。运行时无需 Python、Node 或 Electron。
  - 通过 `FSEvents` 监听父目录，按路径匹配工作簿。普通无关文件的变动无需逐个检查已监听的工作簿。
  - 多个 CSV 可同时等待写入稳定。后台逐个校验文件，流式哈希使用最多 64 KiB 的读缓冲区。校验时收到新写入或取消监听事件，会在读取下一块前停止旧任务。对同一文件重复执行 `watch` 会复用现有监听。
  - 根据 Excel 的 `~$` 锁文件和应用退出通知停止监听。仅在有工作簿缺少锁文件时，默认每 5 分钟读取一次 Excel 的工作簿列表，批量确认这些文件是否仍打开。查询失败时保留监听。确认所有工作簿关闭后，监听进程自动退出。
  - Excel 按顺序关闭、重开和恢复工作簿，批量更新时后续工作簿可能需要排队。启动后 2 秒内或成功重载后 1.5 秒内收到的修改会合并并延后检查。重载过程中收到新修改，也会在本次重载结束后复查。
- **AI 写入场景深度防护**：
  - **兼容覆盖写与原子替换**：监听父目录而非单个文件描述符，无论是 `openpyxl` 原地覆写还是 `tmp + os.replace` 原子替换（inode 变更）都能稳定捕获。
  - **写入完整性检查**。对 ZIP 格式的工作簿，先读取 4 字节文件头和 22 字节尾记录，必要时再扫描末尾最多 65,557 字节以兼容 ZIP 注释。如果校验期间文件仍在变化，会推迟刷新并重试。
  - **SHA-256 去重与防自刷新**：硬件加速流式 `CryptoKit.SHA256` 跳过无实质变更的元数据事件；识别 Excel 自身的 `.sb-` 安全保存过程，你在 Excel 里按 `Cmd+S` 不会触发多余重载。
  - **无损体验与防误覆盖**：
    - 重载时自动保留当前 **工作表（Sheet）**、**活动单元格**、**滚动位置**、**缩放比例** 与 **窗口位置大小**。
    - 重载采用 `NSWorkspace` 沙盒安全重开且**不抢占键盘焦点**（你在 AI 对话框打字时，旁边 Excel 静默刷新）。
    - **未保存更改保护**。只有 Excel 明确返回已保存时才继续关闭工作簿。检测到未保存的内容会跳过本次刷新并弹出系统通知。读取保存状态出错时会延后重试。

---

## 安装与卸载

### 环境要求
- macOS 13+（支持 Apple Silicon 与 Intel）
- 已安装 **Microsoft Excel**（`/Applications/Microsoft Excel.app`）

### 从发布包安装或升级（推荐）

从 [GitHub Releases](https://github.com/yottawong/Autoload_Excel/releases/latest) 下载 **AutoLoadExcel-macOS.zip** 并解压。用终端进入解压后的 `AutoLoadExcel-macOS` 目录，运行以下命令，无需编译。

```zsh
./install.sh
```

安装后，通过访达的「打开方式」或「快速操作」重新打开要监听的表格。升级会停止旧版的监听进程。

`AutoLoadExcel-app.zip` 仅包含应用，不含访达快速操作或命令行安装脚本。发布包使用本地签名，未经 Apple 公证，首次打开时 macOS 可能提示安全限制。

### 从源码编译并安装

此方式需要 Xcode Command Line Tools（可执行 `xcode-select --install` 安装）。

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
| `AUTOLOAD_EXCEL_SWEEP_SECONDS` | `300` | 无锁文件的工作簿关闭检查间隔（5 至 3600 秒） |
| `AUTOLOAD_EXCEL_DEBUG` | `0` | 默认只记录服务启动、退出等关键事件及警告和错误。设为 `1` 可记录每个文件的监听与刷新详情（写入 `~/Library/Logs/AutoLoadExcel.log`） |

---

## 运行自动化测试

```zsh
./build.sh
./Tests/run_tests.sh
```

测试使用临时目录和真实的文件系统事件，模拟 Excel 打开与重载。批量 CSV 测试报告的是监听进程的处理时间，不包含 Excel 打开工作簿的耗时。
