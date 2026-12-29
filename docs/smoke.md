# 冒烟与运维小命令（`smoke`、`control issue-ticket`）

`ohpcd-scheduler` 自带五个不启动服务的小命令：三个对着正在运行的控制面 / 接入层做端到端检查，两个签发凭据（一枚管理员令牌、一枚工位注册票据）。它们都编译在二进制里，不需要另外的脚本环境。

| 命令 | 做什么 |
|---|---|
| `ohpcd-scheduler smoke control` | 控制面冒烟：建 run、等工位执行、核对结果，共 33 个场景 |
| `ohpcd-scheduler smoke ingress` | 接入层冒烟：模拟 AtomGit 事件，核对验签、建 run、回写评论、手动触发与对账，共 43 项 |
| `ohpcd-scheduler smoke simulate` | 送一个事件和一个 workflow 文件进控制面，等它跑完，结论按 JSON 输出 |
| `ohpcd-scheduler smoke token` | 用门户的 JWT 密钥签一枚管理员令牌 |
| `ohpcd-scheduler control issue-ticket` | 签一枚工位注册票据，明文写进指定的新文件 |

阅读约定：

- 文中的示例按部署说明里那套部署的布局写：配置都在 `/etc/ohpcd-scheduler/` 下，二进制在 `/opt/ohpcd-scheduler/bin/ohpcd-scheduler`。冒烟命令的缺省地址是两个服务不给设置时的监听地址（控制面 `127.0.0.1:8091`、接入层 `127.0.0.1:8092`，都只监听回环地址）；服务监听在别的地址、配置文件在别处时，要带上对应的选项。
- 冒烟命令会向正在运行的服务发真实请求，建出真实的 run、任务与评论。`smoke ingress` 每次用唯一的合并请求号与投递前缀，与同时进行的其它冒烟互不干扰。
- 各命令的选项与缺省值可以用 `ohpcd-scheduler smoke <命令> -h` 查看。参数写错（缺必填项、数字格式不对、选项不认识）都是退出码 2。
- 本文只写配置项的名字与文件路径，不写任何令牌、密钥的值。

## 1. `smoke control`：控制面冒烟

对控制面跑 33 个场景，每个场景建 run、等工位执行、核对结果。服务令牌取环境变量 `OHPCD_CONTROL_SERVICE_TOKENS` 的第一项（格式 `name:token,…`）。

| 选项 | 缺省值 | 说明 |
|---|---|---|
| `--base-url` | 环境变量 `OHPCD_CONTROL_BASE_URL`，再没有就是 `http://127.0.0.1:8091` | 控制面地址 |
| `--only` | 空（全部场景） | 只跑点名的场景，逗号分隔 |
| `--wait` | `180` | 单个 run 最多等多少秒 |
| `--verbose` | 关 | 通过的场景也打印完整的核对报告 |
| `--env-file` | 不读 | 先把这个 `KEY=VALUE` 文件读进环境变量；进程里已有的键不覆盖 |

控制面的配置（含服务令牌）在它的环境变量文件里。冒烟跑完就退出，可以用一个临时单元跑，配置从文件来、不经过命令行：

```bash
sudo systemd-run --wait --pipe --collect --unit=ohpcd-smoke-control \
    /opt/ohpcd-scheduler/bin/ohpcd-scheduler smoke control \
    --env-file /etc/ohpcd-scheduler/control.env
```

已经加载了这份配置的 shell 里可以直接跑，也可以只跑其中几个场景：

```bash
/opt/ohpcd-scheduler/bin/ohpcd-scheduler smoke control --only hello,step_fail --verbose
```

输出每个场景一行：`PASS <场景> <秒数>s run=#<编号> <结论>` 或 `FAIL <场景> … wait=<秒数>`。没过的场景下面逐条列出没对上的地方，并打印完整的核对报告（带 `--verbose` 时通过的场景也打印）。最后空一行，是汇总 `<通过数>/<总数> 通过，<秒数>s`。

退出码：`0` 全部通过；`1` 有场景没通过、点名的场景不存在，或取不到服务令牌；`2` 参数写错，或 `--env-file` 读不了。

### 跑之前先确认有工位能接任务

每个场景都建一个真实的 run，要有在线、隔离级别满足冒烟仓库要求的工位来接，场景才会跑完。没有这样的工位时 run 一直排队，场景等到 `--wait` 的上限后按没通过报告，排队中的 run 留在控制面里，需要时经控制面的取消接口取消。

所以跑之前先做两项只读的查看：这台控制面上有没有在线、隔离级别不低于冒烟仓库要求的工位；冒烟仓库登记的隔离级别是多少。

