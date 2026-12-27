# 外部构建与独立软件包产物

本分支修改了产品执行链；不是修改当前已安装 Apelin 的策略。只有从这些源码构建并部署的 app、session host 和 workers 才具备新接口。当前设备未具备构建 Apelin 所需的 macOS/Xcode 环境，以下流程仍需完整编译和真机验收，不应作为已经验证可用的发布说明。

## 执行链与限制清单

| 路径 | 关键模块 | 本分支处理 |
| --- | --- | --- |
| 内部构建 | BuildInputs → ProjectCheck → BuildService → ArtifactStore | 保留登记工具链、SDK、签名和打包检查 |
| 外部构建 | ExternalBuildDeclaration → BuildWorker → ToolRunner → ExternalBuild → ArtifactStore | 普通用户进程；argv 或显式 shell；默认不注入管理环境；独立收集多个产物 |
| 产物导入 | 文件选择器或工程相对路径 → artifactImport → mobile build worker → PackageArtifacts → ArtifactRegistry | 复制、摘要、检查、独立 UUID；buildID 为空，不伪造内部构建 |
| 详细检查 | artifactInspect → mobile build worker → DebArchiveReader | 对受控快照检查摘要、字段、脚本清单；不执行维护脚本 |
| 安装 | artifactID + digest → InstallBridge → 私有 staging → Irisin FD 事务 | 不重新构建；摘要与具体字节绑定；包保护、依赖、冲突仍有效 |
| 持久化 | ArtifactRegistry、ArtifactStore、InstallationStore、ApprovalLedger | 产物、构建和安装事务身份分开；旧记录缺失的新字段可选 |
| AI | ToolCatalog / ToolRunner → HostClient → CallerPolicy → Dispatcher | 结构化导入、检查、历史列表；安装需精确产物授权 |
| 移除 | InstallationStore → ManagedPackagePolicy → Irisin | 未扩展为任意系统包移除服务；工具链仍走设置维护 |

原实现对外部构建默认注入管理环境、只接受固定脚本、只收一个包；安装层拒绝没有本程序安装记录的同 ID 已安装包，AI 层还要求当前工作区构建包装摘要。这些属于产品层限制，与架构、依赖、保护包及文件冲突检查不同。

## 三种工作流

### 内部构建

保留现有项目描述和环境绑定。项目选择内部模式后仍需要有效的内部描述、登记工具链及 SDK。不要因为支持外部构建而全局关闭内部验证。

### 外部命令

在 apelin-project.json 中选择 `"buildSystem": "external"`，并声明单个 external profile。不改变工程 kind、Makefile 或源文件格式。

直接执行脚本，参数边界保持不变：

```json
{
  "buildSystem": "external",
  "external": {
    "name": "本地脚本",
    "executable": "sh",
    "arguments": ["build.sh", "参数 含空格"],
    "workingDirectory": ".",
    "inheritEnvironment": true,
    "useManagedEnvironment": false,
    "timeoutSeconds": 1800,
    "artifactDirectories": ["packages", "输出 文件夹"],
    "artifactPatterns": ["*.deb"]
  }
}
```

现有 Theos 工程可以将 executable 设为 `make`，arguments 设为 `["package"]`。THEOS、SDKROOT、PATH 等可通过 environment 字典由用户配置；Apelin 不自动安装 Theos，也不转换 Logos 或替换工程自选工具链。路径必须使用可重定位的逻辑位置或运行时变量，不要保存随机 bootstrap 根目录。

显式 shell 模式：

```json
{
  "external": {
    "name": "流水线",
    "shell": "sh",
    "shellCommand": "make test && make package",
    "environment": {"BUILD_VARIANT": "开发"},
    "artifactDirectories": ["packages"]
  }
}
```

shellCommand 不同时接受 arguments。普通 executable 的参数不会解释管道、重定向或命令替换。不会启动 login shell。

旧的 `{"script":"scripts/build.sh","interpreter":"sh","arguments":[]}` 声明仍受支持。它保留项目根目录脚本路径语义。环境准备以 profile 为准；useManagedEnvironment 默认关闭，不因 registry 为空而阻止命令执行。开启时才使用已有管理环境。当前只支持一个 external profile，没有多 profile 选择器、自动 preflight、自动下载或依赖安装。

产物搜索始终包含本次 APELIN_PACKAGE_DIR，另加配置的工程相对输出根。匹配文件名 glob，比较执行前后内容摘要，不把未变更的历史包自动归入本次构建。没有包时命令仍可成功；历史包通过导入或历史列表明确选择。跨目标包可以构建，但不能假定可在当前设备安装。

### 独立导入与历史安装

