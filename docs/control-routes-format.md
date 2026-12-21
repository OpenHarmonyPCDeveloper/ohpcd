# 路由登记清单（ohpcd-control-routes/1）

版本 1（2026-12-20）。路由登记清单写出这个构建里登记的全部路由，每条写明所属的功能包、方法、路径、身份依赖，是不是
工位侧任务级接口，是不是登记为门户可以转发。门户（平台仓库）按它生成转发白名单。清单的格式由两个仓库共同遵守：
这边给出清单并核对，门户那一侧按同一份格式核对后再用（实现是平台仓库的 `web/scripts/control-api-routes/format.mjs`）。

## 1. 清单从哪里来

- 导出命令：`ohpcd-scheduler export-routes [--out 文件]`。按这个构建里登记的路由生成清单，写到标准输出或 `--out`
  指定的文件。不连库、不读配置：清单的内容只取决于这个构建里装了哪些功能包——本仓库的发行入口（`cmd/ohpcd-scheduler`）
  装内核与 CI 功能包；带 AI 功能包的构建（另有说明，不公开）另装 AI 功能包；调用方还可以带来自己的功能包（入口 `extraFeatures` 里登记的）。
- 仓库里留一份：`docs/control-routes.json`，是公开构建（内核与 CI 功能包）的清单。测试核对它与现在登记的路由逐条相同
  （`entry/export_routes_test.go`），路由有改动而清单没有重新导出时测试不通过。
- `source` 写明给出清单的程序与版本：`ohpcd-scheduler <版本号>`。
- 接口文档的三页（`/docs`、`/openapi.json`、`/docs/oauth2-redirect`）不在清单里：它们只在进程环境变量
  `OHPCD_DOCS_ENABLED=1` 时登记，也不在 `/v1/` 之下，门户不转发。

## 2. 格式

一个 JSON 文件，顶层四项，顺序固定：

| 字段 | 内容 |
|---|---|
| `schema` | 版本号，现在是 `ohpcd-control-routes/1` |
| `source` | 这份清单是哪个程序、哪个版本给出的，不为空 |
| `packages` | 这个构建里装了哪些功能包：小写字母开头的字母、数字、连字符，按字典序排列，不重复。内核记为 `kernel` |
| `routes` | 路由记录，每条路由的每个方法一条，按路径、再按方法（GET、POST、PUT、PATCH、DELETE、HEAD、OPTIONS）排列 |

每条记录七项，顺序固定：

| 字段 | 内容 |
|---|---|
| `name` | 路由名，小写字母开头的字母、数字、下划线 |
| `package` | 所属功能包，取自 `packages`；内核自己的路由是 `kernel` |
| `method` | HTTP 方法 |
| `path` | 路径模板，以 `/` 开头，每一段是字面量或 `{参数名}`，参数名是小写字母开头的字母、数字、下划线，同一条路径里不重复；没有空段，末尾不带斜杠 |
| `identity` | 身份依赖，按执行的先后；没有身份依赖时是空数组。取值见下 |
| `worker_task` | 是不是工位侧任务级接口（`true` 时路径必须在 `/v1/runners/tasks/` 之下） |
| `portal` | 是不是登记为门户可以转发（条件见第 3 节） |

`identity` 的取值：`require_user`、`require_admin`、`require_approver`、`require_admin_or_service`、`require_user_or_service`，
以及只认机器的 `require_worker`、`require_service`、`_internal`、`_scoped_token`、`_fencing`。内核新加一种身份依赖时，
先在 `ohpcd-kernel/control/api/routes_document.go` 的 `knownIdentity` 里登记，再改这份说明和门户那一侧的核对。

核对时不通过的情况（实现是 `ohpcd-kernel/control/api/routes_document_check.go` 的 `CheckRoutesDocument`，导出时与测试里都用它）：

1. `schema` 不是 `ohpcd-control-routes/1`；顶层或记录缺少字段、多出字段、字段次序不对；字段的类型不对；
   功能包、名字、路径、身份依赖的写法不对。要增减字段就换一个版本号。
