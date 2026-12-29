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

**nginx 站点文件。** 机器上还没有 `/etc/nginx/sites-enabled/buildbot` 时（全新安装，没有旧链路），要在运行 `prod_preflight.sh` 之前先建好它：预检核对站点文件的结构，带 `--apply` 时还把它登记进受保护文件的 md5 基线，文件不存在时这两项都跳过。先去掉 nginx 自带的默认站点——它也监听 80 端口、也标着 `default_server`，与本站点并存时 `nginx -t` 不通过——再写入下面这份最小的站点文件：

```bash
rm -f /etc/nginx/sites-enabled/default
cat > /etc/nginx/sites-available/buildbot <<'EOF'
server {
    listen 80 default_server;
    server_name _;

    location = /webhook {
        proxy_pass http://127.0.0.1:8098/webhook;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        client_max_body_size 1m;
    }

    location / {
        return 404;
    }
}
EOF
ln -sfn /etc/nginx/sites-available/buildbot /etc/nginx/sites-enabled/buildbot
nginx -t && systemctl reload nginx
```

写法上有三处是脚本依赖的：

- 一个 `server` 块，`listen 80 default_server`、`server_name _`。`prod_cutover_nginx.sh add-routes` 把新链路的转发规则（一行 include）加在监听 80 端口的 `server` 块开头；切换时的确认请求从本机发往 `127.0.0.1`，靠 `default_server` 落到这个块上。
- `location = /webhook` 恰好一块，里面恰好一行 `proxy_pass`：`switch-webhook` 只替换这一行，块数或行数不是这样时脚本拒绝改写。全新安装没有旧链路可指，`proxy_pass` 先指向一个本机回环地址上的占位端口（上面写的是 8098，换成本机没有服务在听的其他端口也可以），之后由 `switch-webhook` 换成新链路的接入层。占位端口上没有服务在听，切换之前经 nginx 的 `POST /webhook` 得到 502，这是预期的。
- `location /` 写成 `return 404`：新链路的入口只有 `add-routes` 加入的 `/webhook/atomgit` 与 `/runner-api/…`，其余路径都由 nginx 回 404。`prod_verify.sh --via-nginx` 对经 nginx 的 `POST /webhook/github` 的预期是 403 或 404，其中 404 就是这里回的。

## 升级

1. 本机：本机门禁与整套交叉测试通过之后，交叉编译 linux/amd64 的二进制（产物在 `dist/linux-amd64/`，附带 `SHA256SUMS` 与 `VERSION`）。本仓库的 `scripts/build.sh` 出的是公开构建（内核与 CI 功能包）；生产上用的是带 AI 功能包的构建，出包的做法另有说明，不公开，产物是同一组文件。
2. 把二进制上传到服务器，以 root 先跑演练，看一遍打印出来的动作：

   ```bash
   bash prod_upgrade_control.sh upgrade <新二进制> <它的 sha256> <版本号>
   ```

3. 说明步骤与回退办法，得到同意之后加 `--apply`。脚本依次做执行前检查、备份、确认没有任务处在上一版二进制不认识的状态、停三个服务、换二进制、补迁移、启动并做内容级核对；替换二进制之后任何一步没通过会自动回退。
4. 升级之后跑一遍 `prod_verify.sh`（本机核对）；要比对受保护文件的 md5 基线，加 `--baseline <登记基线的备份目录>`（基线由 `prod_preflight.sh --apply` 登记）。

升级期间三个服务停机，一般十几秒到一分钟。迁移不能自动回退：新迁移已经执行、而上一版二进制在迁移后的库上跑不起来时，要用升级时的库备份恢复（`prod_rollback_control.sh --restore-db --yes-restore-db --apply`，会丢掉升级之后产生的数据）。只换回上一版二进制用 `prod_rollback_control.sh --apply`。

### 第一次换成分仓以后的构建

从拆分前的构建换到分仓以后的构建（内核、持续集成功能包、AI 功能包各带自己的迁移），除了上面四步，还有下面三条。

**前提。** 服务端的迁移只对控制面所用的库运行。网关（门户后端）用的是另一个库，服务端的迁移不对它运行，所以门户后端自己的表、列和视图不在这里的前提里。控制面所用的库要已经用拆分前的构建升到最后一个迁移（032）。迁移程序启动时核对这一条：登记表里有记录、却没有 032 也没有 033 的库，进程不启动。

**对照迁移登记。** 拆分前的迁移一共 30 个文件，编号是 001–022、024、025、027–032（023、026 两个编号没有文件）；它们留在内核仓库的 `pgtest/legacy/`，只用来把已有的库升到拆分前的最后一版。切换以前只读地看一眼登记表的条数和最大的编号：30 条、最大的编号是 32，就是全部执行过。分仓以后的迁移程序只从自己的目录里找还没登记的文件，登记表里有、目录里没有的编号不报错，编号也不要求连续——登记里没有这两个编号，对升级没有影响。

