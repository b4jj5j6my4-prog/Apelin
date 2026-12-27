# 本次改造的验证记录

状态：源码实现已落盘，整体编译及主要行为验收未通过。不能把本文件或静态检查结果当作运行证明。

基线：官方 main，提交 d9509d5cdba2b181f6416d59e4aec07fe399634d。

## 实际执行

| 检查 | 结果 | 解释 |
| --- | --- | --- |
| make check | 阻塞 | 缺少 xcodebuild，在前置检查退出 |
| make build SKIP_HARNESS=1 | 阻塞 | 缺少 iPhoneOS SDK，Makefile 要求 27.1+ |
| Documents/Schemas/Tools/check-fixtures.py | 通过 | 项目、扩展、规范 JSON、格式化、占位符和摘要样本；修复脚本硬编码 macOS 临时目录后全通过 |
| Scripts/check-sources.py 全套规则 | 通过，部分跳过 | 带 app-root、ios-floor 与源码根运行；系统符号检查缺少 name_availability.plist，明确跳过 |
| Scripts/check-strings.py check Apelin/Resources/Localizable.xcstrings | 通过 | 字符串格式、目录语言完整性、无过时条目 |
| Scripts/check-plists.py entitlements 三个主权限文件 | 通过 | 仅修复已有 XML 注释非法双连字符，没有添加权限 |
| Tests/Scripts/test_lints.py | 21/22 通过 | 剩余 1 项因本设备 plutil 不支持 macOS 式输出转换；不是 Swift 行为测试 |
| Tests/ToolchainAudit/test_inventory.py | 阻塞 | 缺少 xcrun，未运行测试主体 |
| Packages/ApelinAgent/Tests/StaticChecks/test_artifact_contracts.py | 12/12 通过 | 仅源码契约断言，不能证明 RPC 或安装行为 |
| git diff --check 普通命令 | 阻塞 | 本机 shell Git 对工作区路径解析失败；专用 git_status 正常，另做 UTF-8、空白与冲突标记检查 |

本机没有执行 Swift XCTest／Testing 或 SessionHost harness。后续 GitHub CI #1（提交 6277166）已实际编译 ApelinKit，并运行其测试：独立导入 5 项、内部 MacPipeline 7 项、Protocol 24 项、Git 54 项、Environment 75 项、Core 9 项均通过。ExternalBuildDeclaration 的负向辅助函数在预期异常时被 XCTUnwrap 额外记录失败；外部构建被 standardizedFileURL 将真实临时路径重写为系统别名后误拒绝；Console 缺少 3 个新增操作的场景覆盖。已据日志修复，修复后结果仍须再次 CI 确认。Agent、SessionHost、UIKit 与应用打包尚未由这次失败运行验证；打包及旧系统两个任务没有获得 GitHub 运行器。

## 已写入的行为覆盖（未运行）

- 外部声明：旧脚本 API、direct argv、显式 shell、互斥字段、非法路径、空格中文、环境合并、超时结构、内部模式往返和原文保留。
- 外部执行：无登记环境、argv/cwd/PATH、零输出、多包、跨目标、旧包排除、快照、符号链接、非零退出、取消、超时、日志内存边界、晚到定时器、并发项目租约、中断不重放、批准配置变化拒绝。
- 独立导入：无 buildID、同名不同字节、源文件替换、快照篡改、存储符号链接、畸形输入、缺失字节保留不可用记录。
- 安装宿主：跨管理器来源放行与保护包不变、确切摘要和元数据、架构拒绝、不支持的 control 压缩诊断、一次性授权与防重放、撤回、会话隔离、requestID 幂等和并发/重启/失败结果复用。
- AI 工具：真实类型化 RPC、范围拒绝、列表与来源、完整配置摘要、安装精确批准、架构拒绝、请求 UUID。
- UIKit：构建方法判定补充 AppHarness 测试；表单、文件选择器、多包选择及安装追踪没有 UI 运行证明。

## 真机验收

本次没有构建、部署或替换运行中的 Apelin，没有通过新版本运行外部构建或导入安装。**真机已验证的新功能场景为 0。**

必须在具备 Xcode、iPhoneOS 27.1+ SDK 的 macOS 环境先运行 make check、make harness 和应用构建。部署修改后的 app/session host/workers 后再逐项验证：

1. registry 为空时，真实独立环境中的 sh build.sh 和代表性 Theos make package。
2. 中文空格目录、环境覆盖、跨目标多包明确选择；零包命令成功和非零退出。
3. 取消进程组、忽略 TERM 子进程、超时、中断不重放、原始完整日志。
4. 无 buildID 包导入、摘要和字段、维护脚本提示、批准及真实 Irisin 事务。
5. 历史包不重建、同名不同字节、原源替换、篡改快照拒绝。
6. 畸形包、不兼容架构、后端不支持压缩、依赖不足、跨管理器升级；重装和降级按实际后端能力记录。
7. 安装请求首回复丢失、相同 requestID 复用、并发重复、宿主重启恢复。
8. 内部构建、普通安装与移除回归。
9. 新页面布局、动态字体、VoiceOver、多产物选择、文件选择器、兼容性提示及安装日志。

## 尚未实现或受限

- 现有 Irisin 外部协议没有权威安装 plan、联合多包事务、显式 downgrade/reinstall 选项、回滚或安装取消接口；本分支未添加 shell 旁路。
- 单 external profile；无专用 AI profile 更新或独立 build-status 工具，配置通过现有 file_edit，构建沿用现有任务接口。
- 没有独立分享扩展接收包；本地文件选择器导入已接线但未运行。
- 导入最多 256 项，没有产物删除、磁盘配额、去重或孤立快照回收界面；两个阶段之间失败可能留下未登记快照。
- requestID 为空的旧客户端保留原行为；AI 新工具调用会创建新意图，跨工具调用不自动重用旧请求令牌。
- 执行元数据为保护秘密不保存完整 argv/环境，不能声称完整可复现；程序自身输出的秘密仍可能进入原始日志。
- 外部构建与新产物记录仍使用已有历史构建存储/路径重基准机制，未全面迁移全部旧记录为逻辑路径。

用户后续授权云编：改造提交 6277166 已推送至用户 Fork，并调度 CI #1。CI 未通过、未生成软件包，正在根据用户提供的日志修复并复测；未发布 Release、未改运行中的安装。
