# Windows 维护工具箱 · windows-maintenance-kit

四个在真实环境里反复用过、并且**都能一键撤销**的 Windows 运维脚本。全部为纯 PowerShell，不装软件、不驻留进程，用完删掉文件夹即可。

| 脚本 | 解决什么问题 | 需要管理员 |
|---|---|---|
| `Block-AppNetwork.ps1` | 让某个软件彻底断网（自动更新、后台上传、云同步），并能恢复 | 是 |
| `Disable-WindowsUpdate.ps1` | 彻底停用 Windows 自动更新（策略 + 服务 + 计划任务），并能恢复 | 是 |
| `Move-FolderWithJunction.ps1` | 把吃满 C 盘的大目录搬到别的盘，原路径用目录联接顶住 | 否 |
| `Export-CursorSchemes.ps1` / `Import-CursorSchemes.ps1` | 把一整机鼠标指针方案连文件搬到另一台电脑 | 否 |

`cmd/` 下有对应的中文双击启动器，会自动提权，不需要背参数。

---

## 一、阻断某个程序联网

WPS、迅雷、某些国产软件的后台服务很难在设置里关干净：关掉“自动更新”照样联网，删了计划任务下次升级又回来。这套做法是让 **Windows 防火墙按 exe 逐个拦截**，出站入站都堵，软件自己无法绕过。

```powershell
# 阻断（目录会递归扫描所有 .exe）
.\Block-AppNetwork.ps1 -AppPath 'D:\Kingsoft\WPS Office' -AppName 'WPS Office'

# 预览，不改系统
.\Block-AppNetwork.ps1 -AppPath 'D:\Kingsoft\WPS Office' -AppName 'WPS Office' -DryRun

# 恢复
.\Block-AppNetwork.ps1 -AppName 'WPS Office' -Restore
```

做了什么：

1. 递归找出目录下全部 `.exe`，每个 exe 建一条出站 Block、一条入站 Block 规则，规则归属独立分组；
2. 该目录下**原本存在的入站放行规则**会被禁用并记进 `disabled-allow-rules.json`，恢复时逐条还原——否则允许规则优先级更高，阻断等于白做；
3. 规则名带前缀 `AppBlock-<名字>-`，恢复时只删自己建的东西，不动系统规则；
4. 注册两个计划任务（登录时 + 每天 03:17）重跑 `-Reapply`，把软件升级后新增的 exe 也补上规则；
5. 执行前用 `netsh advfirewall export` 存一份完整防火墙备份到数据目录。

状态、日志、被拦截 exe 清单都在 `%ProgramData%\AppNetworkBlock\<名字>\`。

注意：这种阻断是**按路径**的，不是按进程名。软件换了安装目录就要重新跑一次；同一台机器上如果有别的程序也在拦，互不影响（各自前缀、各自分组）。

---

## 二、彻底停用 Windows 自动更新

只改 `NoAutoUpdate` 策略通常没用：Windows Update Medic Service（`WaaSMedicSvc`）会把被禁用的 `wuauserv` 修回去。脚本按依赖顺序处理：

1. 写策略 `NoAutoUpdate=1`、`AUOptions=1`；
2. **先**停 `WaaSMedicSvc` 并置 `Start=4`，断掉“自动修复”链路；
3. 再停 `wuauserv`、`UsoSvc`，同样把注册表 `Start` 落成 4，并重试 3 次校验（避免“显示已禁用、重启后又变手动”）；
4. 禁用 `WindowsUpdate`、`UpdateOrchestrator`、`WaaSMedic` 三个目录下的计划任务。受 TrustedInstaller 保护的少数任务会报拒绝访问，属正常，服务已经禁用了。

```powershell
.\Disable-WindowsUpdate.ps1            # 停用
.\Disable-WindowsUpdate.ps1 -Restore   # 恢复
.\Disable-WindowsUpdate.ps1 -DryRun    # 只看会改什么
```

恢复时按微软默认值还原：`wuauserv=手动`、`UsoSvc=自动（延迟启动）`、`WaaSMedicSvc=手动`，并删除策略值、重新启用计划任务。

> 停用期间不会收到安全补丁，请自行评估风险。建议只做“手动检查更新”，而不是长期完全断更。

---

## 三、把大目录搬到别的盘（目录联接）

iTunes 备份、微信缓存、Steam 库这类路径写死在程序里的目录，搬走后程序就找不到数据。用目录联接（Junction）可以两全：文件真的在新盘，程序看到的还是老路径。

```powershell
# 先预览：算体积、查目标盘空间
.\Move-FolderWithJunction.ps1 -Source 'C:\Users\你\AppData\Roaming\Apple Computer\MobileSync\Backup' -Target 'D:\iPhoneBackup' -DryRun

