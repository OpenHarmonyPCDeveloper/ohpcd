package livesmoke

// smoke simulate 的整段回放（金样 simulate_flows.json）：对照 stdout 里的 JSON、stderr、退出码与发出的请求。

import (
	"bytes"
	"net/http"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

// workflowFromGolden 取金样第一次建 run 时送出的 workflow 文件内容（生成金样时写进临时文件的那一份）。
func workflowFromGolden(t *testing.T, flows *py.OD) string {
	t.Helper()
	first := mustOD(t, mustList(t, field(t, flows.Vals["success"], "requests"))[0])
	body := mustOD(t, decodeGoldenText(t, mustStr(t, field(t, first, "body"))))
	return mustStr(t, item(item(body, "workflow"), "content"))
}

// simulateOptionsFromArgv 按金样里的 argv 组出参数。
// argv 里的 <WF> 是工作流文件，<TMP>/nope.yml 是一个不存在的文件。
func simulateOptionsFromArgv(t *testing.T, argv []string, wfPath, missingPath string) SimulateOptions {
	t.Helper()
	opts := SimulateOptions{
		BaseURL: goldenBaseURL, Event: "push", Path: ".github/workflows/ci.yml",
		Repo: "atomgit/ohpcd/smoke", Wait: 180, Poll: 1,
	}
	setFloat := func(name, text string) *float64 {
		value, err := strconv.ParseFloat(text, 64)
		if err != nil {
			t.Fatalf("金样里的 %s %q 不是数", name, text)
		}
		return &value
	}
	for i := 0; i < len(argv); i++ {
		if i+1 >= len(argv) && argv[i] != "--approve" {
			t.Fatalf("金样里的参数 %q 后面缺值", argv[i])
		}
		switch argv[i] {
		case "--base-url":
			i++
			opts.BaseURL = argv[i]
		case "--event":
			i++
			opts.Event = argv[i]
		case "--workflow":
			i++
			switch argv[i] {
			case "<WF>":
				opts.Workflow = wfPath
			case "<TMP>/nope.yml":
				opts.Workflow = missingPath
			default:
				t.Fatalf("金样里的工作流路径 %q 不认识", argv[i])
			}
		case "--path":
			i++
			opts.Path = argv[i]
		case "--repo":
			i++
			opts.Repo = argv[i]
		case "--delivery":
			i++
			opts.Delivery = argv[i]
		case "--wait":
			i++
			wait, err := strconv.Atoi(argv[i])
			if err != nil {
				t.Fatalf("金样里的 --wait %q 不是整数", argv[i])
			}
			opts.Wait = wait
		case "--approve":
			opts.Approve = true
		case "--cancel-after":
			i++
			opts.CancelAfter = setFloat("--cancel-after", argv[i])
		case "--poll":
			i++
			opts.Poll = *setFloat("--poll", argv[i])
		default:
			t.Fatalf("金样里有不认识的参数 %q", argv[i])
		}
	}
	return opts
}

var goldenTempPath = regexp.MustCompile(`'[^']*<TMP>[^']*'`)

func replaySimulateFlow(t *testing.T, name string, flow any, wfPath, missingPath, tempDir string) {
	t.Helper()
	flowOD := mustOD(t, flow)
	wantStderr := mustStr(t, field(t, flowOD, "stderr"))
	wantExit := int(intValue(field(t, flowOD, "exit")).Int64())
	if isUsageFlow(wantExit, wantStderr) {
		// argparse 的用法文字是 Python 的；Go 版的参数错误（同样是退出码 2）在 cmd/ohpcd-scheduler 里测
		return
	}
	tokens := goldenTokens
	if strings.HasPrefix(wantStderr, serviceTokensEnv+" ") {
		tokens = ""
	}
	env := map[string]string{serviceTokensEnv: tokens, controlBaseURLEnv: goldenBaseURL}
	rs := newReplayServer(t, field(t, flowOD, "script"))
	rt, _ := newReplayRuntime(env, func() *http.Client {
		return &http.Client{
			Transport:     rs,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		}
	})
	opts := simulateOptionsFromArgv(t, argvStrings(t, field(t, flowOD, "argv")), wfPath, missingPath)
	var stdout, stderr bytes.Buffer
	code := runSimulate(opts, &stdout, &stderr, rt)

	// 报错里的临时目录名每次不同：两边都换成 <DIR> 再比
	gotErr := stderr.String()
	for _, path := range []string{filepath.Join(tempDir, "nope.yml"), wfPath} {
		gotErr = strings.ReplaceAll(gotErr, py.ReprStr(path), "<DIR>")
	}
	assertSame(t, "stdout", stdout.String(), mustStr(t, field(t, flowOD, "stdout")))
	assertSame(t, "stderr", gotErr, goldenTempPath.ReplaceAllString(wantStderr, "<DIR>"))
	if code != wantExit {
		t.Errorf("退出码 %d（金样 %d）", code, wantExit)
	}
	assertRequests(t, rs.log, field(t, flowOD, "requests"), nil)
}

func TestSimulateReplaysPythonFlows(t *testing.T) {
	flows := mustOD(t, loadGolden(t, "simulate_flows.json"))
	dir := t.TempDir()
	wfPath := writeTemp(t, dir, "ci.yml", []byte(workflowFromGolden(t, flows)))
	for _, name := range flows.Keys {
		t.Run(name, func(t *testing.T) {
			replaySimulateFlow(t, name, flows.Vals[name], wfPath, filepath.Join(dir, "nope.yml"), dir)
		})
	}
}
