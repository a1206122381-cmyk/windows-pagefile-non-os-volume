# windows-pagefile-non-os-volume（中文说明）

[English README](README.md)

这个脚本解决一个看着邪门、其实有明确原因的问题：你在 D 盘（或其它非系统盘）设了分页文件，重启多少次都不生成，系统也不报错。

## 一、先自查，是不是这个毛病

四条全中基本就是它：

1. 系统属性 → 高级 → 性能设置 → 高级 → 虚拟内存 里，D 盘确实有条目（比如 2000–50000 MB）。
2. 注册表 `PagingFiles` 里也列着 `d:\pagefile.sys`。
3. 但实际运行的分页文件只有 `C:\pagefile.sys`，`D:\pagefile.sys` 从来没出现过。
4. 事件日志里找不到任何相关报错。

跑一次 `diagnose`，它会直接打印 `PagefileOnOsVolume` 的值。

## 二、为什么会这样

BitLocker 启用时会写这个注册表值：

```
HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management
    PagefileOnOsVolume = 1   (REG_DWORD)
```

微软文档写得很清楚：这个值等于 1 时，Windows 只在系统卷创建分页文件，其它卷的条目全部忽略，而且不报错。

两个容易踩的坑：

- 界面不跟着变。D 盘条目一直显示着，看起来像"设置好了没生效"，其实是根本没被读。
- BitLocker 之后可能再把值写回 1，手动改好过一阵又坏。

顺便纠正一个常见误解：**盘加密不是拦路虎**。加密卷 + 自动解锁完全可以放分页文件。本机就是 XTS-AES 128 全盘加密、自动解锁开着，把 POOV 改成 0 之后开机正常生成。

## 三、怎么修

先看状态（只读，不需要管理员）：

```
powershell -ExecutionPolicy Bypass -File .\pagefile-non-os-volume.ps1 diagnose
```

管理员 PowerShell 里执行注册表模式：

```
.\pagefile-non-os-volume.ps1 fix -Mode registry -Apply
```

重启，然后验证：

```
.\pagefile-non-os-volume.ps1 verify
```

退出码 0 就是生效。`verify` 不靠"文件存不存在"判断（`pagefile.sys` 被内核独占打开，`Test-Path` 会给出错误答案），它查的是 `Win32_PageFileUsage` 里有没有活的实例。

## 四、两种模式怎么选

- **registry（默认）**：把 `PagefileOnOsVolume` 改成 0。最干净，跟微软文档一致，适合改一次就稳定、不常动 BitLocker 的机器。
- **boottask**：装一个开机任务（SYSTEM 身份，开机 30 秒后运行），每次开机用 `NtCreatePagingFile()` 把分页文件建出来。适合 BitLocker 反复把值改回 1 的机器，或者不想动注册表的人。

建议先用 registry；过一段时间又坏，再切 boottask。

```
.\pagefile-non-os-volume.ps1 fix -Mode boottask -Apply
```

## 五、命令和退出码

| 命令 | 作用 |
| --- | --- |
| `diagnose` | 只读。打印配置、运行中的分页文件、目标卷、BitLocker 状态和结论。退出 0 = 正常，1 = 配置了但没生效，2 = 前置条件不满足。 |
| `fix` | 不加 `-Apply` 只打印计划；加了才执行（需管理员），执行前备份原值。 |
| `verify` | 目标卷有没有活的分页文件。退出 0 = 有，1 = 没有，可直接用于脚本判断。 |
| `uninstall` | 删开机任务、按备份还原注册表。加 `-RemoveEntry` 连分页条目一起删。 |
| `boot-run` | 内部用，开机任务调用，别手动跑。 |

参数：`-Drive D`（或 `D:`）、`-InitialSizeMB 2000`、`-MaximumSizeMB 50000`、`-Apply`、`-RemoveEntry`、`-Mode registry|boottask`。

| 退出码 | 含义 |
| --- | --- |
| 0 | 成功 / verify 通过 |
| 1 | verify 失败：配置了但没有活的分页文件 |
| 2 | 前置条件不满足（卷不存在、不是 NTFS、是系统卷等） |
| 3 | 需要管理员权限 |

## 六、验证看什么

1. `verify` 退出码是 0。
2. `Win32_PageFileUsage` 里能看到目标盘的那一行。
3. 文件大小会按需增长：从初始大小往上限涨，跟 C 盘的表现一致。

## 七、回滚和卸载

- `fix` 执行前会把 `PagefileOnOsVolume` 和 `PagingFiles` 备份到 `C:\ProgramData\PagefileNonOsVolume\state.json`。
- `uninstall` 按备份还原，同时删掉开机任务。
- 连分页条目一起删：`uninstall -RemoveEntry -Apply`。

## 八、安全注意

- 分页文件会写进内存内容。把它放在**未加密**的卷上，等于谁拿到盘都能读。保持目标卷加密，笔记本尤其要注意。
- 脚本默认 dry-run，不加 `-Apply` 只打印计划，不动系统。
- 需要管理员但没权限时，脚本以退出码 3 退出，不会硬改。

## 九、已验证 / 没验证

已验证：Windows 11 24H2（build 26100），16 GB 内存，C 盘 400 GB（BitLocker，TPM + 数字密码），D 盘 551 GB（BitLocker XTS-AES 128，自动解锁开）。把 `PagefileOnOsVolume` 改成 0 并重启后，`D:\pagefile.sys` 开机生成，按配置的初始大小起步、按需增长。

没验证：ReFS、存储空间精简卷、iSCSI 卷、Windows Server；boottask 模式也只在这台机器上跑过。遇到问题开 issue 说清楚环境。

## 十、常见问题

- **`Test-Path D:\pagefile.sys` 是 False，但文件明明在用**：内核独占打开，普通存在性检查会撒谎。用 `verify`。
- **系统属性里还显示着 D 盘条目**：那只是配置，不代表文件生成了。别拿它当证据。
- **`ExistingPageFiles` 里有 D 盘**：这个值是半推导出来的，不是活分页文件的证据。
- **改好过一阵又坏**：BDE 又把值写回 1 了，切 `fix -Mode boottask -Apply`。
- **boottask 日志里出现 `0xC0000035`**：`STATUS_OBJECT_NAME_COLLISION`，文件已存在，算成功。
- **手动 fix 后能用，一重启又没**：卷和权限都没问题，是开机时机的问题，直接用 boottask。

## 许可证

MIT，见 [LICENSE](LICENSE)。
