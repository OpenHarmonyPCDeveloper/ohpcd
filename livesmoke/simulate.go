package livesmoke

// smoke simulate：把一个归一化事件 + workflow 文件送进控制面，
// 等它跑完，把运行与作业的结论按 JSON 打印出来。

import (
	"fmt"
	"io"
	"strings"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

// SimulateOptions 是 `smoke simulate` 解析好的参数。
type SimulateOptions struct {
	BaseURL     string
	Event       string
	Workflow    string
	Path        string
	Repo        string
	Delivery    string
	Wait        int
	Approve     bool
	CancelAfter *float64
	Poll        float64
}

// RunSimulate 送事件、等 run 收尾，把结果按 JSON 打到 stdout。退出码：
// 0 = run 收尾且结论 success；1 = run 收尾但结论不是 success / 停在 action_required / 脚本出错；
// 2 = 等超时。
func RunSimulate(opts SimulateOptions, stdout, stderr io.Writer) int {
	return runSimulate(opts, stdout, stderr, realRuntime())
}

func runSimulate(opts SimulateOptions, stdout, stderr io.Writer, rt *runtime) (code int) {
	defer func() {
		if r := recover(); r != nil {
			if exc, ok := r.(*pyExc); ok {
				// 只打印一行原因
				fmt.Fprintln(stderr, exitText(exc))
				code = 1
				return
			}
			panic(r)
		}
	}()
	name, token, err := ServiceToken(rt.getenv)
	if err != nil {
		panic(err)
	}
	provider, fullName, found := strings.Cut(opts.Repo, "/")
	if !found {
		panic(&pyExc{kind: "SystemExit", msg: "--repo 要写成 provider/full_name"})
	}
	delivery := opts.Delivery
	if delivery == "" {
		delivery = fmt.Sprintf("sim-%d-%s", int64(rt.clock()), rt.newHex()[:8])
	}
	content := readWorkflowFile(opts.Workflow)
	event, err := MakeEvent(opts.Event, delivery)
	if err != nil {
		panic(err)
	}
	payload := py.NewOD(
		"repo", py.NewOD("provider", provider, "full_name", fullName),
		"event", event,
		"workflow", py.NewOD("path", opts.Path, "content", content),
	)
	started := rt.clock()
	out := py.NewOD("delivery_id", delivery, "event", opts.Event, "service_token", name)
	c := NewClient(opts.BaseURL, token, rt.newHTTP())
	resp := c.request("POST", "/v1/runs", mustDumps(payload, py.CompactJSON))
	data := unwrap(resp, "建 run")
	out.Set("created", item(data, "created"))
	out.Set("reason", item(data, "reason"))
	out.Set("replay", resp.header.Get(replayHeader) == "1")
	run := item(data, "run")
	if run == nil {
		fmt.Fprintln(stdout, mustIndent(out, 2))
		return 1
	}
	runID := item(run, "run_id")
	out.Set("summary", mustSummarize(run))
	var cancelledAt *float64
	approved := false
	deadline := rt.clock() + float64(opts.Wait)
	for rt.clock() < deadline {
		due := opts.CancelAfter != nil && rt.clock()-started >= *opts.CancelAfter
		if due && cancelledAt == nil {
			reason := mustDumps(py.NewOD("reason", "simulate_run"), py.CompactJSON)
			unwrap(c.request("POST", fmt.Sprintf("/v1/runs/%s/cancel", pyStr(runID)), reason), "取消")
			at := round1(rt.clock() - started)
			cancelledAt = &at
		}
		run = unwrap(c.request("GET", fmt.Sprintf("/v1/runs/%s", pyStr(runID)), nil), "查 run")
		out.Set("summary", mustSummarize(run))
		if pyEq(item(run, "status"), "action_required") {
			if opts.Approve && !approved {
				unwrap(c.request("POST", fmt.Sprintf("/v1/runs/%s/approve", pyStr(runID)), nil), "放行")
				approved = true
				out.Set("approved", true)
			} else {
				break
			}
		}
		if pyEq(item(run, "status"), "completed") {
			break
		}
		rt.sleep(opts.Poll)
	}
	out.Set("elapsed_sec", round1(rt.clock()-started))
	if cancelledAt != nil {
		out.Set("cancelled_at_sec", *cancelledAt)
	}
	fmt.Fprintln(stdout, mustIndent(out, 2))
	final := item(out, "summary")
	if !pyEq(item(final, "status"), "completed") {
		if pyEq(item(final, "status"), "action_required") {
			return 1
		}
		return 2
	}
	if pyEq(item(final, "conclusion"), "success") {
		return 0
	}
	return 1
}

// readWorkflowFile 对应 Path(workflow).read_text(encoding="utf-8")。
func readWorkflowFile(path string) string {
	text, err := readTextFile(path)
	if err != nil {
		panic(err)
	}
	return text
}

func mustSummarize(run any) *py.OD {
	summary, err := Summarize(run)
	if err != nil {
		panic(err)
	}
	return summary
}

// mustIndent 是 json.dumps(v, ensure_ascii=False, indent=n)。
func mustIndent(v any, indent int) string {
	text, err := dumpsIndent(v, indent)
	if err != nil {
		panic(err)
	}
	return text
}