项目菜单中的“Package Artifacts”可选择本地 deb、查看历史、检查字段与维护脚本，然后明确选择一个产物安装。导入和安装都不触发编译。AI 使用 apelin_artifact_import、apelin_artifact_list、apelin_artifact_inspect；导入路径限当前工程，不接受任意特权路径或 URL。

导入包放在应用数据目录的 Artifacts，JSON 保存相对路径。同名不同字节使用不同 UUID；重复导入暂不做内容去重。原文件被替换不影响已有快照。安装时再次复制到宿主私有暂存区并核验摘要，Irisin 接收描述符与 SHA。项目关联只是组织信息，不代表包的所有权。

## 信任边界与真实后端限制

- 外部构建和归档检查在 mobile worker 中运行，不提供 root 构建 shell。
- 安装由原 Irisin 事务服务执行，不通过 shell 包管理命令绕过服务。
- AI 安装审批绑定 session、artifactID 和 digest，一次使用，不把包装模板授权当作导入字节授权。
- 包内维护脚本是可能以特权执行的代码，静态列出脚本不代表它们安全。
- DebArchiveReader 限制控制区条目、成员和总读取量；导入限 4 GiB、100000 个数据条目，不向任意目录解包。
- 当前宿主的安装前 control 检查只支持未压缩、gzip、xz。导入检查虽然能读其他压缩格式，安装仍会把如 control.tar.zst 明确报告为后端能力不支持；不会改包或绕过该检查。
- 当前接入的 Irisin 外部客户端只有单包 submitInstall、状态、事件、removePackage、respring；没有权威 plan、联合本地依赖求解、原子批量、安装取消、回滚、显式 downgrade/reinstall 选项。不得将多次单包提交称为原子事务。
- 相同包 ID 的现有版本即使来自其他管理器，也不因来源本身拒绝安装尝试；实际升级、重装、降级、依赖和冲突结果仍由 Irisin 决定。没有后端支持的操作不静默卸载替代。
- 架构预检仅说明架构是否匹配，非完整兼容性或依赖规划。包架构不同于 Mach-O slices。
- 关键包、Essential、required/important 保护继续有效。卸载不会删除产物，删除记录也不会卸载软件。
- 进程取消针对本次 process group，无法保证终止自行 setsid/逃离进程组的子进程；不得按名称杀进程。
- stdout/stderr 合并保留原始流；内存显示有界，原始 build.log 完整保留。外部程序自身可能打印凭据，分享日志前应审阅；配置环境值不额外写入摘要。
- profile 记录只保存可执行文件名、参数数量、相对 cwd、变量名等，故不能据此声称完整可复现。

## 存储与恢复

导入快照及记录不随工程删除，导入记录不受普通构建最近 256 条淘汰规则影响，但最多登记 256 个导入包；达到上限明确拒绝新导入，不自动删除历史包。当前无自动清理与去重界面；不会为了释放空间静默删除用户历史包。导入中断可能留下孤立快照，需要后续受控回收；没有自动扫描并执行它们。

构建目录保留原始日志、command.json、result.json 和产物快照。安装记录沿用提交前落盘、固定 transaction UUID 与启动 reconciliation；可选 requestID 绑定调用者范围与具体 ID/摘要，重复请求复用已保存的任务，不自动创建新事务。旧客户端不传 requestID 时保留原行为。外部构建设为不可自动恢复，旧任务也保留证据并标记中断，不重放仓库命令；这些恢复语义仍需真机验证。

## 验证

在 macOS 与支持的 Xcode（Makefile 要求 iPhoneOS SDK 27.1+）上：

```sh
make check
make harness
swift test --package-path Packages/ApelinKit --filter ExternalBuildDeclarationTests
swift test --package-path Packages/ApelinKit --filter ExternalBuildTests
swift test --package-path Packages/ApelinKit --filter ArtifactImportTests
```

SessionHost harness 覆盖精确授权、来源策略、恢复和摘要错误；Agent tests 覆盖工具路由、授权载荷及新工具。测试 fixture 不是实际 Theos 兼容性证明。

本设备可运行纯 Python 样本与静态安全检查，但不能编译 Swift/UIKit 或运行 macOS harness。必须在修改后的服务实际部署后，完成以下真机验收：无管理环境下真实 sh/build.sh 与 make package、空格中文路径、多产物选择、零输出、失败、取消与超时；无 buildID 导入安装、历史包不重建、同名不同字节、原文件替换、畸形包、错误架构、跨管理器升级、重装与降级。安装成功与插件加载和实际行为验证分开。

当前运行中的工具、批准规则和系统服务不会被这些源码改动热更新；未编译部署前，不得用现有宿主测试冒充新实现验收。