**演练。** 切换以前把这 4 个迁移演练一遍：内核的基线、AI 功能包的基线、搬迁 10 列、持续集成功能包的基线（公开的构建只有内核的基线与持续集成功能包的基线这两个）。次序是内核的在前，然后各功能包按登记的先后、包内按编号执行；功能包之间的先后不影响结果。演练库按控制面所用的库的样子造：AI 功能包的十列都在、已执行到 032、没有门户后端的视图。在这样的库上，搬迁 10 列把数据拷进 AI 功能包的扩展表，再从内核的任务表上去掉这些列。2026-12-24 测试机上的一次切换就是在这样的库上做的：预演时把运行库转储到临时库，在临时库上补这 4 个迁移并做完整的启动自检，然后才替换程序。搬迁以后拆分前的构建不能再对着这个库运行，回退要连同库一起还原到升级时的备份（`--restore-db`）。

## 升级之后怎么核对

升级脚本自带内容级核对：探针正文、端口上的监听进程、版本、哈希、迁移的登记。`smoke control` 不在生产上跑——它的 33 个场景每个都要有强隔离的工位来接，生产上没有这样的工位，也不为了冒烟去加工位或改冒烟仓库的隔离级别（见 [docs/smoke.md](smoke.md) 第 1 节）。升级之后另外观察一次真实的心跳或一次真实的任务。

## 切换前后清点凭据

每次升级、回退的前后各运行一次 `deploy/credential_inventory.sh`（在服务器上以 root 运行；只读，不改文件、不改库），把两次的输出逐行比较，除时间那一行以外应当完全相同。有对不上的，先不继续，查清原因。

脚本只输出数量与指纹，不输出任何取值：

- 环境文件里属于凭据的配置项（签名密钥、服务令牌、数据库连接串、凭据的加密密钥等）：每一项的取值的 SHA-256 前 16 位；服务令牌另写条数。
- 控制面所用的库里存着凭据的表（工位凭据、任务凭据、登记票据、密钥、代码托管平台的令牌、接入层的仓库密钥等）：每张表的行数与指纹。指纹由数据库计算，取值不离开数据库。其中任务凭据（`task_credentials`）只数未吊销的记录：控制面每次启动以后的第一轮巡检会把已吊销的记录清理掉（系统审计链上记 `task_credentials.pruned`），连已吊销的一起数的话，每次升级、回退之后这一行都会与升级以前不同，而那是正常的清理，不是凭据出了问题。

不带参数时按生产的布局读 `/etc/ohpcd-scheduler/` 下的三个环境文件；库名缺省是 `ohpcd_control`，可以用环境变量 `OHPCD_CONTROL_DB` 改。退出码 0 表示全部查到。

运行的时刻：升级或回退的演练通过之后、带 `--apply` 运行之前一次；升级或回退完成、核对通过之后一次，并在之后的冒烟或真实任务之前（冒烟和真实任务会新增任务凭据，之后比较会有正常的差异）。

## 备份与保留

安装、升级、回退、切换 nginx 的脚本每次运行都新建一个备份目录；脚本自己不删除备份。目录里有什么，按留下它的脚本分四种：

| 哪种脚本留下的 | 目录里有什么 |
|---|---|
| 升级（`prod_upgrade_control.sh`） | 替换之前的二进制、三个环境文件、三个单元文件、nginx 站点文件、控制面库的整库导出（`control-before-upgrade-<时间戳>.dump`）、接入层小库的副本、md5 清单 |
| 回退（`prod_rollback_control.sh`） | 回退之前的二进制、环境文件、单元文件与库导出（`control-before-rollback-<时间戳>.dump`） |
| 预检（`prod_preflight.sh --apply`） | 受保护文件的 md5 基线（`md5-before.txt`）；核对脚本比对基线用的就是它 |
| 安装、核对（`prod_verify.sh --apply`）、切换 nginx | 被改动的文件（安装失败时撤下的单元与环境文件、站点文件）、md5 清单与差异 |

保留规矩：

- 升级留下的备份保留最近 3 次升级的运行库备份；回退要用的那一份（最近一次升级留下的）任何时候不删。
- 更早的在下一次升级的核对全部通过以后删除，作为升级以后的一个明确步骤：先只读列出，按确切的目录名删，再列一遍核对份数与大小。不在升级时自动删，也不加定时清理。
- 接入层小库的备份与同一次升级的运行库备份一起留。
- md5 基线只留最新登记的那一个；它在用的时候不删。
- 其余的（更早的基线、核对记录、切换 nginx 时留下的站点文件备份）在下一次升级成功并核对之后删除。
- 删除备份是对生产的改动，做之前要得到同意。按这几条清理已有的备份，排在分仓以后的构建上生产的那一批里提出，提出以前不删；脚本现在不做清理。别的程序（例如门户）放在这个目录里的备份，按它自己的规矩处理。