# 执行
.\Move-FolderWithJunction.ps1 -Source 'C:\Users\你\AppData\Roaming\Apple Computer\MobileSync\Backup' -Target 'D:\iPhoneBackup'
```

流程与安全设计：

1. `robocopy /E` 逐文件复制（保留时间戳），**源目录不动**；
2. 复制完比对**文件数 + 总字节数**，不一致就中止，源目录保持原样；
3. 通过后把源目录改名为 `xxx.moved-<时间戳>`（这是回滚保险），再在原路径 `New-Item -ItemType Junction` 指向新位置；
4. 建立联接失败会自动把名字改回去；
5. 默认保留 `.moved-` 目录，等你确认程序能正常读写后再手动删除。

Junction 不需要管理员权限，但只在本机有效；它不占用额外空间，删除联接不会删数据（**但请务必不要删目标目录**）。

---

## 四、鼠标指针方案跨机迁移

指针方案的坑在于：注册表里存的是 `C:\Windows\Cursors\xxx.cur` 这类路径，直接把 `.reg` 拷到另一台机器，方案列表有了，文件全缺，指针会回退成系统默认。

```powershell
# 源机器：导出（只读，不改系统）
.\Export-CursorSchemes.ps1 -OutputDir 'D:\CursorSchemes-Export'

# 目标机器：导入，并立即生效
.\Import-CursorSchemes.ps1 -SourceDir 'D:\CursorSchemes-Export'
```

导出会把被引用的 `.cur` / `.ani` 按 `Windows\` 下的相对路径复制出来，并生成 `cursor-files.csv` 清单与 `export-info.txt` 统计。导入时把注册表里所有 `C:\Windows\...` / `%SystemRoot%\...` 路径改写到导出目录，逐条校验文件是否存在，最后调用 `SystemParametersInfo(SPI_SETCURSORS)` **立即刷新指针**，不用注销。

想直接把文件塞进系统目录也行，加 `-InPlace`（需管理员权限）。

---

## 快速开始

```powershell
git clone https://github.com/u4nuanm1n/windows-maintenance-kit.git
cd windows-maintenance-kit
```

- 想双击用：进 `cmd\`，按名字点对应 `.cmd`，会提示输入路径/名字并自动弹 UAC。
- 想命令行用：直接跑 `.ps1`，需要管理员时脚本会自己提权（`-DryRun` 除外）。
- 所有脚本 `#Requires -Version 5.1`，Windows 10/11 自带的 Windows PowerShell 就能跑，不需要装 PowerShell 7。

## 执行环境与实测情况

- 全部逻辑来源于对本人几台 Windows 机器（Win10 22H2 / Win11）的真实维护操作。原始 WPS 阻断脚本在 WPS Office 2023（12.8.2.18205）上跑过：37 个 exe、74 条规则、6 条原有入站放行规则被禁用并成功还原。
- 通用化后的这套脚本在本机（Win11）验证：
  - `Block-AppNetwork.ps1 -DryRun` 对 WPS 目录扫描出 35 个 exe、预计 70 条规则，并正确识别出仍需禁用的 `promecefpluginhost.exe` 入站放行规则；
  - `Disable-WindowsUpdate.ps1 -DryRun` 正确列出策略、3 个服务与计划任务的改动点，并读出当前实际状态；
  - `Export-CursorSchemes.ps1` 在装有 41 套指针方案的机器上导出 632 个文件，`files-index.json` 索引 0 缺失；`Import-CursorSchemes.ps1 -DryRun` 识别出 59 个需改写的注册表值、校验 670 处引用 0 缺失；
  - `Move-FolderWithJunction.ps1` 完整跑通复制 → 文件数/字节核对 → 改名 → 建立联接 → 通过联接读取，并验证失败回滚路径。
- `Disable-WindowsUpdate.ps1` 的停用逻辑来自已实机运行过的版本；**恢复分支请先在测试机确认**（服务启动类型在不同 Windows 版本上默认值可能略有差异）。

## 安全说明

- 所有改动都可撤销，且撤销只针对自己建立的规则/任务/注册表值。
- 没有联网、没有遥测、不写启动项、不常驻。
- 修改系统策略与服务属于高风险操作，请自行判断是否适合你的机器；本工具按 MIT 协议「按原样」提供，不承担任何责任。
- 用之前建议先做一次系统还原点或备份关键数据。

## License

MIT © 2027 u4n_uanm1n
