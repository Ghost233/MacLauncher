---
name: deploy-release
description: 发布 MacLauncher 正式版（版本进位、推送、打 tag、触发 release.yml 出 DMG）。适用于用户要求发版、发布新版本、打 release tag 或 deploy release 时。仅在用户明确要求发正式版时使用。
---

# deploy-release

发布 MacLauncher 正式版。唯一执行入口是仓库脚本 `scripts/release.sh`；脚本行为、失败恢复与发布完成条件以[发布文档](../../../docs/agents/release.md)为准，本 skill 不复述其实现。

## 本机 GitHub 身份

仅在需要访问 GitHub 时核验。沿用当前仓库的 `GH_CONFIG_DIR`。先在普通沙箱执行 `gh api --hostname github.com user --jq .login`。返回 `Ghost233` 就沿用当前身份，同一认证环境下连续只读查询可复用结果。发布写操作前重新核验，Git 推送另核实实际凭据归属。

仅当查询成功且明确返回其他账号时，检查 `GH_TOKEN` 和 `GITHUB_TOKEN` 是否覆盖身份，不输出值。无令牌覆盖且已确认 `GH_CONFIG_DIR` 是本项目独立目录时，才可执行一次 `gh auth switch --hostname github.com --user Ghost233` 并重新核验。否则停止并报告冲突，不切换全局账号。

网络超时、TLS 或临时服务错误只在原权限下有限重试同一查询。身份未知或复核不符时停止，不切号、不重放写操作。

## 步骤

1. 确认当前工作区是 MacLauncher 仓库，且用户明确要求发正式版。两者都成立才继续，否则停止并说明。
2. 空跑 `scripts/release.sh --dry-run`，向用户展示将发布的版本号与 tag。dry-run 输出无异常即继续下一步。
3. 执行 `scripts/release.sh`。完成标准：脚本输出「完成：vX.Y.Z 已推送」。脚本中途失败时，按错误消息与 `docs/agents/release.md` 的恢复表执行对应的 git 命令；恢复路径以该文档为准。
4. 按发布文档的“发版后验证”检查本次 tag/提交对应的管线、正式 Release、远端资产和本地 Git 同步状态，全部满足完成条件后结束。发布资产的本地下载、哈希校验、安装或运行，仅在用户另行明确要求时执行。
