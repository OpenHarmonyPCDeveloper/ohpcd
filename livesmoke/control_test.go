package livesmoke

// smoke control 的整段回放（金样 control_flows.json）：同样的参数、同样的控制面应答，对照 stdout、stderr、
// 退出码与发出的每一个请求。

import (
	"bytes"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"testing"
)

// controlOptionsFromArgv 按金样里的 argv 组出参数。
// 参数本身的解析在 cmd/ohpcd-scheduler 里另测；argparse 报错的那几段不走到这里。
func controlOptionsFromArgv(t *testing.T, argv []string, env map[string]string) ControlOptions {
	t.Helper()
	opts := ControlOptions{BaseURL: env["OHPCD_CONTROL_BASE_URL"], Wait: 180}
	if opts.BaseURL == "" {
		opts.BaseURL = defaultControlBaseURL
	}
	for i := 0; i < len(argv); i++ {
		if i+1 >= len(argv) && argv[i] != "--verbose" {
			t.Fatalf("金样里的参数 %q 后面缺值", argv[i])
		}
		switch argv[i] {
		case "--base-url":
			i++
			opts.BaseURL = argv[i]
		case "--only":
			i++
			opts.Only = argv[i]
		case "--verbose":
			opts.Verbose = true
		case "--wait":
			i++
			wait, err := strconv.Atoi(argv[i])
			if err != nil {
				t.Fatalf("金样里的 --wait %q 不是整数", argv[i])
			}
			opts.Wait = wait
		default:
			t.Fatalf("金样里有不认识的参数 %q", argv[i])
		}
	}
	return opts
}

func argvStrings(t *testing.T, value any) []string {
	t.Helper()
	out := []string{}
	for _, a := range mustList(t, value) {
		out = append(out, mustStr(t, a))
	}
	return out
}

// replayControlFlow 用金样里的 script 当控制面，把一段冒烟从头跑一遍，对照 stdout、stderr、退出码与请求。
func replayControlFlow(t *testing.T, flow any, script any) {
	t.Helper()
	flowOD := mustOD(t, flow)
	wantStderr := mustStr(t, field(t, flowOD, "stderr"))
	wantExit := int(intValue(field(t, flowOD, "exit")).Int64())
	if isUsageFlow(wantExit, wantStderr) {
		// argparse 的用法文字是 Python 的；Go 版的参数错误（同样是退出码 2）在 cmd/ohpcd-scheduler 里测
		return
	}
	// 没有服务令牌的那一段（金样按空字符串的环境变量生成）
	tokens := goldenTokens
	if strings.HasPrefix(wantStderr, serviceTokensEnv+" ") {
		tokens = ""
	}
	env := map[string]string{serviceTokensEnv: tokens, controlBaseURLEnv: goldenBaseURL}
	rs := newReplayServer(t, script)
	rt, _ := newReplayRuntime(env, func() *http.Client {
		return &http.Client{
			Transport:     rs,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		}
	})
	var stdout, stderr bytes.Buffer
	opts := controlOptionsFromArgv(t, argvStrings(t, field(t, flowOD, "argv")), env)
	code := runControl(opts, &stdout, &stderr, rt)
	assertSame(t, "stdout", stdout.String(), mustStr(t, field(t, flowOD, "stdout")))
	assertSame(t, "stderr", stderr.String(), wantStderr)
	if code != wantExit {
		t.Errorf("退出码 %d（金样 %d）", code, wantExit)
	}
	assertRequests(t, rs.log, field(t, flowOD, "requests"), flowOD.Vals["requests_total"])
}

func TestControlSmokeReplaysPythonFlows(t *testing.T) {
	flows := mustOD(t, loadGolden(t, "control_flows.json"))
	t.Run("pass", func(t *testing.T) { replayControlFlow(t, flows.Vals["pass"], field(t, flows.Vals["pass"], "script")) })
	t.Run("workflow_disabled", func(t *testing.T) {
		replayControlFlow(t, flows.Vals["workflow_disabled"], field(t, flows.Vals["workflow_disabled"], "script"))
	})
	for _, group := range []string{"failures", "misc"} {
		for i, flow := range mustList(t, flows.Vals[group]) {
			t.Run(fmt.Sprintf("%s/%d", group, i+1), func(t *testing.T) {
				replayControlFlow(t, flow, field(t, flow, "script"))
			})
		}
	}
}

// 33 个场景各对着一个「什么都能答一点」的控制面跑一遍（金样 control_scenarios.json）：通过的断言与没通过的
// 断言（连同期望值、实得值的写法）都与 Python 相同。这里不对着真控制面，所以多数断言不过——要的是文字与取值路径。
func TestControlScenariosReplayPythonFlows(t *testing.T) {
	kinds := mustOD(t, loadGolden(t, "control_scenarios.json"))
	for _, kind := range kinds.Keys {
		kindOD := mustOD(t, kinds.Vals[kind])
		script := field(t, kindOD, "script")
		for _, flow := range mustList(t, field(t, kindOD, "flows")) {
			name := mustStr(t, field(t, flow, "name"))
			t.Run(kind+"/"+name, func(t *testing.T) { replayControlFlow(t, flow, script) })
		}
	}
}

// 场景名与先后顺序固定：金样里「没有这些场景」那句把全部场景名按顺序列了出来。
func TestScenarioNamesMatchPythonOrder(t *testing.T) {
	var misc any
	for _, flow := range mustList(t, field(t, loadGolden(t, "control_flows.json"), "misc")) {
		if len(argvStrings(t, field(t, flow, "argv"))) == 2 {
			misc = flow
		}
	}
	stderr := mustStr(t, field(t, misc, "stderr"))
	_, listed, found := strings.Cut(stderr, "（有：")
	if !found {
		t.Fatalf("金样里没找到场景清单")
	}
	listed = strings.TrimSuffix(listed, "）\n")
	want := strings.Split(listed, ", ")
	if len(want) != 33 {
		t.Fatalf("金样里的场景 %d 个（要 33 个）", len(want))
	}
	if got := strings.Join(scenarioNames(), ", "); got != listed {
		t.Errorf("场景名或顺序与 Python 不同：Go %d 个，金样 %d 个", len(scenarioNames()), len(want))
	}
	// 每个场景都有一段实现，断言文字都带着自己的名字
	for _, name := range want {
		fn, ok := scenarioByName[name]
		if !ok {
			t.Errorf("场景 %q 没有实现", name)
			continue
		}
		if fn == nil {
			t.Errorf("场景 %q 的实现是空的", name)
		}
	}
}
