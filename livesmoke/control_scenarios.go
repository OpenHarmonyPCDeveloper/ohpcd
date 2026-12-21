package livesmoke

// smoke control 的 33 个场景，顺序固定（冒烟报告按这个顺序列出）。
// 每个函数照 Python 直译：取字段、比较都走 pyvals.go 里的函数，出错时抛出 *pyExc，
// 由 runControl 接住记成「请求出错」或「脚本异常」。

import (
	"fmt"
	"strings"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

type scenarioFunc func(*controlSmoke)

var scenarioTable = []struct {
	name string
	fn   scenarioFunc
}{
	{"hello", scenarioHello},
	{"step_fail", scenarioStepFail},
	{"step_flags", scenarioStepFlags},
	{"needs_ok", scenarioNeedsOK},
	{"needs_fail", scenarioNeedsFail},
	{"continue_on_error_job", scenarioContinueOnErrorJob},
	{"matrix", scenarioMatrix},
	{"job_timeout", scenarioJobTimeout},
	{"step_timeout", scenarioStepTimeout},
	{"cancel", scenarioCancel},
	{"cancel_queued", scenarioCancelQueued},
	{"pr_approval", scenarioPRApproval},
	{"replay", scenarioReplay},
	{"not_triggered", scenarioNotTriggered},
	{"startup_failure", scenarioStartupFailure},
	{"shell_workdir", scenarioShellWorkdir},
	{"env_layers", scenarioEnvLayers},
	{"expressions", scenarioExpressions},
	{"uses_checkout_no_source", scenarioUsesCheckoutNoSource},
	{"reserved_env", scenarioReservedEnv},
	{"parallel", scenarioParallel},
	{"dispatch", scenarioDispatch},
	{"big_output", scenarioBigOutput},
	{"concurrency_queue", scenarioConcurrencyQueue},
	{"concurrency_cancel_in_progress", scenarioConcurrencyCancelInProgress},
	{"max_parallel", scenarioMaxParallel},
	{"fail_fast", scenarioFailFast},
	{"rerun_attempt_all", scenarioRerunAttemptAll},
	{"rerun_attempt_failed", scenarioRerunAttemptFailed},
	{"workflow_disabled", scenarioWorkflowDisabled},
	{"job_uses", scenarioJobUses},
	{"job_environment", scenarioJobEnvironment},
	{"job_container_unsupported", scenarioJobContainerUnsupported},
}

var scenarioByName = func() map[string]scenarioFunc {
	m := make(map[string]scenarioFunc, len(scenarioTable))
	for _, sc := range scenarioTable {
		m[sc.name] = sc.fn
	}
	return m
}()

// scenarioNames 按定义顺序列出全部场景名。
func scenarioNames() []string {
	names := make([]string, 0, len(scenarioTable))
	for _, sc := range scenarioTable {
		names = append(names, sc.name)
	}
	return names
}

func scenarioHello(s *controlSmoke) {
	d := s.post(helloYAML)
	run := s.wait(item(item(d, "run"), "run_id"), nil, false)
	s.remember(run)
	s.eq(tuple{item(d, "created"), item(d, "reason"), item(d, "replay")}, tuple{true, nil, false}, "hello: 新建")
	s.eq(tuple{item(run, "status"), rc(run)}, tuple{"completed", "success"}, "hello: run")
	j := findJob(run, "hello")
	s.eq(tuple{jc(j), nums(j)}, tuple{"success", []any{1}}, "hello: 作业与步骤序号")
	st := item(stepsOf(j), 0)
	got := tuple{item(st, "name"), item(st, "exit_code"), item(st, "stdout_tail")}
	s.eq(got, tuple{"say", 0, "hello from ohpcd\n"}, "hello: 输出")
	s.eq(taskState(s, j), tuple{"completed", 0, 1}, "hello: 任务")
}

func scenarioStepFail(s *controlSmoke) {
	run := s.wait(submit(s, stepFailYAML), nil, false)
	s.remember(run)
	j := findJob(run, "build")
	s.eq(tuple{rc(run), jc(j), nums(j)}, tuple{"failure", "failure", []any{1, 2, 3}}, "step_fail: run / 作业")
	// 失败后循环不中断：后面的步骤照常判 if，没写的（= success()）记 skipped（同 actions/runner）
	s.eq(conclusions(j), strList("success", "failure", "skipped"),
		"step_fail: 失败之后没写 if 的步骤记 skipped")
	st := item(stepsOf(j), 1)
	got := tuple{item(st, "name"), item(st, "exit_code"), item(st, "stderr_tail")}
	s.eq(got, tuple{"boom", 3, "boom\n"}, "step_fail: 失败步骤")
	s.eq(taskState(s, j), tuple{"completed", 0, 1}, "step_fail: 任务完成、不重试")
}

func scenarioStepFlags(s *controlSmoke) {
	run := s.wait(submit(s, stepFlagsYAML), nil, false)
	s.remember(run)
	j := findJob(run, "build")
	s.eq(tuple{rc(run), jc(j)}, tuple{"success", "success"}, "step_flags: run / 作业")
	s.eq(nums(j), []any{1, 2, 3, 4}, "step_flags: 步骤序号")
	// outcome 是这一步本身的结果（continue-on-error 之前），conclusion 是之后的
	// （容错步骤：failure → success）
	s.eq(listComp(stepsOf(j), func(st any) any { return item(st, "outcome") }),
		strList("success", "skipped", "failure", "success"), "step_flags: outcome 照记失败")
	s.eq(conclusions(j), strList("success", "skipped", "success", "success"), "step_flags: 各步结论")
	s.eq(item(item(stepsOf(j), 1), "started_at"), nil, "step_flags: if:false 不执行")
	s.eq(item(item(stepsOf(j), 2), "exit_code"), 7, "step_flags: 软失败步骤的退出码照记")
	s.eq(item(tails(j), 3), "last\n", "step_flags: 软失败之后的步骤照常执行")
}

func scenarioNeedsOK(s *controlSmoke) {
	run := s.wait(submit(s, needsOKYAML), nil, false)
	s.remember(run)
	build, test := findJob(run, "build"), findJob(run, "test")
	s.eq(tuple{rc(run), jc(build), jc(test)}, tuple{"success", "success", "success"}, "needs_ok")
	ordered := pyCompare(item(build, "completed_at"), item(test, "started_at")) <= 0
	s.ok(ordered, "needs_ok: 先 build 后 test", item(test, "started_at"))
}

func scenarioNeedsFail(s *controlSmoke) {
	run := s.wait(submit(s, needsFailYAML), nil, false)
	s.remember(run)
	build, test := findJob(run, "build"), findJob(run, "test")
	s.eq(tuple{rc(run), jc(build)}, tuple{"failure", "failure"}, "needs_fail: run / 上游")
	s.eq(tuple{jc(test), item(test, "task_id")}, tuple{"skipped", nil}, "needs_fail: 下游跳过、不建任务")
}

func scenarioContinueOnErrorJob(s *controlSmoke) {
	run := s.wait(submit(s, continueJobYAML), nil, false)
	s.remember(run)
	risky, after := findJob(run, "risky"), findJob(run, "after")
	s.eq(jc(risky), "failure", "continue_on_error_job: 作业本身记失败")
	s.eq(tuple{rc(run), jc(after)}, tuple{"success", "success"}, "continue_on_error_job: run 与下游")
}

func scenarioMatrix(s *controlSmoke) {
	run := s.wait(submit(s, matrixYAML), nil, false)
	s.remember(run)
	// GitHub 同款：矩阵作业的展示名 = 作业名 + " (" + 矩阵值 + ")"
	s.eq(listComp(item(run, "jobs"), func(j any) any { return item(j, "name") }),
		strList("build (18)", "build (20)"), "matrix: 组合")
	s.eq(rc(run), "success", "matrix: run")
	s.eq(listComp(item(run, "jobs"), func(j any) any { return item(tails(j), 0) }),
		strList("node 18\n", "node 20\n"), "matrix: 值换进步骤")
}

func scenarioJobTimeout(s *controlSmoke) {
	t0 := s.clock()
	run := s.wait(submit(s, jobTimeoutYAML), nil, false)
	s.remember(run)
	j := findJob(run, "slow")
	s.eq(tuple{rc(run), jc(j)}, tuple{"timed_out", "timed_out"}, "job_timeout: 结论")
	s.has(jobError(j), "作业超时（上限 3 秒）", "job_timeout: 作业错误")
	s.eq(taskState(s, j), tuple{"completed", 0, 1}, "job_timeout: 任务完成、不重试")
	took := round1(s.clock() - t0)
	s.ok(took < 40, "job_timeout: 0.05 分钟 ≈ 3 秒就收尾", took)
}

func scenarioStepTimeout(s *controlSmoke) {
	t0 := s.clock()
	run := s.wait(submit(s, stepTimeoutYAML), nil, false)
	s.remember(run)
	j := findJob(run, "build")
	s.eq(tuple{rc(run), jc(j)}, tuple{"failure", "failure"}, "step_timeout: 结论")
	s.eq(nums(j), []any{1, 2}, "step_timeout: 超时之后的步骤记 skipped、不执行")
	s.eq(conclusions(j), strList("failure", "skipped"), "step_timeout: 各步结论")
	s.eq(get(item(stepsOf(j), 0), "error"), "timed_out", "step_timeout: 步骤错误代码")
	s.has(jobError(j), "超时（上限 3 秒）", "step_timeout: 作业错误")
	took := round1(s.clock() - t0)
	s.ok(took < 40, "step_timeout: 0.05 分钟 ≈ 3 秒就收尾", took)
}

func scenarioCancel(s *controlSmoke) {
	runID := submit(s, sleepYAML)
	cancelAfter := 5.0
	run := s.wait(runID, &cancelAfter, false)
	s.remember(run)
	j := findJob(run, "wait")
	s.eq(tuple{rc(run), jc(j)}, tuple{"cancelled", "cancelled"}, "cancel: 结论")
	s.eq(rc(s.cancel(runID)), "cancelled", "cancel: 重复取消幂等")
}

func scenarioCancelQueued(s *controlSmoke) {
	d := s.post(noWorkerYAML)
	first := s.get(item(item(d, "run"), "run_id"))
	mac := findJob(first, "mac")
	s.eq(item(first, "status"), "queued", "cancel_queued: run 排队中")
	s.eq(tuple{item(mac, "status"), truthy(item(mac, "task_id"))}, tuple{"queued", true}, "cancel_queued: 任务已建、没人领")
	s.eq(get(s.task(item(mac, "task_id")), "status"), "queued", "cancel_queued: 任务排队中")
	run := s.cancel(item(item(d, "run"), "run_id"))
	s.remember(run)
	s.eq(tuple{item(run, "status"), rc(run)}, tuple{"completed", "cancelled"}, "cancel_queued: 取消")
	mac = findJob(run, "mac")
	s.eq(tuple{jc(mac), item(mac, "error")}, tuple{"cancelled", "run_cancelled"}, "cancel_queued: 作业")
	s.eq(get(s.task(item(mac, "task_id")), "status"), "dead_letter", "cancel_queued: 任务进死信")
}

func scenarioPRApproval(s *controlSmoke) {
	d := s.post(prYAML, "event", "pr")
	waiting := item(d, "run")
	s.eq(tuple{item(d, "created"), item(d, "reason")}, tuple{true, "write_access_not_granted"}, "pr: 无写权限要放行")
	seen := tuple{item(waiting, "status"), item(findJob(waiting, "check"), "status")}
	s.eq(seen, tuple{"action_required", "waiting"}, "pr: 状态")
	run := s.wait(item(waiting, "run_id"), nil, true)
	s.remember(run)
	s.eq(tuple{item(run, "status"), rc(run)}, tuple{"completed", "success"}, "pr: 放行后跑完")
	resp := s.c.request("POST", fmt.Sprintf("/v1/runs/%s/approve", pyStr(item(run, "run_id"))), nil)
	s.eq(resp.status, 409, "pr: 不在等待时放行 → 409")
	fork := s.post(prYAML, "event", "pr", "fork", true, "write_access", true, "pull_number", 2)
	s.eq(tuple{item(fork, "created"), item(fork, "reason")}, tuple{true, "fork_pull_request"}, "pr: fork PR 要放行")
	gone := s.wait(item(s.cancel(item(item(fork, "run"), "run_id")), "run_id"), nil, false)
	s.eq(rc(gone), "cancelled", "pr: 等待放行的 run 可以取消")
}

func scenarioReplay(s *controlSmoke) {
	delivery := "smoke-replay-" + s.newHex()[:8]
	first := s.post(helloYAML, "delivery", delivery)
	again := s.post(helloYAML, "delivery", delivery)
	got := tuple{item(again, "created"), item(again, "reason"), item(again, "replay")}
	s.eq(got, tuple{false, "duplicate", true}, "replay: 重投")
	s.eq(item(item(again, "run"), "run_id"), item(item(first, "run"), "run_id"), "replay: 同一个 run")
	other := s.post(helloYAML, "delivery", delivery, "path", ".github/workflows/other.yml")
	s.eq(tuple{item(other, "created"), item(other, "replay")}, tuple{true, false}, "replay: 换 workflow 路径是另一条")
	run := s.wait(item(item(first, "run"), "run_id"), nil, false)
	s.remember(run)
	otherRun := s.wait(item(item(other, "run"), "run_id"), nil, false)
	s.eq(tuple{rc(run), rc(otherRun)}, tuple{"success", "success"}, "replay: 两条都跑完")
}

func scenarioNotTriggered(s *controlSmoke) {
	dev := s.post(mainOnlyYAML, "ref", "refs/heads/dev")
	s.eq(tuple{item(dev, "created"), item(dev, "run")}, tuple{false, nil}, "not_triggered: 分支过滤")
	wrong := s.post(prYAML)
	s.eq(tuple{item(wrong, "created"), item(wrong, "run")}, tuple{false, nil}, "not_triggered: 事件名不匹配")
	s.report.Set("reasons", []any{item(dev, "reason"), item(wrong, "reason")})
}

func scenarioStartupFailure(s *controlSmoke) {
	d := s.post(startupFailYAML)
	run := item(d, "run")
	s.remember(run)
	s.eq(tuple{item(d, "created"), item(d, "reason")}, tuple{true, "startup_failure"}, "startup_failure: 建了 run")
	got := tuple{item(run, "status"), rc(run), item(run, "jobs")}
	s.eq(got, tuple{"completed", "startup_failure", []any{}}, "startup_failure: 收尾")
	s.has(item(run, "error"), "jobs.build.steps[1].working-directory", "startup_failure: 报错位置")
}

func scenarioShellWorkdir(s *controlSmoke) {
	run := s.wait(submit(s, shellWorkdirYAML), nil, false)
	s.remember(run)
	strict, loose := findJob(run, "strict"), findJob(run, "loose")
	s.eq(jc(strict), "failure", "strict: 作业")
	s.eq(conclusions(strict), strList("success", "success", "failure"), "strict: 各步结论")
	s.eq(item(tails(strict), 1), "/work/pkg\n", "strict: defaults.run.working-directory 生效")
	s.eq(item(tails(strict), 2), "hi\n", "strict: bash 带 pipefail，管道失败了但输出在")
	s.eq(tuple{jc(loose), conclusions(loose)}, tuple{"success", rep("success", 3)}, "loose: sh 不带 pipefail")
	s.eq(item(tails(loose), 1), "hi\n", "loose: 管道取最后一个命令的状态")
}

func scenarioEnvLayers(s *controlSmoke) {
	run := s.wait(submit(s, envLayersYAML), nil, false)
	s.remember(run)
	j := findJob(run, "build")
	s.eq(rc(run), "success", "env_layers: run")
	s.eq(tails(j), strList("job/w/j\n", "step\n"), "env_layers: 步骤级 > 作业级 > workflow 级")
}

func scenarioExpressions(s *controlSmoke) {
	run := s.wait(submit(s, expressionsYAML), nil, false)
	s.remember(run)
	build, downstream := findJob(run, "build"), findJob(run, "downstream")
	s.eq(tuple{rc(run), jc(build), jc(downstream)}, tuple{"failure", "failure", "success"},
		"expressions: run / 作业")
	// 矩阵作业：github.job 是作业 id（GITHUB_JOB），不是展示名；strategy 上下文按矩阵给
	s.eq(item(build, "name"), "build (linux)", "expressions: 矩阵展示名")
	// 失败之后：没写 if 的 skipped，always() 的照跑
	s.eq(listComp(stepsOf(build), func(st any) any {
		return tuple{item(st, "number"), item(st, "outcome"), item(st, "conclusion")}
	}), []any{
		tuple{1, "success", "success"}, tuple{2, "success", "success"}, tuple{3, "skipped", "skipped"},
		tuple{4, "failure", "failure"}, tuple{5, "success", "success"}, tuple{6, "skipped", "skipped"},
	}, "expressions: 步骤")
	// 写了 name 的在运行时求：runner.os 在 Linux 工位上是 Linux；没写 name 的缺省是 Run + 脚本第一行
	s.eq(tuple{item(item(stepsOf(build), 1), "name"), item(item(stepsOf(build), 3), "name"), item(item(stepsOf(build), 4), "name")},
		tuple{"report on Linux", "boom", "Run echo cleanup"}, "expressions: 步骤名")
	s.eq(item(tails(build), 1),
		"out=from-env job=build\nci=true actions=true os=Linux arch=X64\n"+
			"actor=octocat event=push\ntotal=1\n",
		"expressions: 缺省环境变量 + GITHUB_ENV + 表达式")
	// GITHUB_OUTPUT → steps.<id>.outputs → job.outputs → 下游的 needs 上下文
	// GITHUB_STEP_SUMMARY → 作业摘要
	s.eq(item(build, "outputs"), py.NewOD("ver", "9-linux-0"), "expressions: 作业 outputs")
	s.eq(get(item(build, "result"), "summary"), "## smoke summary\n", "expressions: 作业摘要")
	s.eq(tails(downstream), strList("got=9-linux-0\n"), "expressions: 下游拿到 outputs")
	s.has(jobError(build), "步骤 4（boom）以退出码 1 失败", "expressions: 作业错误")
}

func scenarioUsesCheckoutNoSource(s *controlSmoke) {
	// 冒烟用的是假仓库和假提交号：actions/checkout 这一步会真的去取源码包，取不到就在这一步失败，
	// 后面的步骤不跑。
	run := s.wait(submit(s, usesYAML), nil, false)
	s.remember(run)
	j := findJob(run, "build")
	s.eq(tuple{rc(run), jc(j), conclusions(j)}, tuple{"failure", "failure", strList("failure", "skipped")},
		"uses: 取不到源码时在 checkout 这一步失败，后面的步骤不跑")
	s.has(jobError(j), "archive_unavailable", "uses: 报错说明源码包取不到")
	s.has(jobError(j), "步骤 1", "uses: 报错指出位置")
	s.eq(taskState(s, j), tuple{"completed", 0, 1}, "uses: 任务本身是完成的")
}

func scenarioReservedEnv(s *controlSmoke) {
	run := s.wait(submit(s, reservedEnvYAML), nil, false)
	s.remember(run)
	j := findJob(run, "build")
	s.eq(tuple{rc(run), jc(j), stepsOf(j)}, tuple{"failure", "failure", []any{}}, "reserved_env: 不执行")
	s.has(jobError(j), "OHPCD_", "reserved_env: 报错说明保留前缀")
}

func scenarioParallel(s *controlSmoke) {
	run := s.wait(submit(s, parallelYAML), nil, false)
	s.remember(run)
	a, b := findJob(run, "a"), findJob(run, "b")
	s.eq(tuple{rc(run), jc(a), jc(b)}, tuple{"success", "success", "success"}, "parallel")
	s.eq(tuple{item(tails(a), 0), item(tails(b), 0)}, tuple{"a\n", "b\n"}, "parallel: 输出")
}

func scenarioDispatch(s *controlSmoke) {
	d := s.post(dispatchYAML, "name", "workflow_dispatch", "inputs", py.NewOD("x", "1"), "display_title", "smoke: dispatch")
	s.eq(tuple{item(d, "created"), item(item(d, "run"), "event_name")}, tuple{true, "workflow_dispatch"}, "dispatch: 触发")
	run := s.wait(item(item(d, "run"), "run_id"), nil, false)
	s.remember(run)
	s.eq(tuple{rc(run), item(tails(findJob(run, "build")), 0)}, tuple{"success", "dispatched\n"}, "dispatch")
}

func scenarioBigOutput(s *controlSmoke) {
	run := s.wait(submit(s, bigOutputYAML), nil, false)
	s.remember(run)
	j := findJob(run, "build")
	s.eq(tuple{rc(run), conclusions(j)}, tuple{"success", strList("success")}, "big_output: 结论保留")
	size := pyLen(string(mustDumps(get(j, "result"), py.SpacedJSON)))
	s.ok(size < 65536, "big_output: 结果文件在 64 KiB 以内", size)
	tail := pyLen(pyStr(orElse(item(tails(j), 0), "")))
	s.ok(0 < tail && tail < 56*1024, "big_output: 输出尾巴被截断", tail)
}

// ── 并发组 / 矩阵策略 ──
// 组名每次都带随机后缀：上一次冒烟没跑完留下的 run 不会挡住这一次

func scenarioConcurrencyQueue(s *controlSmoke) {
	group := "smoke-q-" + s.newHex()[:8]
	first := submit(s, groupedYAML(group, holdYAML(4, "first"), false))
	second := submit(s, groupedYAML(group, holdYAML(1, "second"), false))
	head := s.get(first)
	s.eq(item(head, "concurrency_group"), group, "concurrency: 先到的记下所属的组")
	s.ok(pyContains(tuple{"queued", "in_progress"}, item(head, "status")), "concurrency: 先到的直接开始", item(head, "status"))
	waiting := s.get(second)
	s.eq(tuple{item(waiting, "status"), item(waiting, "concurrency_group")}, tuple{"waiting", group},
		"concurrency: 后到的排队")
	query := queryValues("status", "waiting", "limit", "200")
	data := unwrap(s.c.request("GET", "/v1/runs?"+query, nil), "查排队的 run")
	ids := listComp(item(data, "items"), func(r any) any { return item(r, "run_id") })
	s.ok(pyContains(ids, second) && !pyContains(ids, first), "concurrency: 列表按 status=waiting 筛得出它", len(ids))
	// 先到的跑完之前，后到的不能开始
	begun := s.clock()
	var done any
	for {
		done = s.get(first)
		if pyEq(item(done, "status"), "completed") {
			break
		}
		if s.clock()-begun > float64(s.maxWait) {
			throwf("SystemExit", "等 run %s 结束超时（%ds）", first, s.maxWait)
		}
		s.eq(item(s.get(second), "status"), "waiting", "concurrency: 先到的没结束时后到的仍在排队")
		s.sleep(0.5)
	}
	freed := s.clock()
	s.eq(tuple{rc(done), item(tails(findJob(done, "hold")), 0)}, tuple{"success", "done-first\n"},
		"concurrency: 先到的")
	ran := s.wait(second, nil, false)
	s.report.Set("admit_sec", round1(s.clock()-freed))
	s.remember(ran)
	s.ok(pyCompare(item(s.report, "admit_sec"), 15) < 0, "concurrency: 先到的结束后后到的很快开始",
		item(s.report, "admit_sec"))
	s.eq(tuple{rc(ran), item(tails(findJob(ran, "hold")), 0)}, tuple{"success", "done-second\n"},
		"concurrency: 后到的")
}

func scenarioConcurrencyCancelInProgress(s *controlSmoke) {
	group := "smoke-c-" + s.newHex()[:8]
	old := submit(s, groupedYAML(group, holdYAML(150, "old"), true))
	awaitJob(s, old, "hold", "in_progress") // 等旧的那一个真的在工位上跑
	freshID := submit(s, groupedYAML(group, holdYAML(1, "new"), true))
	s.ok(!pyEq(item(s.get(freshID), "status"), "waiting"), "cancel-in-progress: 新来的不排队", nil)
	done := s.wait(old, nil, false)
	s.remember(done)
	s.eq(tuple{rc(done), item(findJob(done, "hold"), "conclusion")}, tuple{"cancelled", "cancelled"},
		"cancel-in-progress: 旧的")
	s.has(get(done, "error"), "cancel-in-progress", "cancel-in-progress: 说明原因")
	s.has(get(done, "error"), group, "cancel-in-progress: 说明里带着组名")
	fresh := s.wait(freshID, nil, false)
	s.eq(tuple{rc(fresh), item(tails(findJob(fresh, "hold")), 0)}, tuple{"success", "done-new\n"},
		"cancel-in-progress: 新的")
}

func scenarioMaxParallel(s *controlSmoke) {
	runID := submit(s, matrixMaxOneYAML)
	most := 0
	begun := s.clock()
	var run any
	for {
		run = s.get(runID)
		// 已派出（待领或在跑）的作业同一时刻最多 1 个，其余还没派出
		total := 0
		for _, j := range iterate(item(run, "jobs")) {
			if pyContains(tuple{"queued", "in_progress"}, item(j, "status")) {
				total++
			}
		}
		if total > most {
			most = total
		}
		if pyEq(item(run, "status"), "completed") {
			break
		}
		if s.clock()-begun > float64(s.maxWait) {
			throwf("SystemExit", "等 run %s 超时（%ds），状态 %s", runID, s.maxWait, pyStr(item(run, "status")))
		}
		s.sleep(0.4)
	}
	s.report.Set("most_dispatched", most)
	s.remember(run)
	s.ok(most <= 1, "max-parallel: 同一时刻最多派出 1 个", most)
	s.eq(rc(run), "success", "max-parallel: 结论")
	s.eq(pySorted(listComp(item(run, "jobs"), func(j any) any { return item(tails(j), 0) })),
		strList("x=a\n", "x=b\n", "x=c\n"), "max-parallel: 输出")
}

func scenarioFailFast(s *controlSmoke) {
	run := s.wait(submit(s, matrixFailFastYAML), nil, false)
	s.remember(run)
	byX := py.NewOD()
	for _, j := range iterate(item(run, "jobs")) {
		dictSet(byX, pyStr(item(item(j, "matrix"), "x")), j)
	}
	s.eq(rc(run), "failure", "fail-fast: 有一个失败，整个矩阵算失败")
	s.eq(item(item(byX, "boom"), "conclusion"), "failure", "fail-fast: 失败的那一个")
	// 还没派出的直接记 cancelled；在跑的收到取消请求后由工位收尾
	rest := []any{}
	for _, x := range []string{"slow-1", "slow-2"} {
		rest = append(rest, item(item(byX, x), "conclusion"))
	}
	s.eq(pySorted(rest), strList("cancelled", "cancelled"), "fail-fast: 其余两个被取消")
}

func scenarioRerunAttemptAll(s *controlSmoke) {
	rid := submit(s, rerunFanYAML)
	first := s.wait(rid, nil, false)
	s.remember(first)
	old := py.NewOD()
	for _, j := range iterate(item(first, "jobs")) {
		dictSet(old, item(j, "key"), item(j, "job_id"))
	}
	s.eq(tuple{rc(first), item(first, "run_attempt")}, tuple{"failure", 1}, "rerun_attempt_all: 第 1 次尝试")
	s.eq(listComp(item(first, "attempts"), func(a any) any {
		return tuple{item(a, "attempt"), item(a, "status"), item(a, "conclusion")}
	}), []any{tuple{1, "completed", "failure"}}, "rerun_attempt_all: 尝试记录")
	again := rerun(s, rid, nil)
	s.eq(tuple{item(again, "run_id"), item(again, "run_number"), item(again, "run_attempt")},
		tuple{item(first, "run_id"), item(first, "run_number"), 2}, "rerun_attempt_all: 同一次运行，编号不变")
	s.eq(listComp(item(again, "jobs"), func(j any) any { return tuple{item(j, "key"), item(j, "attempt")} }),
		[]any{tuple{"build", 2}, tuple{"test", 2}, tuple{"lint", 2}}, "rerun_attempt_all: 全部作业重跑")
	allNew := true
	for _, j := range iterate(item(again, "jobs")) {
		if pyEq(item(j, "job_id"), item(old, dictKey(item(j, "key")))) {
			allNew = false
			break
		}
	}
	s.ok(allNew, "rerun_attempt_all: 重跑的作业都是新的一行", nil)
	s.eq(item(item(again, "event"), "actor"), item(item(first, "event"), "actor"), "rerun_attempt_all: 触发人不变")
	s.ok(pyContains(item(again, "event"), "triggering_actor"), "rerun_attempt_all: 记下发起重新运行的人", nil)
	second := s.wait(rid, nil, false)
	s.eq(tuple{rc(second), item(second, "run_attempt")}, tuple{"failure", 2}, "rerun_attempt_all: 第 2 次尝试")
	s.eq(listComp(item(second, "attempts"), func(a any) any { return tuple{item(a, "attempt"), item(a, "conclusion")} }),
		[]any{tuple{1, "failure"}, tuple{2, "failure"}}, "rerun_attempt_all: 两次尝试的记录")
	before := unwrap(s.c.request("GET", fmt.Sprintf("/v1/runs/%s?attempt=1", rid), nil), "查历史尝试")
	s.eq(tuple{item(before, "run_attempt"), rc(before), jc(findJob(before, "lint"))},
		tuple{1, "failure", "success"}, "rerun_attempt_all: 历史尝试是当时的样子")
	s.eq(s.c.request("GET", fmt.Sprintf("/v1/runs/%s?attempt=3", rid), nil).status, 404,
		"rerun_attempt_all: 没有的尝试 → 404")
}

func scenarioRerunAttemptFailed(s *controlSmoke) {
	// 没结束的 run 不能重新运行
	busy := submit(s, sleepYAML)
	resp := s.c.request("POST", fmt.Sprintf("/v1/runs/%s/attempts", busy), nil)
	s.eq(tuple{resp.status, item(item(jsonBody(resp), "error"), "code")}, tuple{409, "run_not_completed"},
		"rerun_attempt_failed: 没结束不能重新运行")
	s.cancel(busy)

	rid := submit(s, rerunFanYAML)
	first := s.wait(rid, nil, false)
	lint := findJob(first, "lint")
	again := rerun(s, rid, py.NewOD("scope", "failed"))
	state := py.NewOD()
	for _, j := range iterate(item(again, "jobs")) {
		dictSet(state, item(j, "key"), tuple{item(j, "attempt"), item(j, "status")})
	}
	s.eq(state, py.NewOD("build", tuple{2, "queued"}, "test", tuple{2, "waiting"}, "lint", tuple{1, "completed"}),
		"rerun_attempt_failed: 失败的作业与它的下游重跑，无关的作业沿用上一次")
	s.eq(findJob(again, "lint"), lint, "rerun_attempt_failed: 没重跑的作业原样")
	second := s.wait(rid, nil, false)
	s.remember(second)
	s.eq(tuple{rc(second), item(second, "run_attempt")}, tuple{"failure", 2}, "rerun_attempt_failed: 第 2 次尝试")
	kept := findJob(second, "lint")
	s.eq(tuple{item(kept, "attempt"), item(kept, "task_id"), jc(kept)},
		tuple{1, item(lint, "task_id"), "success"}, "rerun_attempt_failed: lint 没有再跑")
	s.eq(listComp(strList("build", "test"), func(k any) any { return jc(findJob(second, dictKey(k))) }),
		strList("failure", "skipped"), "rerun_attempt_failed: 重跑的结果")

	// 只重跑一个作业：它与依赖它的作业重跑
	third := rerun(s, rid, py.NewOD("scope", "job", "job_id", item(findJob(second, "build"), "job_id")))
	attempts := py.NewOD()
	for _, j := range iterate(item(third, "jobs")) {
		dictSet(attempts, item(j, "key"), item(j, "attempt"))
	}
	s.eq(attempts, py.NewOD("build", 3, "test", 3, "lint", 1),
		"rerun_attempt_failed: 指定的作业与它的下游重跑")
	s.eq(item(s.wait(rid, nil, false), "run_attempt"), 3, "rerun_attempt_failed: 第 3 次尝试")

	clean := s.wait(submit(s, needsOKYAML), nil, false)
	attemptsPath := fmt.Sprintf("/v1/runs/%s/attempts", pyStr(item(clean, "run_id")))
	resp = s.c.request("POST", attemptsPath, mustDumps(py.NewOD("scope", "failed"), py.CompactJSON))
	s.eq(tuple{resp.status, item(item(jsonBody(resp), "error"), "code")}, tuple{409, "no_failed_jobs"},
		"rerun_attempt_failed: 没有失败的作业 → 409")
	hex := s.newHex()
	ghost := hex[:8] + "-" + hex[8:12] + "-" + hex[12:16] + "-" + hex[16:20] + "-" + hex[20:]
	body := py.NewOD("scope", "job", "job_id", ghost)
	s.eq(s.c.request("POST", attemptsPath, mustDumps(body, py.CompactJSON)).status, 404,
		"rerun_attempt_failed: 不在这个 run 里的作业 → 404")
}

func scenarioWorkflowDisabled(s *controlSmoke) {
	// 停用一个工作流（Actions 的 Disable workflow）：事件不再为它建 run；已结束的 run 不能
	// 重新运行、重新触发；启用后一切照常。
	listing := unwrap(s.c.request("GET", "/v1/repo-access?"+queryValues("q", "ohpcd/smoke"), nil), "列仓库")
	var repo any
	n := 0
	for _, r := range iterate(item(listing, "items")) {
		if pyEq(item(r, "full_name"), "ohpcd/smoke") {
			n++
			repo = r
		}
	}
	if n == 0 {
		throw("ValueError", "not enough values to unpack (expected 1, got 0)")
	}
	if n > 1 {
		throw("ValueError", "too many values to unpack (expected 1)")
	}
	stateURL := fmt.Sprintf("/v1/repo-access/%s/workflows/state", pyStr(item(repo, "repo_id")))

	put := func(state string) any {
		body := py.NewOD("workflow_path", disabledPath, "state", state)
		return unwrap(s.c.request("PUT", stateURL, mustDumps(body, py.CompactJSON)), "改工作流状态")
	}

	done := s.wait(submit(s, helloYAML, "path", disabledPath), nil, false)
	var on any
	func() {
		defer func() { on = put("active") }()
		off := put("disabled_manually")
		s.eq(tuple{item(off, "state"), item(off, "workflow_path")}, tuple{"disabled_manually", disabledPath},
			"workflow_disabled: 停用")
		s.ok(truthy(item(off, "updated_by")) && truthy(item(off, "updated_at")),
			"workflow_disabled: 记下谁、何时停用", off)
		s.eq(put("disabled_manually"), off, "workflow_disabled: 幂等")
		// 事件不再为它建 run
		d := s.post(helloYAML, "path", disabledPath)
		s.eq(tuple{item(d, "created"), item(d, "reason"), item(d, "run")},
			tuple{false, "workflow_disabled", nil}, "workflow_disabled: 事件不建 run")
		// 已经建出来的 run 还在，详情照实报告工作流已停用；重新运行、重新触发被拦
		kept := s.get(item(done, "run_id"))
		s.eq(tuple{item(kept, "status"), rc(kept), item(kept, "workflow_state")},
			tuple{"completed", "success", "disabled_manually"}, "workflow_disabled: 已有的 run 不受影响")
		for _, suffix := range []string{"attempts", "rerun"} {
			resp := s.c.request("POST", fmt.Sprintf("/v1/runs/%s/%s", pyStr(item(done, "run_id")), suffix), nil)
			s.eq(tuple{resp.status, item(item(jsonBody(resp), "error"), "code")}, tuple{409, "workflow_disabled"},
				fmt.Sprintf("workflow_disabled: 停用时不能 %s", suffix))
		}
	}()
	s.eq(tuple{item(on, "state"), item(on, "updated_by"), item(on, "updated_at")}, tuple{"active", nil, nil},
		"workflow_disabled: 启用")
	d := s.post(helloYAML, "path", disabledPath)
	s.eq(tuple{item(d, "created"), item(d, "reason")}, tuple{true, nil}, "workflow_disabled: 启用后事件照常建 run")
	s.eq(s.c.request("POST", fmt.Sprintf("/v1/runs/%s/attempts", pyStr(item(done, "run_id"))), nil).status, 200,
		"workflow_disabled: 启用后可以重新运行")
	again := s.wait(item(done, "run_id"), nil, false)
	s.remember(again)
	s.eq(tuple{rc(again), item(again, "run_attempt"), item(again, "workflow_state")},
		tuple{"success", 2, "active"}, "workflow_disabled: 重新运行跑完")
}

// ── 作业级 uses、作业环境、作业容器 / 服务容器 ──

func scenarioJobUses(s *controlSmoke) {
	// 作业级 uses：被调用的工作流展开成普通作业（键 = 调用方作业/被调用作业），按顺序跑，
	// 输出回到调用方。前提：接入层本地仓库 r3smoke/demo 里有 smoke-called.yml。
	run := s.wait(submit(s, jobUsesYAML, "repo", usesRepo()), nil, false)
	s.remember(run)
	s.eq(rc(run), "success", "job_uses: run")
	s.eq(listComp(item(run, "jobs"), func(j any) any { return item(j, "key") }),
		strList("deploy/build", "deploy/test", "notify"), "job_uses: 展开出来的作业挂在调用方名下")
	names := py.NewOD()
	for _, j := range iterate(item(run, "jobs")) {
		dictSet(names, item(j, "key"), item(j, "name"))
	}
	s.eq(tuple{item(names, "deploy/build"), item(names, "deploy/test")},
		tuple{"deploy / build", "deploy / test"}, "job_uses: 展示名")
	build, test, notify := findJob(run, "deploy/build"), findJob(run, "deploy/test"), findJob(run, "notify")
	s.eq(tuple{jc(build), jc(test), jc(notify)}, tuple{"success", "success", "success"}, "job_uses: 各作业结论")
	// with 的值传进了被调用的工作流；GITHUB_JOB 是它在被调用的工作流里的作业 id
	s.eq(item(tails(build), 0), "target=smoke job=build\n", "job_uses: 输入与 GITHUB_JOB")
	s.eq(item(tails(notify), 0), "got=1.2.3\n", "job_uses: 被调用的工作流的输出回到调用方")
	ordered := pyCompare(item(build, "completed_at"), item(test, "started_at")) <= 0 &&
		pyCompare(item(test, "completed_at"), item(notify, "started_at")) <= 0
	s.ok(ordered, "job_uses: 先被调用的工作流的 build、再它的 test、最后调用方的下游",
		tuple{item(build, "completed_at"), item(test, "started_at"), item(notify, "started_at")})
}

func scenarioJobEnvironment(s *controlSmoke) {
	// 作业环境：工作流引用了一个还没定义的环境，自动建一个；没有保护规则，作业直接派任务。
	run := s.wait(submit(s, environmentYAML), nil, false)
	s.remember(run)
	deploy := findJob(run, "deploy")
	s.eq(tuple{rc(run), jc(deploy)}, tuple{"success", "success"}, "job_environment: run / 作业")
	state := orElse(get(deploy, "deployment"), py.NewOD())
	s.eq(tuple{get(state, "state"), get(state, "environment")}, tuple{"passed", "smoke-env"},
		"job_environment: 规则已过、记下环境名")
	s.ok(truthy(get(state, "env_id")), "job_environment: 记下环境的编号", state)
	s.eq(item(tails(deploy), 0), "deployed\n", "job_environment: 步骤照常执行")
}

func scenarioJobContainerUnsupported(s *controlSmoke) {
	// 作业容器与服务容器的写法：工位上没有 Docker（或这一片 Runner 还不能在容器里执行作业）时，
	// 作业在建任务之后的那一步失败，错误写明是哪一种情形，步骤一条都不跑。工位装了容器运行时之后
	// 这一条的预期会变。
	run := s.wait(submit(s, containerYAML), nil, false)
	s.remember(run)
	boxed := findJob(run, "boxed")
	s.eq(tuple{rc(run), jc(boxed)}, tuple{"failure", "failure"}, "job_container_unsupported: 结论")
	err := jobError(boxed)
	s.ok(strings.HasPrefix(err, "unsupported: "), "job_container_unsupported: 错误以 unsupported: 开头",
		py.Trunc(err, 120))
	s.ok(strings.Contains(err, "job.container") && strings.Contains(err, "job.services"),
		"job_container_unsupported: 错误写明容器与服务容器两项", py.Trunc(err, 120))
	none := true
	for _, t := range tails(boxed) {
		if pyContains(orElse(t, ""), "never-in-a-container") {
			none = false
			break
		}
	}
	s.ok(none, "job_container_unsupported: 步骤没有执行", tails(boxed))
	s.eq(tuple(taskState(s, boxed)[:2]), tuple{"completed", 0}, "job_container_unsupported: 任务完成、不重试")
}
