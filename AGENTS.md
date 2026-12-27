# Apelin

On-device iOS 16.0+ jailbroken IDE for roothide and rootless bootstraps (`apelind` thin on-demand proxy -> `apelind-session` -> workers).

## Commands

- `make check` — static project, packaging, string, accessibility, and source checks
- `make harness` — macOS host and SwiftPM tests
- `make format` — run `swiftformat`
- `Scripts/audit-objc-selectors.sh <products-dir>` — ObjC selector audit

## 本分支的构建与验证边界

- Apelin 自身仍由 Xcode 构建；Makefile 要求 iPhoneOS SDK 27.1+，`make harness` 使用 macOS Swift/XPC。不能用只会构建用户项目的外部命令功能替代 Apelin 自身的 Swift/UIKit 构建环境。
- 无 Xcode 的设备可以运行 `python3 -I -B Documents/Schemas/Tools/check-fixtures.py` 与 Scripts/check-sources.py 的独立检查；这些不证明 Swift 可编译或新服务可运行。
- 外部构建、独立产物、安装信任边界与验收清单在 Documents/ExternalWorkflows.md。修改源码不会热更新当前已安装宿主，禁止把旧宿主结果当作新链路验证。
- 包检查与安装分离；源独立不代表 root shell 或绕过包管理器。当前 Irisin 外部接口没有权威 plan 或 batch API，不得宣称模拟计划为可执行事务。