2. 方法与路径都相同的记录多于一条；方法与路径的形状相同、只是参数名不同的记录多于一条。门户按形状找记录，重复就分不清
   该用哪一条。
3. `portal` 是 `true`，却不满足第 3 节的四个条件。
4. 文件不是规范写法：两格缩进、字段次序如表、末尾一个换行。同一条清单只有一种写法，摘要值才能比较。

格式全部通过时，核对给出文件内容的 SHA-256 作为摘要值；有错误时不给摘要值，错误最多列 30 条。

## 3. 登记为「门户可以转发」的条件

一条路由登记为门户可以转发，要同时满足：

1. 路径在 `/v1/` 之下。
2. 方法是 GET、POST、PUT、PATCH、DELETE 之一。
3. 不是工位侧任务级接口。
4. 身份依赖里没有只认机器的那几种（`require_worker`、`require_service`、`_internal`、`_scoped_token`、`_fencing`）。

## 4. 服务端怎么登记

- 每条路由显式写出是不是门户可以转发，不按身份依赖自动判断：内核的路由在 `ohpcd-kernel/control/api/routes.go` 的路由表里
  写 `portal`，功能包的路由在登记时写 `api.Route.Portal`。缺省是不转发。
- 满足四个条件却没有登记为可以转发的只有工位登记接口 `POST /v1/runners/register`：它不带身份依赖，凭请求体里的登记
  票据，不能让浏览器经门户转发。新加的路由满足四个条件时，要么登记为可以转发，要么在
  `ohpcd-kernel/control/api/routes_document_test.go` 的 `notPortalThoughEligible` 里写明。
- 登记为可以转发却不满足四个条件的某一条，是登记错误：功能包登记时就被拒绝（`api.Route` 的核对），控制面起不来。
- 清单里每条路由的 `package` 按登记的功能包写：内核自己的路由是 `kernel`，功能包的路由是它的名字（`ci`、`ai`）。

## 5. 检查用例

| 编号 | 用例 | 测试 |
|---|---|---|
| 1 | 登记为门户可以转发的路由都满足四个条件；满足四个条件却没有登记的只有工位登记接口 | `ohpcd-kernel/control/api` 的 `TestPortalRoutesMeetTheConditions` |
| 2 | 功能包登记一条可以转发却不满足条件的路由，四种情形各被拒绝一次，错误里写明是哪一条 | `TestRouteCheckPortal` |
| 3 | 按正式装配生成的清单合格式，摘要值等于文件内容的 SHA-256；接口文档三页不在清单里 | `TestRoutesDocumentPassesItsOwnCheck` |
| 4 | 核对拒绝每一种不合格的内容（版本号、字段、功能包、名字、路径、身份依赖、四个条件、重复、次序）与写法（缩进、换行、重复的字段、多余的内容、类型），有错误时不给摘要值 | `TestCheckRoutesDocumentAccepts`、`TestCheckRoutesDocumentValues`、`TestCheckRoutesDocumentText` |
| 5 | 仓库里的 `docs/control-routes.json` 与现在登记的路由逐条相同，并且合格式；调用方带来的功能包也列在清单里 | `ohpcd-kernel/control/app` 的 `TestRoutesDocumentInRepo`、`TestRoutesDocumentListsExtraFeatures` |
| 6 | `export-routes` 写到标准输出或 `--out` 指定的文件，内容合格式，来源带着版本号；参数不对时退出码是 2 | `cmd/ohpcd-scheduler` 的 `TestExportRoutes` |

## 6. 改动的做法

- 路由有增删、登记项变了：重新导出 `docs/control-routes.json`（`go run ./cmd/ohpcd-scheduler export-routes --out
  docs/control-routes.json`），连同这份说明（如果格式或登记有变）一起提交，并知会「OHPCD-平台门户」会话
  （给出提交号与清单文件的摘要值）。
- 格式的字段有增删或含义变了：换一个新的版本号，不改旧版本的含义；这边（`routes_document.go`、
  `routes_document_check.go`、这份说明）与门户那一侧（`format.mjs`、它的说明）同时改，先在两边的约定里对齐再实现。
