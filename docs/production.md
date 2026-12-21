# 生产上的部署、升级与备份

持续集成服务在生产上由 `deploy/` 下的脚本安装和升级：控制面、接入层、验收器共用一个二进制文件，各用一个 systemd 单元运行，只监听回环地址，对外经 nginx 转发。脚本不带 `--apply` 时只做检查并打印将要执行的动作（演练，是缺省行为）；带了 `--apply` 才改动生产。每个脚本的用法、步骤与风险写在它开头的说明里。

本文只写位置、脚本与规矩，不写任何口令、令牌的值。数据库连接串与口令不进命令行、不进输出：脚本把口令经标准输入交给 psql；要用到配置的命令通过 `--env-file` 或临时单元从文件读。

## 布局

| | 位置 |
|---|---|
| 二进制 | `/opt/ohpcd-scheduler/bin/ohpcd-scheduler` |
| 配置 | `/etc/ohpcd-scheduler/` 下的 `control.env`、`ingress.env`、`verifier.env`（属主 root，组是各自的服务用户，0640） |
| 单元 | `ohpcd-scheduler-control.service`（`127.0.0.1:8091`）、`ohpcd-scheduler-ingress.service`（`127.0.0.1:8093`）、`ohpcd-scheduler-verifier.service`（不监听端口） |
| 服务用户 | `ohpcdctl`（控制面、验收器）、`ohpcdwh`（接入层） |
| 数据 | 控制面的库 `ohpcd_control`（连库角色 `ohpcd_control`；验收器用权限受限的角色 `ohpcd_verifier`）；接入层的小库 `/var/lib/ohpcd-webhook/engine.db` |
| nginx | 规则在 `/etc/nginx/snippets/ohpcd-ci.conf`，站点文件 `/etc/nginx/sites-enabled/buildbot` 里只有一行 include |
| 备份 | `/var/backups/ohpcd-scheduler/<时间戳>-<进程号>/`（只有 root 能读） |

## 首次安装

次序是 `prod_preflight.sh`（只读检查；`--apply` 另登记受保护文件的 md5 基线）→ `prod_install_control.sh` → `prod_install_ingress.sh` → `prod_install_verifier.sh` → `prod_cutover_nginx.sh add-routes`（需要时再 `switch-webhook`）→ `prod_verify.sh`。首次安装带 `--apply` 的演练只能在一次性的虚拟机里做到底：测试机上有同名的数据库角色与服务用户。

## 升级

1. 本机：本机门禁与整套交叉测试通过之后，交叉编译 linux/amd64 的二进制（产物在 `dist/linux-amd64/`，附带 `SHA256SUMS` 与 `VERSION`）。本仓库的 `scripts/build.sh` 出的是公开构建（内核与 CI 功能包）；生产上用的是带 AI 功能包的构建，出包的做法另有说明，不公开，产物是同一组文件。
2. 把二进制上传到服务器，以 root 先跑演练，看一遍打印出来的动作：

   ```bash
   bash prod_upgrade_control.sh upgrade <新二进制> <它的 sha256> <版本号>
   ```

3. 向用户说明步骤与回退办法，得到同意之后加 `--apply`。脚本依次做执行前检查、备份、确认没有任务处在上一版二进制不认识的状态、停三个服务、换二进制、补迁移、启动并做内容级核对；替换二进制之后任何一步没通过会自动回退。
4. 升级之后跑一遍 `prod_verify.sh`（本机核对）；要比对受保护文件的 md5 基线，加 `--baseline <登记基线的备份目录>`（基线由 `prod_preflight.sh --apply` 登记）。

升级期间三个服务停机，一般十几秒到一分钟。迁移不能自动回退：新迁移已经执行、而上一版二进制在迁移后的库上跑不起来时，要用升级时的库备份恢复（`prod_rollback_control.sh --restore-db --yes-restore-db --apply`，会丢掉升级之后产生的数据）。只换回上一版二进制用 `prod_rollback_control.sh --apply`。

## 升级之后怎么核对

升级脚本自带内容级核对：探针正文、端口上的监听进程、版本、哈希、迁移的登记。`smoke control` 不在生产上跑——它的 33 个场景每个都要有强隔离的工位来接，生产上没有这样的工位，也不为了冒烟去加工位或改冒烟仓库的隔离级别（见 [docs/smoke.md](smoke.md) 第 1 节）。升级之后另外观察一次真实的心跳或一次真实的任务。

## 备份与保留

安装、升级、回退、切换 nginx 的脚本每次运行都新建一个备份目录；脚本自己不删除备份。目录里有什么，按留下它的脚本分四种：

| 哪种脚本留下的 | 目录里有什么 |
|---|---|
| 升级（`prod_upgrade_control.sh`） | 替换之前的二进制、三个环境文件、三个单元文件、nginx 站点文件、控制面库的整库导出（`control-before-upgrade-<时间戳>.dump`）、接入层小库的副本、md5 清单 |
| 回退（`prod_rollback_control.sh`） | 回退之前的二进制、环境文件、单元文件与库导出（`control-before-rollback-<时间戳>.dump`） |
| 预检（`prod_preflight.sh --apply`） | 受保护文件的 md5 基线（`md5-before.txt`）；核对脚本比对基线用的就是它 |
| 安装、核对（`prod_verify.sh --apply`）、切换 nginx | 被改动的文件（安装失败时撤下的单元与环境文件、站点文件）、md5 清单与差异 |

保留规矩：

- 升级留下的备份只留最近两次升级的（回退到上一个版本用上一次升级的备份，再上一次的备用）。
- md5 基线只留最新登记的那一个；它在用的时候不删。
- 其余的（更早的升级备份与基线、核对记录、切换 nginx 时留下的站点文件备份）在下一次升级成功并核对之后删除。
- 删除备份是对生产的改动，做之前要得到用户的同意。别的程序（例如门户）放在这个目录里的备份，按它自己的规矩处理。
