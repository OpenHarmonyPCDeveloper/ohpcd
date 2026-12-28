# ohpcd

OHPCD 服务端的发行入口：把内核与功能包装配成一个程序 `ohpcd-scheduler`，并带着部署脚本。公开的构建装的是内核（`ohpcd-kernel`）与持续集成功能包（`ohpcd-ci`）；AI 功能包另有说明，不公开。

## 程序

一个二进制，子命令：

| 子命令 | 作用 |
|---|---|
| `control` | 控制面。`control issue-ticket` 签发工位登记票据 |
| `ingress` | 接入层：接收代码托管平台的推送事件 |
| `verifier` | 验收器 |
| `smoke` | 在机冒烟 |
| `export-routes` | 导出路由清单 |
| `version` | 版本信息 |

## 目录

| 路径 | 内容 |
|---|---|
| `cmd/ohpcd-scheduler/` | 程序入口 |
| `entry/` | 各个子命令的实现（`run.go` 负责分发） |
| `livesmoke/` | 在机冒烟 |
| `deploy/` | 部署脚本：生产的安装、升级、回退、核对，测试机的安装与升级 |
| `scripts/` | 构建、本机门禁、交叉测试 |
| `docs/` | 说明文档，见下 |

## 文档

- [docs/control-routes.json](docs/control-routes.json)：公开构建的路由清单，由 `export-routes` 导出，`entry/export_routes_test.go` 比对
- [docs/control-routes-format.md](docs/control-routes-format.md)：路由清单的格式
- [docs/control-spec.md](docs/control-spec.md)：控制面的接口说明
- [docs/smoke.md](docs/smoke.md)：冒烟与 `control issue-ticket`
- [docs/production.md](docs/production.md)：生产上的部署、升级与备份

## 构建

    bash scripts/build.sh [linux-amd64|linux-arm64]

产物在 `dist/<目标>/`：`ohpcd-scheduler`、`SHA256SUMS`、`VERSION`。构建不用工作区文件，按 `go.mod` 里写的版本取内核与持续集成功能包，所以构建之前这两个仓库要先有打了版本标签的版本。

## 本机开发

四个仓库放在同一个上级目录下，在本仓库里生成各仓库的工作区文件（只在本机使用，不提交）：

    bash scripts/go_work.sh

## 测试

本机门禁——四个仓库各做一遍 gofmt、build、vet、test：

    bash scripts/gate_local.sh

交叉测试——把四个仓库的测试编译成 linux/amd64，拷到一台 Linux 机器上跑。文件权限、真 socket 这些行为只在 Linux 上成立，这一步才是真门禁：

    bash scripts/cross_test.sh

要给环境变量 `OHC_SSH_KEY`（登录那台机器用的私钥文件）和 `OHC_TEST_HOST`（`用户@主机`）；那台机器上有放着数据库测试连接串的 env 文件时，用 `OHC_XTEST_ENV_FILE` 指出它。

## 推送之前

先运行扫描脚本。它查凭据、内网地址和个人路径，只报位置，不报内容：

    python3 -I -X utf8 scripts/scan_before_commit.py

有命中（退出码不是 0）就不要推送，先改掉命中的那一处。

默认扫描全部被跟踪的文件。要只扫一部分，把目录或文件作为参数传入（接在 -- 之后也可以），这时只扫其中被跟踪的文件；不在 git 仓库里时，必须把要扫的目录或文件作为参数传入。给定的路径下没有被跟踪的文件时，脚本会提示并退出，不显示「命中 0 处」。

这份脚本是正本。内核（ohpcd-kernel）、持续集成功能包（ohpcd-ci）和 AI 功能包仓库里的同名文件是副本，内容与此逐字相同。要调整扫描规则，只在这里修改，改完复制到那三个仓库。

## 许可证

代码按 MIT 许可证使用，见 [LICENSE](LICENSE)；文档（`docs/` 与本文件）按 CC BY 4.0 使用。版权与第三方组件见 [NOTICE](NOTICE)。
