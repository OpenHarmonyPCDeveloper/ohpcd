package entry

// 二进制自己的契约：子命令分发、退出码、输出里不回显任何值。
//
// 这一组测试对照的是 main.go 文件头写的契约：
// 0 正常；2 用法错；4 配置错（启动即校验，不回显任何值）；1 运行错。

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-ci"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/version"
)

const (
	testToken  = "unit-test-control-token-0123456789abcdef0123456789abcdef"
	testSecret = "unit-test-webhook-secret-0123456789"
)

// setGoodEnv：一组合法的 OHPCD_WEBHOOK_*，小库与本地仓库都落在 root 下。
// 控制面地址是「不在本机的明文 http」（不会真的去连）：Go 版要求 https，除非明确放行，这里带上开关；
// 不放行时的报错与放行后的启动告警在 TestIngressPlainHTTPToARemoteControlPlane 里测。
func setGoodEnv(t *testing.T, root string) {
	t.Helper()
	t.Setenv("OHPCD_WEBHOOK_ENV", "test")
	t.Setenv("OHPCD_WEBHOOK_DB_PATH", filepath.Join(root, "engine.db"))
	t.Setenv("OHPCD_WEBHOOK_CONTROL_BASE_URL", "http://control.invalid")
	t.Setenv("OHPCD_WEBHOOK_ALLOW_INSECURE_HTTP", "1")
	t.Setenv("OHPCD_WEBHOOK_CONTROL_TOKEN", testToken)
	t.Setenv("OHPCD_WEBHOOK_WEBHOOK_SECRET", testSecret)
	t.Setenv("OHPCD_WEBHOOK_FORGE_MODE", "local")
	t.Setenv("OHPCD_WEBHOOK_LOCAL_ROOT", filepath.Join(root, "forge"))
	t.Setenv("OHPCD_WEBHOOK_LOOPS_ENABLED", "false")
}

// freePort：拿一个当前没人听的端口（听过再放掉）。
func freePort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("找一个空端口: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	ln.Close()
	return port
}

func TestRunDispatchesSubcommands(t *testing.T) {
	clearControlEnv(t) // control 没配置就是退出码 4，与进程里原有的 OHPCD_CONTROL_* 无关
	versionLine := fmt.Sprintf("ohpcd-scheduler %s (commit %s, built %s)\n",
		version.Version, orDash(version.Commit), orDash(version.Date))
	for _, c := range []struct {
		name           string
		args           []string
		code           int
		stdout, stderr string // 要包含的片段
	}{
		{"无参数", nil, 2, "", "用法："},
		{"不认识的子命令", []string{"nope"}, 2, "", `不认识的子命令 "nope"`},
		{"help", []string{"help"}, 0, "ohpcd-scheduler ingress [--check]", ""},
		{"-h", []string{"-h"}, 0, "ohpcd-scheduler ingress [--check]", ""},
		{"--help", []string{"--help"}, 0, "ohpcd-scheduler ingress [--check]", ""},
		{"version", []string{"version"}, 0, versionLine, ""},
		{"control 缺配置", []string{"control"}, 4, "", "  - db_url: Field required"},
		{"ingress 多余参数", []string{"ingress", "extra"}, 2, "", `多出来的参数 "extra"`},
		{"ingress 不认识的开关", []string{"ingress", "--nope"}, 2, "", "flag provided but not defined"},
		{"smoke 不认识的命令", []string{"smoke", "nope"}, 2, "", `不认识的冒烟命令 "nope"`},
	} {
		t.Run(c.name, func(t *testing.T) {
			var stdout, stderr bytes.Buffer
			code := run(c.args, &stdout, &stderr)
			if code != c.code {
				t.Errorf("退出码 %d（要 %d）；stdout=%q stderr=%q", code, c.code, stdout.String(), stderr.String())
			}
			if !strings.Contains(stdout.String(), c.stdout) {
				t.Errorf("stdout 里没有 %q；stdout=%q", c.stdout, stdout.String())
			}
			if !strings.Contains(stderr.String(), c.stderr) {
				t.Errorf("stderr 里没有 %q；stderr=%q", c.stderr, stderr.String())
			}
			// 用法 / 版本各走一边，另一边不该有东西
			if c.stdout != "" && stderr.Len() != 0 {
				t.Errorf("stderr 不该有输出：%q", stderr.String())
			}
			if c.stderr != "" && stdout.Len() != 0 {
				t.Errorf("stdout 不该有输出：%q", stdout.String())
			}
		})
	}
	// version 的输出就那一行
	var stdout, stderr bytes.Buffer
	if code := run([]string{"version"}, &stdout, &stderr); code != 0 || stdout.String() != versionLine || stderr.Len() != 0 {
		t.Errorf("version：退出码 %d，stdout=%q，stderr=%q", code, stdout.String(), stderr.String())
	}
}

