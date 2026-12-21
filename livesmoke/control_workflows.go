package livesmoke

// smoke control 用的 workflow 与几个取字段的辅助函数。

import (
	"strconv"
	"strings"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

// smokeRepo 是冒烟事件用的假仓库。
func smokeRepo() *py.OD {
	return py.NewOD("provider", "atomgit", "full_name", "ohpcd/smoke")
}

const workflowPath = ".github/workflows/ci.yml"

var helloYAML = `
on: push
jobs:
  hello:
    runs-on: ubuntu-latest
    steps:
      - name: say
        run: echo hello from ohpcd
`

var stepFailYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo one
      - name: boom
        run: echo boom >&2; exit 3
      - run: echo never
`

var stepFlagsYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo first
      - if: false
        run: echo skipped
      - continue-on-error: true
        run: echo soft >&2; exit 7
      - run: echo last
`

var needsOKYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo building
  test:
    needs: build
    runs-on: ubuntu-latest
    steps:
      - run: echo testing
`

var needsFailYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: exit 1
  test:
    needs: build
    runs-on: ubuntu-latest
    steps:
      - run: echo testing
`

var continueJobYAML = `
on: push
jobs:
  risky:
    runs-on: ubuntu-latest
    continue-on-error: true
    steps:
      - run: exit 1
  after:
    needs: risky
    runs-on: ubuntu-latest
    steps:
      - run: echo after
`

// rerunFanYAML 重新运行用：build 必失败、test 跟着跳过、lint 与它们无关且成功
var rerunFanYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: exit 3
  test:
    needs: build
    runs-on: ubuntu-latest
    steps:
      - run: echo testing
  lint:
    runs-on: ubuntu-latest
    steps:
      - run: echo lint
`

var matrixYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        node: [18, 20]
    steps:
      - run: echo node ${{ matrix.node }}
`

var jobTimeoutYAML = `
on: push
jobs:
  slow:
    runs-on: ubuntu-latest
    timeout-minutes: 0.05
    steps:
      - run: sleep 30
`

var stepTimeoutYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - timeout-minutes: 0.05
        run: sleep 30
      - run: echo after
`

var sleepYAML = `
on: push
jobs:
  wait:
    runs-on: ubuntu-latest
    steps:
      - run: sleep 300
`

var noWorkerYAML = `
on: push
jobs:
  mac:
    runs-on: macos-latest
    steps:
      - run: echo never
`

var prYAML = `
on: pull_request
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: echo pr ok
`

var mainOnlyYAML = `
on:
  push:
    branches: [main]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo main
`

var startupFailYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo x
        working-directory: /etc
`

var shellWorkdirYAML = `
on: push
defaults:
  run:
    shell: bash
    working-directory: pkg
jobs:
  strict:
    runs-on: ubuntu-latest
    steps:
      - working-directory: .
        run: mkdir -p pkg
      - run: pwd
      - run: false | echo hi
  loose:
    runs-on: ubuntu-latest
    steps:
      - working-directory: .
        run: mkdir -p pkg
      - shell: sh
        run: false | echo hi
      - run: pwd
`

var envLayersYAML = `
on: push
env:
  WHO: workflow
  ONLY_WF: w
jobs:
  build:
    runs-on: ubuntu-latest
    env:
      WHO: job
      ONLY_JOB: j
    steps:
      - run: echo "$WHO/$ONLY_WF/$ONLY_JOB"
      - env:
          WHO: step
        run: echo "$WHO"
`

// expressionsYAML：表达式、缺省环境变量、文件命令、失败后按 if 判（PROTOCOL §3.13）。
// 冒烟事件是 push 到 refs/heads/main、actor octocat
var expressionsYAML = `
on: push
env:
  VER: "9"
jobs:
  build:
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        os: [linux]
    outputs:
      ver: ${{ steps.out.outputs.ver }}
    steps:
      - id: out
        env:
          WHICH: ${{ matrix.os }}
        run: |
          echo "ver=${{ env.VER }}-${WHICH}-${{ strategy.job-index }}" >> "$GITHUB_OUTPUT"
          echo "NEXT=from-env" >> "$GITHUB_ENV"
          echo "## smoke summary" >> "$GITHUB_STEP_SUMMARY"
      - name: report on ${{ runner.os }}
        if: github.event_name == 'push' && contains(github.ref, 'heads')
        run: |
          echo "out=$NEXT job=$GITHUB_JOB"
          echo "ci=$CI actions=$GITHUB_ACTIONS os=$RUNNER_OS arch=$RUNNER_ARCH"
          echo "actor=${{ github.actor }} event=${{ github.event_name }}"
          echo "total=${{ strategy.job-total }}"
      - if: ${{ failure() }}
        run: echo should-not-run
      - name: boom
        run: exit 1
      - if: always()
        run: echo cleanup
      - run: echo never
  downstream:
    needs: build
    if: always()
    runs-on: ubuntu-latest
    steps:
      - run: echo "got=${{ needs.build.outputs.ver }}"
`

var usesYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: echo never
`

var reservedEnvYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    env:
      OHPCD_FOO: x
    steps:
      - run: echo hi
`

var parallelYAML = `
on: push
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - run: sleep 3; echo a
  b:
    runs-on: ubuntu-latest
    steps:
      - run: sleep 3; echo b
`

var dispatchYAML = `
on: workflow_dispatch
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo dispatched
`

var bigOutputYAML = `
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: yes x | head -c 200000
`

var matrixMaxOneYAML = `
on: push
jobs:
  unit:
    runs-on: ubuntu-latest
    strategy:
      max-parallel: 1
      matrix:
        x: [a, b, c]
    steps:
      - run: sleep 2; echo x=${{ matrix.x }}
`

var matrixFailFastYAML = `
on: push
jobs:
  unit:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        x: [boom, slow-1, slow-2]
    steps:
      - run: |
          if [ "${{ matrix.x }}" = boom ]; then sleep 1; echo boom >&2; exit 1; fi
          sleep 150
`

// disabledPath 只有 workflow_disabled 一个场景用：中途断言失败也不会把别的场景用的工作流留在停用状态
const disabledPath = ".github/workflows/smoke-disabled.yml"

// usesRepo / calledPath：被调用的工作流不由事件带过来，控制面建 run 时经接入层取回；
// 接入层按本地目录模式运行，所以这个场景的 run 按接入层本地仓库 r3smoke/demo 建。
func usesRepo() *py.OD {
	return py.NewOD("provider", "atomgit", "full_name", "r3smoke/demo")
}

const calledPath = ".github/workflows/smoke-called.yml"

var jobUsesYAML = strings.ReplaceAll(`
on: push
jobs:
  deploy:
    uses: ./@CALLED@
    with:
      target: smoke
  notify:
    needs: deploy
    runs-on: ubuntu-latest
    steps:
      - run: echo "got=${{ needs.deploy.outputs.version }}"
`, "@CALLED@", calledPath)

var environmentYAML = `
on: push
jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: smoke-env
    steps:
      - run: echo deployed
`

var containerYAML = `
on: push
jobs:
  boxed:
    runs-on: ubuntu-latest
    container:
      image: node:20
    services:
      redis:
        image: redis:7
    steps:
      - run: echo never-in-a-container
`

// groupedYAML 在 workflow 前面加一个并发组；cancel 为真时同组里正在跑的那一个会被顶掉。
func groupedYAML(group, body string, cancel bool) string {
	head := "concurrency:\n  group: " + group + "\n"
	if cancel {
		head += "  cancel-in-progress: true\n"
	}
	return head + body
}

// holdYAML 只有一个作业：睡 sec 秒再打一行。用来把「正在跑」的窗口撑出来。
func holdYAML(sec int, tag string) string {
	return "on: push\n" +
		"jobs:\n" +
		"  hold:\n" +
		"    runs-on: ubuntu-latest\n" +
		"    steps:\n" +
		"      - run: sleep " + strconv.Itoa(sec) + "; echo done-" + tag + "\n"
}

// ── 取字段 ──

func stepsOf(j any) any {
	return orElse(get(orElse(get(j, "result"), py.NewOD()), "steps"), []any{})
}

func nums(j any) []any {
	return listComp(stepsOf(j), func(st any) any { return item(st, "number") })
}

func conclusions(j any) []any {
	return listComp(stepsOf(j), func(st any) any { return item(st, "conclusion") })
}

func tails(j any) []any {
	return listComp(stepsOf(j), func(st any) any { return get(st, "stdout_tail") })
}

func rc(run any) any { return item(run, "conclusion") }

func jc(job any) any { return item(job, "conclusion") }

// findJob 取 run 里键为 key 的那个作业；没有时报出有的作业键。
func findJob(run any, key string) any {
	jobs := item(run, "jobs")
	found := []any{}
	for _, j := range iterate(jobs) {
		if pyEq(item(j, "key"), key) {
			found = append(found, j)
		}
	}
	if len(found) == 0 {
		keys := listComp(jobs, func(j any) any { return item(j, "key") })
		throwf("SystemExit", "run 里没有作业 %s（有：%s）", repr(key), repr(keys))
	}
	return found[0]
}

// jobError 是作业级错误：Runner 写在结果文件里的，或控制面记在作业上的。
func jobError(j any) string {
	return pyStr(orElse(orElse(get(orElse(get(j, "result"), py.NewOD()), "error"), get(j, "error")), ""))
}

// taskState 是任务的 (状态, 失败过的尝试数, 尝试上限)。attempts 只在任务失败时才加一：一次跑完 = 0。
func taskState(s *controlSmoke, j any) tuple {
	t := s.task(item(j, "task_id"))
	return tuple{get(t, "status"), get(t, "attempts"), get(t, "max_attempts")}
}

func submit(s *controlSmoke, yamlText string, kw ...any) string {
	return pyStr(item(item(s.post(yamlText, kw...), "run"), "run_id"))
}

func rerun(s *controlSmoke, runID any, body *py.OD) any {
	// 重新运行（同一次运行多出一次尝试），返回重新打开后的 run
	var raw []byte
	if body != nil {
		raw = mustDumps(body, py.CompactJSON)
	}
	return item(unwrap(s.c.request("POST", "/v1/runs/"+pyStr(runID)+"/attempts", raw), "重新运行"), "run")
}

// awaitJob 等到某个作业进入指定状态，返回当时的 run。
func awaitJob(s *controlSmoke, runID, key, status string) any {
	begun := s.clock()
	for {
		run := s.get(runID)
		if pyEq(item(findJob(run, key), "status"), status) {
			return run
		}
		if s.clock()-begun > float64(s.maxWait) {
			throwf("SystemExit", "等 run %s 的作业 %s 变成 %s 超时（%ds）", pyStr(runID), key, status, s.maxWait)
		}
		s.sleep(0.5)
	}
}

// strList / rep 是断言里手写的字符串列表（后者对应 ["x"] * n）。
func strList(xs ...string) []any {
	out := make([]any, 0, len(xs))
	for _, x := range xs {
		out = append(out, x)
	}
	return out
}

func rep(x string, n int) []any {
	out := make([]any, n)
	for i := range out {
		out[i] = x
	}
	return out
}
