package livesmoke

// smoke control：对着已经部署好的控制面把 run 的各类场景
// 各送一遍，每个场景做内容级断言。场景本身在 control_scenarios.go。

import (
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

// controlSmoke 对应 smoke_runs.Smoke：一个带服务令牌的客户端 + 本场景的失败原因与摘要。
type controlSmoke struct {
	c       *Client
	maxWait int
	bad     []string
	report  *py.OD
	clock   func() float64
	sleep   func(float64)
	newHex  func() string
}

// ── 断言 ──

func (s *controlSmoke) eq(actual, expected any, what string) {
	if !pyEq(actual, expected) {
		s.bad = append(s.bad, fmt.Sprintf("%s：期望 %s，实得 %s", what, repr(expected), repr(actual)))
	}
}

func (s *controlSmoke) ok(cond bool, what string, actual any) {
	if !cond {
		s.bad = append(s.bad, fmt.Sprintf("%s（实得 %s）", what, repr(actual)))
	}
}

func (s *controlSmoke) has(actual any, part, what string) {
	if !truthy(actual) || !pyContains(actual, part) {
		s.bad = append(s.bad, fmt.Sprintf("%s：期望包含 %s，实得 %s", what, repr(part), repr(actual)))
	}
}

// ── 请求 ──

// post 送一个事件 + workflow 进控制面（POST /v1/runs）。kw 的名字：
// event / path / delivery / repo 之外的都是加在事件上的额外字段。
func (s *controlSmoke) post(yamlText string, kw ...any) *py.OD {
	event, path, repo := "push", workflowPath, (*py.OD)(nil)
	var delivery any
	over := py.NewOD()
	for i := 0; i+1 < len(kw); i += 2 {
		key := kw[i].(string)
		switch key {
		case "event":
			event = kw[i+1].(string)
		case "path":
			path = kw[i+1].(string)
		case "delivery":
			delivery = kw[i+1]
		case "repo":
			repo = kw[i+1].(*py.OD)
		default:
			over.Set(key, kw[i+1])
		}
	}
	if !truthy(delivery) {
		delivery = "smoke-" + s.newHex()[:10]
	}
	ev, err := MakeEvent(event, pyStr(delivery))
	if err != nil {
		panic(err)
	}
	for _, k := range over.Keys {
		ev.Set(k, over.Vals[k])
	}
	if repo == nil {
		repo = smokeRepo()
	}
	body := py.NewOD("repo", repo, "event", ev, "workflow", py.NewOD("path", path, "content", yamlText))
	resp := s.c.request("POST", "/v1/runs", mustDumps(body, py.CompactJSON))
	data := unwrap(resp, "建 run")
	out := py.NewOD("code", resp.status, "replay", resp.header.Get(replayHeader) == "1")
	switch d := data.(type) {
	case *py.OD:
		for _, k := range d.Keys {
			out.Set(k, d.Vals[k])
		}
	default:
		throwf("TypeError", "'%s' object is not a mapping", typeName(data))
	}
	return out
}

func (s *controlSmoke) get(runID any) any {
	return unwrap(s.c.request("GET", fmt.Sprintf("/v1/runs/%s", pyStr(runID)), nil), "查 run")
}

// wait 等到 run 收尾；cancelAfter 不为 nil 时过了这么多秒先取消它，approve 为真时停在放行处自动放行。
func (s *controlSmoke) wait(runID any, cancelAfter *float64, approve bool) any {
	started := s.clock()
	cancelled, approved := false, false
	for {
		elapsed := s.clock() - started
		if cancelAfter != nil && !cancelled && elapsed >= *cancelAfter {
			s.cancel(runID)
			cancelled = true
		}
		run := s.get(runID)
		if pyEq(item(run, "status"), "action_required") && approve && !approved {
			unwrap(s.c.request("POST", fmt.Sprintf("/v1/runs/%s/approve", pyStr(runID)), nil), "放行")
			approved = true
		} else if pyEq(item(run, "status"), "completed") {
			s.report.Set("wait_sec", round1(s.clock()-started))
			return run
		}
		if elapsed >= float64(s.maxWait) {
			throwf("SystemExit", "等 run %s 超时（%ds），状态 %s", pyStr(runID), s.maxWait, pyStr(item(run, "status")))
		}
		s.sleep(0.5)
	}
}

func (s *controlSmoke) cancel(runID any) any {
	raw := mustDumps(py.NewOD("reason", "smoke"), py.CompactJSON)
	return unwrap(s.c.request("POST", fmt.Sprintf("/v1/runs/%s/cancel", pyStr(runID)), raw), "取消")
}

func (s *controlSmoke) task(taskID any) any {
	if !truthy(taskID) {
		return py.NewOD()
	}
	return unwrap(s.c.request("GET", fmt.Sprintf("/v1/tasks/%s", pyStr(taskID)), nil), "查任务")
}

func (s *controlSmoke) remember(run any) {
	summary, err := Summarize(run)
	if err != nil {
		panic(err)
	}
	s.report.Set("summary", summary)
}

// ControlOptions 是 `smoke control` 解析好的参数。
type ControlOptions struct {
	BaseURL string
	Only    string
	Wait    int
	Verbose bool
}

// RunControl 跑冒烟并返回退出码：0 全过；1 有场景失败或服务令牌取不到。
func RunControl(opts ControlOptions, stdout, stderr io.Writer) int {
	return runControl(opts, stdout, stderr, realRuntime())
}

func runControl(opts ControlOptions, stdout, stderr io.Writer, rt *runtime) int {
	_, token, err := ServiceToken(rt.getenv)
	if err != nil {
		fmt.Fprintln(stderr, exitText(err))
		return 1
	}
	s := &controlSmoke{
		c:       NewClient(opts.BaseURL, token, rt.newHTTP()),
		maxWait: opts.Wait,
		clock:   rt.clock,
		sleep:   rt.sleep,
		newHex:  rt.newHex,
	}
	names := []string{}
	for _, n := range strings.Split(opts.Only, ",") {
		if n = py.Strip(n); n != "" {
			names = append(names, n)
		}
	}
	if len(names) == 0 {
		names = scenarioNames()
	}
	unknown := []string{}
	for _, n := range names {
		if _, known := scenarioByName[n]; !known {
			unknown = append(unknown, n)
		}
	}
	if len(unknown) > 0 {
		fmt.Fprintf(stderr, "没有这些场景：%s（有：%s）\n", strings.Join(unknown, ", "), strings.Join(scenarioNames(), ", "))
		return 1
	}
	failed := 0
	started := rt.clock()
	for _, name := range names {
		s.bad, s.report = nil, py.NewOD()
		t0 := rt.clock()
		if runErr := guarded(func() { scenarioByName[name](s) }); runErr != nil {
			s.bad = append(s.bad, failureLine(runErr))
		}
		sec := round1(rt.clock() - t0)
		summary := orElse(get(s.report, "summary"), py.NewOD())
		line := fmt.Sprintf("%s %ss run=#%s %s", name, pyStr(sec), pyStr(get(summary, "run_number")), pyStr(get(summary, "conclusion")))
		if len(s.bad) > 0 {
			failed++
			fmt.Fprintf(stdout, "FAIL %s wait=%s\n", line, pyStr(get(s.report, "wait_sec")))
			for _, b := range s.bad {
				fmt.Fprintf(stdout, "     - %s\n", b)
			}
			fmt.Fprintln(stdout, reportJSON(s.report))
		} else {
			if _, waited := s.report.Get("wait_sec"); waited {
				line += fmt.Sprintf(" wait=%s", pyStr(s.report.Vals["wait_sec"]))
			}
			fmt.Fprintf(stdout, "PASS %s\n", line)
			if opts.Verbose {
				fmt.Fprintln(stdout, reportJSON(s.report))
			}
		}
	}
	fmt.Fprintf(stdout, "\n%d/%d 通过，%ss\n", len(names)-failed, len(names), pyStr(round1(rt.clock()-started)))
	if failed > 0 {
		return 1
	}
	return 0
}

// failureLine 是一个场景没跑完时记下的那条原因：请求出错 / 等超时算「请求出错」，别的算「脚本异常」。
func failureLine(err error) string {
	var exc *pyExc
	if !errors.As(err, &exc) {
		return fmt.Sprintf("脚本异常：%s", err)
	}
	if exc.kind == "SystemExit" || exc.kind == "HTTPError" {
		return "请求出错：" + exc.msg
	}
	return fmt.Sprintf("脚本异常：%s: %s", exc.kind, exc.msg)
}

// exitText 是 SystemExit 的那句话；别的错误给出「类名: 内容」。
func exitText(err error) string {
	var exc *pyExc
	if errors.As(err, &exc) {
		if exc.kind == "SystemExit" {
			return exc.msg
		}
		return exc.Error()
	}
	return err.Error()
}

// reportJSON 是 json.dumps(report, ensure_ascii=False, indent=1)。
func reportJSON(report *py.OD) string {
	text, err := dumpsIndent(report, 1)
	if err != nil {
		// report 里只有 JSON 解出来的值和脚本自己算的数，走不到这里
		return ""
	}
	return text
}