// --check：校验通过打一行摘要退 0，小库确实建出来了（目录不存在就建，与 Python 版 mkdir(parents=True) 一样），
// 输出里没有任何一个值；--check 不监听。
func TestIngressCheckReportsConfigWithoutValues(t *testing.T) {
	root := t.TempDir()
	setGoodEnv(t, root)
	// 控制面在本机：这是正常路径，不该有任何启动告警（不在本机的明文 http 见 TestIngressPlainHTTPToARemoteControlPlane）
	t.Setenv("OHPCD_WEBHOOK_CONTROL_BASE_URL", "http://127.0.0.1:8091")
	t.Setenv("OHPCD_WEBHOOK_ALLOW_INSECURE_HTTP", "")
	port := freePort(t)
	t.Setenv("OHPCD_WEBHOOK_PORT", fmt.Sprint(port))
	db := filepath.Join(root, "ledger", "engine.db") // 目录还不存在
	t.Setenv("OHPCD_WEBHOOK_DB_PATH", db)

	var stdout, stderr bytes.Buffer
	code := run([]string{"ingress", "--check"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("退出码 %d（要 0）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	want := fmt.Sprintf("配置可用：env=test forge=local listen=127.0.0.1:%d db=%s loops=false scheduler=true（值不回显）\n", port, db)
	if stdout.String() != want {
		t.Errorf("stdout = %q；要 %q", stdout.String(), want)
	}
	if stderr.Len() != 0 {
		t.Errorf("stderr 不该有输出：%q", stderr.String())
	}
	for _, secret := range []string{testToken, testSecret} {
		if strings.Contains(stdout.String()+stderr.String(), secret) {
			t.Error("输出里回显了值")
		}
	}
	if _, err := os.Stat(db); err != nil {
		t.Errorf("--check 跑完小库应该已经建出来: %v", err)
	}
	if c, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 200*time.Millisecond); err == nil {
		c.Close()
		t.Error("--check 不该监听端口")
	}
}

// 控制面地址不在本机、用的却是明文 http：没有明确放行时是配置错（退出码 4，报错不回显地址）；
// 放行的开关只认 1；放行之后能启动，启动日志里带着一条警告，警告里也没有地址与令牌。
func TestIngressPlainHTTPToARemoteControlPlane(t *testing.T) {
	root := t.TempDir()
	setGoodEnv(t, root)
	t.Setenv("OHPCD_WEBHOOK_PORT", fmt.Sprint(freePort(t)))
	t.Setenv("OHPCD_WEBHOOK_CONTROL_BASE_URL", "http://10.0.0.5:8091")

	// 没放行，或者开关写的不是 1：配置错
	for _, raw := range []string{"", "true", "yes"} {
		t.Setenv("OHPCD_WEBHOOK_ALLOW_INSECURE_HTTP", raw)
		var stdout, stderr bytes.Buffer
		code := run([]string{"ingress", "--check"}, &stdout, &stderr)
		if code != 4 {
			t.Errorf("开关 %q：退出码 %d（要 4）；stdout=%q", raw, code, stdout.String())
		}
		if !strings.Contains(stderr.String(), "控制面不在本机，必须用 https") ||
			!strings.Contains(stderr.String(), "OHPCD_WEBHOOK_ALLOW_INSECURE_HTTP=1") {
			t.Errorf("开关 %q：报错里没说清原因与放行办法：%q", raw, stderr.String())
		}
		if strings.Contains(stderr.String(), "10.0.0.5") || strings.Contains(stderr.String(), testToken) {
			t.Errorf("开关 %q：报错里回显了地址或令牌", raw)
		}
	}

	// 明确放行：能启动；启动日志里有一条警告
	t.Setenv("OHPCD_WEBHOOK_ALLOW_INSECURE_HTTP", "1")
	var logs bytes.Buffer
	origOut := ingressLogOutput
	ingressLogOutput = &logs
	t.Cleanup(func() { ingressLogOutput = origOut })
	var stdout, stderr bytes.Buffer
	if code := run([]string{"ingress", "--check"}, &stdout, &stderr); code != 0 {
		t.Fatalf("放行之后：退出码 %d（要 0）；stdout=%q stderr=%q logs=%q", code, stdout.String(), stderr.String(), logs.String())
	}
	if !strings.Contains(logs.String(), "控制面不在本机，却用着明文 http") {
		t.Errorf("放行之后启动日志里没有明文 http 的警告：%q", logs.String())
	}
	if strings.Contains(logs.String(), "10.0.0.5") || strings.Contains(logs.String(), testToken) ||
		strings.Contains(stdout.String()+stderr.String(), testToken) {
		t.Error("输出里回显了地址或令牌")
	}
}

// 配置不对：退出码 4，每个问题一行，不回显输入值；小库打不开也是 4。
func TestIngressConfigErrorsAreListedWithoutValues(t *testing.T) {
	root := t.TempDir()
	setGoodEnv(t, root)
	port := freePort(t)
	t.Setenv("OHPCD_WEBHOOK_PORT", fmt.Sprint(port))
	t.Setenv("OHPCD_WEBHOOK_ENV", "not-an-env")
	t.Setenv("OHPCD_WEBHOOK_CONTROL_BASE_URL", "http://control.invalid/v1")
	t.Setenv("OHPCD_WEBHOOK_CONTROL_TOKEN", "short-token-value")

	var stdout, stderr bytes.Buffer
	code := run([]string{"ingress", "--check"}, &stdout, &stderr)
	if code != 4 {
		t.Fatalf("退出码 %d（要 4）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout 不该有输出：%q", stdout.String())
	}
	want := strings.Join([]string{
		"ohpcd-scheduler: 配置不对：",
		"  - env 只能是 dev / test / prod",
		"  - control_base_url 只写协议 + 主机 + 端口（/v1 由客户端拼），例如 http://127.0.0.1:8091",
		"  - control_token 太短（< 32 字节）",
	}, "\n") + "\n"
	if stderr.String() != want {
		t.Errorf("stderr = %q；要 %q", stderr.String(), want)
	}
	for _, value := range []string{"not-an-env", "short-token-value", testSecret} {
		if strings.Contains(stderr.String(), value) {
			t.Error("报错里回显了输入值")
		}
	}
	// 越界的端口也在清单里，报的是范围不是值
	stderr.Reset()
	t.Setenv("OHPCD_WEBHOOK_ENV", "test")
	t.Setenv("OHPCD_WEBHOOK_CONTROL_BASE_URL", "http://control.invalid")
	t.Setenv("OHPCD_WEBHOOK_CONTROL_TOKEN", testToken)
	t.Setenv("OHPCD_WEBHOOK_PORT", "80")
	if code := run([]string{"ingress", "--check"}, &stdout, &stderr); code != 4 ||
		stderr.String() != "ohpcd-scheduler: 配置不对：\n  - port 不能小于 1024\n" {
		t.Errorf("端口越界：退出码 %d，stderr=%q", code, stderr.String())
	}

	// 配置都对但小库打不开：小库路径被一个目录占着
	blocked := filepath.Join(root, "engine.db")
	if err := os.Mkdir(blocked, 0o700); err != nil {
		t.Fatalf("建一个同名目录: %v", err)
	}
	t.Setenv("OHPCD_WEBHOOK_PORT", fmt.Sprint(port))
	t.Setenv("OHPCD_WEBHOOK_DB_PATH", blocked)
	stdout.Reset()
	stderr.Reset()
	if code := run([]string{"ingress", "--check"}, &stdout, &stderr); code != 4 {
		t.Errorf("小库打不开：退出码 %d（要 4）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if !strings.HasPrefix(stderr.String(), "ohpcd-scheduler: ") || stdout.Len() != 0 {
		t.Errorf("小库打不开：stdout=%q stderr=%q", stdout.String(), stderr.String())
	}
	if strings.Contains(stderr.String(), testToken) || strings.Contains(stderr.String(), testSecret) {
		t.Errorf("小库打不开的报错里回显了值：%q", stderr.String())
	}
}

// 端口被占：退出码 1。
func TestIngressListenFailureExitsOne(t *testing.T) {
	root := t.TempDir()
	setGoodEnv(t, root)
	occupied, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("占一个端口: %v", err)
	}
	defer occupied.Close()
	port := occupied.Addr().(*net.TCPAddr).Port
	t.Setenv("OHPCD_WEBHOOK_PORT", fmt.Sprint(port))

	var stdout, stderr bytes.Buffer
	code := run([]string{"ingress"}, &stdout, &stderr)
	if code != 1 {
		t.Fatalf("退出码 %d（要 1）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout 不该有输出：%q", stdout.String())
	}
	if want := fmt.Sprintf("ohpcd-scheduler: 监听 127.0.0.1:%d 失败: ", port); !strings.HasPrefix(stderr.String(), want) {
		t.Errorf("stderr = %q；要以 %q 开头", stderr.String(), want)
	}
}

// 真起服务：能答 /healthz，ctx 结束后收摊退 0，端口放开。
func TestServeIngressAnswersUntilContextEnds(t *testing.T) {
	root := t.TempDir()
	setGoodEnv(t, root)
	cfg, err := ci.LoadIngressConfig(os.LookupEnv)
	if err != nil {
		t.Fatalf("配置: %v", err)
	}
	rt, err := ci.NewIngressRuntime(cfg)
	if err != nil {
		t.Fatalf("运行时: %v", err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("监听: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	var stderr bytes.Buffer
	done := make(chan int, 1)
	go func() { done <- serveIngress(ctx, rt, ln, &stderr) }()

	client := &http.Client{Timeout: 10 * time.Second}
	resp, err := client.Get("http://" + ln.Addr().String() + "/healthz")
	if err != nil {
		cancel()
		t.Fatalf("请求 /healthz: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || string(body) != `{"ok":true,"forge":"local","pending_deliveries":0}` {
		t.Errorf("/healthz：状态 %d，正文 %s", resp.StatusCode, body)
	}
	cancel()
	select {
	case code := <-done:
		if code != 0 {
			t.Errorf("退出码 %d（要 0）；stderr=%q", code, stderr.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatal("ctx 结束后 10 秒还没退出")
	}
	if want := fmt.Sprintf("ohpcd-scheduler ingress 监听 %s\n", ln.Addr()); stderr.String() != want {
		t.Errorf("stderr = %q；要 %q", stderr.String(), want)
	}
	if c, err := net.DialTimeout("tcp", ln.Addr().String(), 200*time.Millisecond); err == nil {
		c.Close()
		t.Error("退出后端口不该还在监听")
	}
}

// HTTP 服务自己出错退出（不是 ctx 结束引起的）才是 1：把监听提前关掉，Serve 立刻返回错误。
func TestServeIngressReportsServerErrors(t *testing.T) {
	root := t.TempDir()
	setGoodEnv(t, root)
	cfg, err := ci.LoadIngressConfig(os.LookupEnv)
	if err != nil {
		t.Fatalf("配置: %v", err)
	}
	rt, err := ci.NewIngressRuntime(cfg)
	if err != nil {
		t.Fatalf("运行时: %v", err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("监听: %v", err)
	}
	ln.Close()
	var stderr bytes.Buffer
	done := make(chan int, 1)
	go func() { done <- serveIngress(context.Background(), rt, ln, &stderr) }()
	select {
	case code := <-done:
		if code != 1 {
			t.Errorf("退出码 %d（要 1）；stderr=%q", code, stderr.String())
		}
		if !strings.Contains(stderr.String(), "ohpcd-scheduler: HTTP 服务退出: ") {
			t.Errorf("stderr = %q", stderr.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatal("监听关掉后 10 秒还没退出")
	}
}

// 用法文本里列出的子命令与 run 认识的一致。
func TestUsageListsEverySubcommand(t *testing.T) {
	var buf bytes.Buffer
	usage(&buf)
	text := buf.String()
	for _, word := range []string{
		"ohpcd-scheduler ingress [--check]", "ohpcd-scheduler control", "control issue-ticket --out 文件",
		"ohpcd-scheduler smoke <control | ingress | simulate | token>",
		"ohpcd-scheduler verifier [--once] [--dry-run]", "ohpcd-scheduler version",
	} {
		if !strings.Contains(text, word) {
			t.Errorf("用法里没有 %q：\n%s", word, text)
		}
	}
}

// 接入层的 HTTP 服务带 ReadHeaderTimeout 与 IdleTimeout：请求头发得慢的连接、空闲的连接
// 都不会一直占着。ReadTimeout / WriteTimeout 有意不设（会截断取源码包的应答，理由见 newIngressServer）；
// 要设的话这条测试会提醒先去看那边的说明。
func TestIngressServerTimesOutSlowAndIdleConnections(t *testing.T) {
	setGoodEnv(t, t.TempDir())
	cfg, err := ci.LoadIngressConfig(os.LookupEnv)
	if err != nil {
		t.Fatalf("配置: %v", err)
	}
	rt, err := ci.NewIngressRuntime(cfg)
	if err != nil {
		t.Fatalf("运行时: %v", err)
	}
	defer rt.Stop()
	srv := newIngressServer(rt)
	if srv.ReadHeaderTimeout != 10*time.Second {
		t.Errorf("ReadHeaderTimeout = %v（要 10 秒）", srv.ReadHeaderTimeout)
	}
	if srv.IdleTimeout != 120*time.Second {
		t.Errorf("IdleTimeout = %v（要 120 秒）", srv.IdleTimeout)
	}
	if srv.ReadTimeout != 0 || srv.WriteTimeout != 0 {
		t.Errorf("ReadTimeout = %v，WriteTimeout = %v（有意不设；要设请先看 newIngressServer 的说明）", srv.ReadTimeout, srv.WriteTimeout)
	}
	if srv.Handler == nil {
		t.Error("HTTP 服务没有挂上接入层的路由")
	}
}