另有两个场景各有前提。`uses_checkout_no_source` 与 `job_uses` 的 run 要经接入层取工作流：控制面得连得上接入层，接入层的本地仓库 `r3smoke/demo` 里要有 `smoke-called.yml`。`job_uses` 的 run 按仓库 `r3smoke/demo` 建，它的最低隔离级别是 `workspace`，而仓库的降级任务只派给登记人是仓库负责人的工位，或平台运营的公共机器（规则见 `docs/control-spec.md`「降级任务派给谁、谁能改最低隔离级别」）。接任务的工位两种都不是时，这个场景的 run 一样一直排队，其余场景照常通过；这时换一台由 `r3smoke/demo` 的负责人登记的工位来接，或由平台管理员给这台工位补写登记人（`PATCH /v1/workers/{worker_id}`）。

生产上没有强隔离的工位，升级之后不在生产上跑 `smoke control`，也不为了冒烟去加工位或改冒烟仓库的隔离级别。生产上升级之后的核对是升级脚本自带的内容级核对（探针正文、端口上的监听进程、版本、哈希、迁移的登记），另外观察一次真实的心跳或一次真实的任务。

## 2. `smoke ingress`：接入层冒烟

模拟 AtomGit 的事件打给接入层，核对「验签 → 落库 → 建 run → 工位执行 → 回写评论 → 手动触发 → 与控制面对账」这条链，共 43 项。

| 选项 | 缺省值 | 说明 |
|---|---|---|
| `--url` | `http://127.0.0.1:8092` | 接入层地址 |
| `--env` | `/etc/ohpcd-scheduler/ingress.env` | 接入层的 `KEY=VALUE` 配置文件，从中取 `OHPCD_WEBHOOK_WEBHOOK_SECRET` 与 `OHPCD_WEBHOOK_CONTROL_TOKEN` |
| `--timeout` | `300` | 每一项核对最多等多少秒 |

接入层监听在别的地址、或者配置文件在别处时，对应的选项要带上：

```bash
/opt/ohpcd-scheduler/bin/ohpcd-scheduler smoke ingress \
    --url http://127.0.0.1:8093 --env /path/to/ingress.env --timeout 420
```

输出先是接入层地址、合并请求号与投递前缀，之后按环节分组（`【拒绝】`、`【受理】`……），每一项一行（`  ✓ …` 或 `  ✗ …`），最后空一行，是汇总 `冒烟 <标签>：<通过数> 通过 / <失败数> 失败`。

退出码：`0` 全部通过；`1` 有核对没通过，或检查中途出错（原因打到标准错误）；`2` 参数写错，或 env 文件里缺上面两个键。

## 3. `smoke simulate`：送一个事件进控制面

把一个手写的归一化事件连同 workflow 文件送进控制面（`POST /v1/runs`），等这个 run 跑完，把运行与作业的结论按 JSON 打印到标准输出。服务令牌的取法与 `smoke control` 相同。

| 选项 | 缺省值 | 说明 |
|---|---|---|
| `--base-url` | 环境变量 `OHPCD_CONTROL_BASE_URL`，再没有就是 `http://127.0.0.1:8091` | 控制面地址 |
| `--event` | `push` | 事件类型：`push`、`pr`、`dispatch` |
| `--workflow` | 必填 | workflow YAML 文件的路径 |
| `--path` | `.github/workflows/ci.yml` | workflow 在仓库里的路径 |
| `--repo` | `atomgit/ohpcd/smoke` | `provider/owner/name`；不写成 `provider/…` 时退出码是 `1` |
| `--delivery` | 每次新生成 | 投递 id（幂等键的一部分） |
| `--wait` | `180` | 最多等多少秒 |
| `--approve` | 关 | run 停在需要人工放行时自动放行 |
| `--cancel-after` | 不取消 | 建 run 后过这么多秒取消它（可以带小数） |
| `--poll` | `1` | 轮询间隔（秒） |

`--workflow` 给一个 workflow 文件（例如仓库里的 `ci.yml`）。服务令牌在控制面的环境变量文件里；这个命令没有 `--env-file`，配置由临时单元加载：

```bash
sudo systemd-run --wait --pipe --collect --unit=ohpcd-smoke-simulate \
    -p EnvironmentFile=/etc/ohpcd-scheduler/control.env \
    /opt/ohpcd-scheduler/bin/ohpcd-scheduler smoke simulate \
    --workflow <workflow 文件> --event pr --approve
```

标准输出是一个缩进两格的 JSON 对象：`delivery_id`、`event`、`service_token`（服务令牌的名字）、`created`、`reason`、`replay`（这一次是不是重放）、`elapsed_sec`，以及建出 run 之后的 `summary`——run 的状态、结论和每个作业（连同步骤）的结果。带 `--approve` 放行过之后多一项 `approved`，带 `--cancel-after` 取消过之后多一项 `cancelled_at_sec`。出错时原因写到标准错误。

退出码：`0` run 收尾且结论是 `success`；`1` 结论不是 `success`、停在需要人工放行而没有 `--approve`、没有建出 run、取不到服务令牌、`--repo` 的写法不对，或检查出错；`2` 参数写错，或等到超时 run 还没收尾。

