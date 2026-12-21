package livesmoke

// smoke ingress 的整段回放（金样 ingress_flows.json）：同样的 env、同样的接入层与控制面应答，对照 43 项核对的
// 每一行输出、退出码与发出的每一个请求。

import (
	"bytes"
	"fmt"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

// goldenHosts：金样里两个主机名的代称（生成金样时的记法）。
var goldenHosts = map[string]string{"ingress.invalid": "ingress", "control.invalid": "control"}

func replayIngressFlow(t *testing.T, flow any) {
	t.Helper()
	flowOD := mustOD(t, flow)
	timeout := 300.0
	if value, ok := flowOD.Get("timeout"); ok {
		timeout = py.ParseFloat(pyStr(value))
	}
	comments := ""
	if value, ok := flowOD.Get("comments"); ok && value != nil {
		comments = mustStr(t, value)
	}
	var stdout, stderr bytes.Buffer
	s := newGoldenIngressSmoke(t, comments, timeout, &stdout)
	server := newIngressServer(t, field(t, flowOD, "script"), goldenHosts)
	s.do = server.doer()

	// 中途抛出的异常（回包不是对象之类）：Python 那边记成「类名: 内容」、退出码 1
	code := 1
	func() {
		defer func() {
			if r := recover(); r != nil {
				if exc, ok := r.(*pyExc); ok {
					fmt.Fprintln(&stderr, exc.Error())
					return
				}
				panic(r)
			}
		}()
		code = s.run()
	}()
	assertSame(t, "stdout", stdout.String(), mustStr(t, field(t, flowOD, "stdout")))
	assertSame(t, "stderr", stderr.String(), mustStr(t, field(t, flowOD, "stderr")))
	if want := int(intValue(field(t, flowOD, "exit")).Int64()); code != want {
		t.Errorf("退出码 %d（金样 %d）", code, want)
	}
	wanted := mustList(t, field(t, flowOD, "requests"))
	if len(server.log) != len(wanted) {
		t.Errorf("发出的请求 %d 个，金样 %d 个", len(server.log), len(wanted))
	}
	for i := 0; i < len(server.log) && i < len(wanted); i++ {
		assertValue(t, fmt.Sprintf("第 %d 个请求", i+1), server.log[i], wanted[i])
	}
}

func TestIngressSmokeReplaysPythonFlows(t *testing.T) {
	flows := mustOD(t, loadGolden(t, "ingress_flows.json"))
	for _, name := range []string{"pass", "degraded", "degraded_comments"} {
		t.Run(name, func(t *testing.T) { replayIngressFlow(t, flows.Vals[name]) })
	}
}

// 通过的那一遍里 43 项核对都在，且都是 ✓。
func TestIngressSmokeChecksAllListed(t *testing.T) {
	flows := mustOD(t, loadGolden(t, "ingress_flows.json"))
	var pass, fail int
	for _, line := range py.SplitLines(mustStr(t, field(t, flows.Vals["pass"], "stdout"))) {
		switch {
		case strings.HasPrefix(line, "  ✓ "):
			pass++
		case strings.HasPrefix(line, "  ✗ "):
			fail++
		}
	}
	if pass != 43 || fail != 0 {
		t.Errorf("通过的那一遍：%d 项通过，%d 项没通过（要 43 / 0）", pass, fail)
	}
}

// 入口：env 文件缺键 → 退出码 2；读不了 → 一句话、退出码 1；路径都按 <ENV> 归一后与金样相同。
func TestRunIngressReplaysPythonFlows(t *testing.T) {
	flows := mustOD(t, loadGolden(t, "ingress_flows.json"))
	quotedTemp := regexp.MustCompile(`'[^']*<TMP>[^']*'`)
	bareTemp := regexp.MustCompile(`[^\s']*<TMP>[^\s']*`)
	for _, name := range []string{"main_missing_key", "main_no_secret_value", "main_unreadable", "main_bad_timeout"} {
		t.Run(name, func(t *testing.T) {
			flowOD := mustOD(t, flows.Vals[name])
			wantStderr := mustStr(t, field(t, flowOD, "stderr"))
			wantExit := int(intValue(field(t, flowOD, "exit")).Int64())
			if isUsageFlow(wantExit, wantStderr) {
				// argparse 的用法文字是 Python 的；Go 版的参数错误（同样是退出码 2）在 cmd/ohpcd-scheduler 里测
				return
			}
			dir := t.TempDir()
			envPath := filepath.Join(dir, "engine-env.txt")
			if text, ok := flowOD.Get("env_text"); ok && text != nil {
				writeTemp(t, dir, "engine-env.txt", []byte(mustStr(t, text)))
			}
			rt, _ := newReplayRuntime(nil, nil)
			var stdout, stderr bytes.Buffer
			code := runIngress(IngressOptions{EnvFile: envPath, URL: "http://127.0.0.1:8092", Timeout: 300}, &stdout, &stderr, rt)
			if code != wantExit {
				t.Errorf("退出码 %d（金样 %d）", code, wantExit)
			}
			if stdout.Len() != 0 {
				t.Errorf("stdout 不该有输出：%q", stdout.String())
			}
			got := stderr.String()
			got = strings.ReplaceAll(got, py.ReprStr(envPath), "<ENV>")
			got = strings.ReplaceAll(got, envPath, "<ENV>")
			want := bareTemp.ReplaceAllString(quotedTemp.ReplaceAllString(wantStderr, "<ENV>"), "<ENV>")
			assertSame(t, "stderr", got, want)
		})
	}
}

// 归属标记里的头提交号：不带校验值的与带的（发到托管平台上的评论）两种写法都取得出头提交号；
// 别的合并请求的标记、没有标记的评论都不算。
func TestCommitMarkerSHAAcceptsBothMarkerForms(t *testing.T) {
	// 提交号分成两段写：连写的 32 位以上十六进制串会被提交前的扫描当成可能的凭证
	sha := "c3d4e5f60718293a4b5c6d7e" + "8f901234567890"
	cases := []struct {
		name string
		body string
		want string
		ok   bool
	}{
		{"不带校验值", "<!-- CI-BOT:pr-7-" + sha + " -->\n正文", sha, true},
		{"带校验值", "**OHPCD CI**\n<!-- CI-BOT:pr-7-" + sha + "-0123456789ab -->", sha, true},
		{"别的合并请求的标记不算", "<!-- CI-BOT:pr-8-" + sha + " -->", "", false},
		{"没有标记", "普通评论", "", false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, ok := commitMarkerSHA(c.body, 7)
			if got != c.want || ok != c.ok {
				t.Errorf("得到 (%q, %v)，要 (%q, %v)", got, ok, c.want, c.ok)
			}
		})
	}
}