## 4. `smoke token`：签一枚管理员令牌

用门户的 JWT 密钥签一枚管理员令牌，只写标准输出（不带换行），密钥不出现在任何输出里。

| 选项 | 缺省值 | 说明 |
|---|---|---|
| `--env` | `/etc/ohpcd/secrets.env` | 门户的 `KEY=VALUE` 密钥文件，从中取 `JWT_SECRET` 与 `ADMIN_GITCODE_LOGINS`（各取文件里的第一个值） |
| `--minutes` | `60` | 令牌的有效期（分钟） |

签出来的是管理员令牌：只写进只有自己能读的文件，不要写到 `/tmp` 这类公共目录，用完删掉。

```bash
sudo sh -c 'umask 077; /opt/ohpcd-scheduler/bin/ohpcd-scheduler smoke token > <只有自己能读的文件>'
```

退出码：`0`；`1` 密钥文件读不了，或里面缺上面两个键之一；`2` 参数写错。

## 5. `control issue-ticket`：签一枚工位注册票据

签一枚工位注册票据，明文只写进 `--out` 指定的那个新文件（权限 `0600`），不打印到任何输出。票据由控制面的凭证服务签发，库里只存它的哈希。

配置与 `control` 子命令是同一套环境变量 `OHPCD_CONTROL_*`（连接库、JWT 密钥等），另外租户取环境变量 `OHPCD_CONTROL_DEFAULT_TENANT_ID`，没有设就是退出码 `2`。

| 选项 | 缺省值 | 说明 |
|---|---|---|
| `--out` | 必填 | 票据明文写入的文件；必须是新文件，上级目录不存在就建出来 |
| `--owner` | 当前用户 | 文件属主（用户名） |
| `--max-uses` | `1` | 这张票据能登记几次 |
| `--ttl-minutes` | `60` | 有效期（分钟） |
| `--group` | 租户的默认组 | 用这张票据登记的工位进哪个工位组（按名字找，不分大小写） |
| `--hostname` | 不限定 | 这张票据只能用来登记这个主机名 |
| `--note` | `ohpcd-scheduler control issue-ticket` | 票据的签发人（审计记录里的 `created_by`），也是用这张票据登记的工位的登记人（`workers.registered_by`；重新登记不改登记人）。这个命令签出的票据总带着签发人，缺省就是上面这段命令名，这样的工位既不是仓库负责人登记的工位，也不是平台运营的公共机器，领不到任何仓库的降级任务；要让工位算作其中之一，`--note` 填那位仓库负责人或平台管理员的门户用户名，规则见 `docs/control-spec.md`「降级任务派给谁、谁能改最低隔离级别」。空串不收（签不出，退出码 `2`） |

工位程序启动时从它配置的票据路径读票据并自动登记，登记成功后删掉这个文件（做法见工位程序的部署说明）；票据文件的属主必须是运行工位程序的用户。控制面的配置由临时单元从环境变量文件加载：

```bash
sudo systemd-run --wait --pipe --collect --unit=ohpcd-issue-ticket \
    -p EnvironmentFile=/etc/ohpcd-scheduler/control.env \
    /opt/ohpcd-scheduler/bin/ohpcd-scheduler control issue-ticket \
    --out <票据文件的路径> --owner <运行工位程序的用户> --ttl-minutes 30
```

`--out` 指的文件已经存在时命令直接拒绝（退出码 `2`），不覆盖——换一个文件名，或者先把用过的票据文件移走。

主机名已经登记过工位的（重新登记，例如重装、换令牌）必须带 `--hostname`：不限定的票据只能登记这个租户里还没有工位记录的主机名。重新登记成功后，这台工位之前的工位令牌全部作废。

退出码：`0` 签好并写好；`2` 参数写错、租户没配、`--out` 指的文件已经有了，或签不出（工位组不存在、参数不合法）；`4` 配置不对，或连不上数据库；`1` 其它运行错误（文件写不进去、属主改不了）。

## 6. 约定

- 参数错误的提示文字由 Go 的 flag 包打印，退出码是 `2`；`-h` 看完用法后的退出码也是 `2`（与本二进制的其它子命令一致）。
- `smoke simulate` 与 `smoke ingress` 中途出错时只打印一行「异常类名: 原因」。
- `smoke token` 签出来的令牌是 HS256 的 JWT，载荷的字段是 `sub`、`username`、`role`、`iat`、`exp`、`jti`。
- `control issue-ticket` 在 `--owner` 给了不存在的用户名时，在签发票据之前就拦下（退出码 `2`）。

## 7. 代码位置

- 实现：`livesmoke/`（冒烟、签令牌、签票据）。
- 命令行：`entry/smoke.go`、`entry/issue_ticket.go`。
- 测试：`entry/smoke_test.go`、`entry/issue_ticket_test.go` 核对参数与退出码；`livesmoke/*_test.go` 核对输出与发出的请求。
