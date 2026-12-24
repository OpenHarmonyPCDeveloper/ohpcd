package entry

// verifier 子命令的契约（验收服务与上报客户端在内核仓库的 control/verifier 另测）：退出码、配置摘要不含任何密钥、
// --dry-run 不连库、--once 的结束行与「有任务出错返回 1」、常驻循环一轮失败不退出、收到停止信号后跑完当前这一轮再退出。
// 装配入口换成桩，所以这一组不需要数据库。
//
// 这一组对照的是 verifier.go 文件头写的契约。

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/domain"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/verifier"
)

// 单测夹具值，不是真实凭证。
const (
	testVerifierToken    = "unit-test-verifier-internal-token-0123456789abcdef0123456789"
	testVerifierDBSecret = "verifier-dbpass-never-print-me"
)

// setVerifierEnv：一组带内部令牌、带口令的连接串、自定义产物目录与间隔的配置。
func setVerifierEnv(t *testing.T) {
	t.Helper()
	setControlEnv(t)
	t.Setenv("OHPCD_CONTROL_DB_URL", "postgresql+asyncpg://ohpcd_verifier:"+testVerifierDBSecret+"@"+"127.0.0.5:5432/ohpcd_control")
	t.Setenv("OHPCD_CONTROL_ARTIFACT_DIR", "/tmp/verifier-artifacts")
	t.Setenv("OHPCD_CONTROL_VERIFIER_INTERVAL_SECONDS", "2")
	t.Setenv("OHPCD_CONTROL_INTERNAL_TOKEN", testVerifierToken)
}

// stubVerifierBackend：一轮验收的桩——按次给出结果（给出的组数用完后重复最后一组），记下调用次数与关闭。
type stubVerifierBackend struct {
	stats  []verifier.Stats
	errs   []error
	calls  int
	closed bool
	// onRound：第 n 次调用（从 1 数）时先调它；测试用它在合适的时机发停止信号。
	onRound func(n int)
}

func (s *stubVerifierBackend) Round(context.Context) (verifier.Stats, error) {
	s.calls++
	if s.onRound != nil {
		s.onRound(s.calls)
	}
	j := s.calls - 1
	if j >= len(s.errs) {
		j = len(s.errs) - 1
	}
	return s.stats[j], s.errs[j]
}

func (s *stubVerifierBackend) Close() { s.closed = true }

// stubVerifier：把装配入口换成桩（err 不是 nil 就让装配报这个错），主机名固定，日志丢掉，默认日志器测试后恢复。
func stubVerifier(t *testing.T, backend verifierBackend, err error) {
	t.Helper()
	origOpen, origHost, origOut, origLogger := openVerifierBackend, verifierHostname, logOutput, slog.Default()
	openVerifierBackend = func(context.Context, *control.Settings, *verifier.Reporter) (verifierBackend, error) {
		return backend, err
	}
	verifierHostname = func() (string, error) { return "verifier-host", nil }
	logOutput = io.Discard
	t.Cleanup(func() {
		openVerifierBackend, verifierHostname, logOutput = origOpen, origHost, origOut
		slog.SetDefault(origLogger)
	})
}

// verifierSummaryLine：夹具配置下的启动摘要（不含令牌与数据库口令）。规则是这个构建里登记的全部：内核的四条
// （CI 不登记验收规则；登记了规则的功能包会接在后面）。
const verifierSummaryLine = "verifier 启动: env=test verifier_id=verifier-host ruleset=m0-1 " +
	"rules=artifact_exists,format,test,assertion db=127.0.0.5:5432/ohpcd_control " +
	"artifacts=/tmp/verifier-artifacts interval=2s control=http://127.0.0.1:8091 internal_token=已配置\n"

// --dry-run：只打印配置摘要退 0，不连库；摘要里没有令牌，也没有连接串里的口令。
func TestVerifierDryRunPrintsSummaryWithoutConnecting(t *testing.T) {
	setVerifierEnv(t)
	backend := &stubVerifierBackend{stats: []verifier.Stats{{}}, errs: []error{nil}}
	stubVerifier(t, backend, nil)
	var stdout, stderr bytes.Buffer
	code := run([]string{"verifier", "--dry-run"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("退出码 %d（要 0）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stdout.String() != verifierSummaryLine {
		t.Errorf("stdout = %q；要 %q", stdout.String(), verifierSummaryLine)
	}
	if stderr.Len() != 0 {
		t.Errorf("stderr 不该有输出：%q", stderr.String())
	}
	for _, secret := range []string{testVerifierToken, testVerifierDBSecret} {
		if strings.Contains(stdout.String()+stderr.String(), secret) {
			t.Error("启动摘要里回显了令牌或数据库口令")
		}
	}
	if backend.calls != 0 || backend.closed {
		t.Error("--dry-run 不该连库")
	}
	// --once 与 --dry-run 一起给：只打印摘要（先判 --dry-run）
	if code := run([]string{"verifier", "--once", "--dry-run"}, &stdout, &stderr); code != 0 || backend.calls != 0 {
		t.Errorf("--once --dry-run：退出码 %d，连库次数 %d", code, backend.calls)
	}
}

// 摘要带出了密钥配置项的值（这里让连接串里的口令恰好是摘要里会写的主机名）：验收器不启动——退出码 4，摘要不打印，
// 报错写明是哪一段、哪个配置项，不带值，不连库。
func TestVerifierRefusesToStartWhenTheSummaryShowsASecret(t *testing.T) {
	setVerifierEnv(t)
	t.Setenv("OHPCD_CONTROL_DB_URL", "postgresql+asyncpg://ohpcd_verifier:verifier-host@"+"127.0.0.5:5432/ohpcd_control")
	backend := &stubVerifierBackend{stats: []verifier.Stats{{}}, errs: []error{nil}}
	stubVerifier(t, backend, nil)
	var stdout, stderr bytes.Buffer
	code := run([]string{"verifier", "--dry-run"}, &stdout, &stderr)
	if code != 4 {
		t.Fatalf("退出码 %d（要 4）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stdout.Len() != 0 {
		t.Errorf("摘要带出了密钥时不该打印：%q", stdout.String())
	}
	if !strings.Contains(stderr.String(), "验收器的启动摘要") || !strings.Contains(stderr.String(), "OHPCD_CONTROL_DB_URL") {
		t.Errorf("stderr = %q；要写明是验收器的启动摘要、OHPCD_CONTROL_DB_URL", stderr.String())
	}
	if strings.Contains(stderr.String(), "verifier-host@") || strings.Contains(stderr.String(), testVerifierDBSecret) {
		t.Error("报错里带出了连接串或口令")
	}
	if backend.calls != 0 || backend.closed {
		t.Error("没通过核对时不该连库")
	}
}

// 没有内部令牌：摘要照样打印（标「未配置」），但验收器不让启动——退出码 4，不连库。
func TestVerifierMissingTokenRefusesToStart(t *testing.T) {
	setVerifierEnv(t)
	os.Unsetenv("OHPCD_CONTROL_INTERNAL_TOKEN")
	backend := &stubVerifierBackend{stats: []verifier.Stats{{}}, errs: []error{nil}}
	stubVerifier(t, backend, nil)
	var stdout, stderr bytes.Buffer
	code := run([]string{"verifier", "--once"}, &stdout, &stderr)
	if code != 4 {
		t.Fatalf("退出码 %d（要 4）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	want := strings.Replace(verifierSummaryLine, "internal_token=已配置", "internal_token=未配置", 1)
	if stdout.String() != want {
		t.Errorf("stdout = %q；要 %q", stdout.String(), want)
	}
	if stderr.String() != "ohpcd-scheduler: 配置不对：\n  - internal_token 未配置：验收器无法向控制面提交结论\n" {
		t.Errorf("stderr = %q", stderr.String())
	}
	if backend.calls != 0 {
		t.Error("没有令牌却连了库")
	}
}

// --once：跑完一轮打一行统计退 0，用完关掉。
func TestVerifierOncePrintsRoundSummary(t *testing.T) {
	setVerifierEnv(t)
	backend := &stubVerifierBackend{stats: []verifier.Stats{{Checked: 1, Passed: 1}}, errs: []error{nil}}
	stubVerifier(t, backend, nil)
	var stdout, stderr bytes.Buffer
	code := run([]string{"verifier", "--once"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("退出码 %d（要 0）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stdout.String() != verifierSummaryLine+"verifier 一轮结束: {'checked': 1, 'passed': 1, 'failed': 0, 'errors': 0}\n" {
		t.Errorf("stdout = %q", stdout.String())
	}
	if stderr.Len() != 0 {
		t.Errorf("stderr 不该有输出：%q", stderr.String())
	}
	if backend.calls != 1 || !backend.closed {
		t.Errorf("应跑 1 轮并关掉：跑了 %d 轮，closed=%t", backend.calls, backend.closed)
	}
}

// --once：有任务出错返回 1（结论没有被控制面采纳的任务）。
func TestVerifierOnceReturnsOneWhenTasksErrored(t *testing.T) {
	setVerifierEnv(t)
	backend := &stubVerifierBackend{stats: []verifier.Stats{{Checked: 2, Failed: 1, Errors: 1}}, errs: []error{nil}}
	stubVerifier(t, backend, nil)
	var stdout, stderr bytes.Buffer
	code := run([]string{"verifier", "--once"}, &stdout, &stderr)
	if code != 1 {
		t.Fatalf("退出码 %d（要 1）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if !strings.HasSuffix(stdout.String(), "verifier 一轮结束: {'checked': 2, 'passed': 0, 'failed': 1, 'errors': 1}\n") {
		t.Errorf("stdout = %q", stdout.String())
	}
	if backend.calls != 1 || !backend.closed {
		t.Errorf("应跑 1 轮并关掉：跑了 %d 轮，closed=%t", backend.calls, backend.closed)
	}
}

// --once：这一轮自己失败（常驻循环兜底之外的路径）——「verifier 失败: …」写 stderr，返回 1。
func TestVerifierOnceRoundFailureIsReported(t *testing.T) {
	for _, c := range []struct {
		name   string
		err    error
		stderr string
	}{
		{"业务错误", domain.NewError(502, verifier.CodeReportUnreachable, "控制面不可达: ConnectError"),
			"verifier 失败: verifier_report_unreachable: 控制面不可达: ConnectError\n"},
		{"其它异常", errors.New("database has gone away"), "verifier 失败: database has gone away\n"},
	} {
		t.Run(c.name, func(t *testing.T) {
			setVerifierEnv(t)
			backend := &stubVerifierBackend{stats: []verifier.Stats{{}}, errs: []error{c.err}}
			stubVerifier(t, backend, nil)
			var stdout, stderr bytes.Buffer
			code := run([]string{"verifier", "--once"}, &stdout, &stderr)
			if code != 1 {
				t.Fatalf("退出码 %d（要 1）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
			}
			if stderr.String() != c.stderr {
				t.Errorf("stderr = %q；要 %q", stderr.String(), c.stderr)
			}
			if stdout.String() != verifierSummaryLine {
				t.Errorf("stdout = %q；要只有启动摘要", stdout.String())
			}
			if !backend.closed {
				t.Error("失败退出前也要关掉连接池")
			}
		})
	}
}

// 连不上库：退出码 4，正文是装配层给的那一句（装配层保证不带连接串）。
func TestVerifierCannotReachDatabaseExitsFour(t *testing.T) {
	setVerifierEnv(t)
	stubVerifier(t, nil, errors.New("database unreachable at startup：连不上数据库的地址与端口"))
	var stdout, stderr bytes.Buffer
	code := run([]string{"verifier", "--once"}, &stdout, &stderr)
	if code != 4 {
		t.Fatalf("退出码 %d（要 4）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stderr.String() != "ohpcd-scheduler: database unreachable at startup：连不上数据库的地址与端口\n" {
		t.Errorf("stderr = %q", stderr.String())
	}
	for _, secret := range []string{testVerifierDBSecret, "127.0.0.5", testVerifierToken} {
		if strings.Contains(stderr.String(), secret) {
			t.Error("连不上库的报错里带了连接串或令牌里的东西")
		}
	}
	if !strings.HasPrefix(stdout.String(), verifierSummaryLine) {
		t.Errorf("stdout = %q；应先打印启动摘要", stdout.String())
	}
}

// 用法错：多余的参数、不认识的开关——退出码 2（还没读配置）。
func TestVerifierUsageErrorsExitTwo(t *testing.T) {
	clearControlEnv(t)
	for _, c := range []struct {
		name   string
		args   []string
		stderr string
	}{
		{"多余的参数", []string{"verifier", "extra"}, `多出来的参数 "extra"`},
		{"不认识的开关", []string{"verifier", "--nope"}, "flag provided but not defined"},
	} {
		t.Run(c.name, func(t *testing.T) {
			var stdout, stderr bytes.Buffer
			code := run(c.args, &stdout, &stderr)
			if code != 2 {
				t.Errorf("退出码 %d（要 2）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
			}
			if !strings.Contains(stderr.String(), c.stderr) {
				t.Errorf("stderr 里没有 %q：stderr=%q", c.stderr, stderr.String())
			}
			if stdout.Len() != 0 {
				t.Errorf("stdout 不该有输出：%q", stdout.String())
			}
		})
	}
	// 配置不对：退出码 4，每个问题一行，不回显输入值（同 control 子命令）
	setControlEnv(t)
	os.Unsetenv("OHPCD_CONTROL_DB_URL")
	var stdout, stderr bytes.Buffer
	if code := run([]string{"verifier", "--once"}, &stdout, &stderr); code != 4 {
		t.Errorf("缺 db_url：退出码 %d（要 4）；stderr=%q", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "  - db_url: Field required") {
		t.Errorf("stderr = %q", stderr.String())
	}
}

// 常驻循环：一轮失败只记日志、接着跑；有任务的那轮 INFO、没任务的那轮只在 DEBUG 级别输出；
// 停止信号在一轮进行中到达——跑完这一轮再退出，返回 0。
func TestVerifierForeverSurvivesFailedRoundsAndStopsAfterTheCurrentOne(t *testing.T) {
	stop := make(chan os.Signal, 1)
	backend := &stubVerifierBackend{
		stats: []verifier.Stats{{}, {Checked: 1, Passed: 1}, {}, {Checked: 2, Passed: 2}},
		errs:  []error{errors.New("database has gone away"), nil, nil, nil},
	}
	backend.onRound = func(n int) {
		if n == 4 {
			stop <- syscall.SIGTERM // 第 4 轮进行中收到停止信号
		}
	}
	var buf bytes.Buffer
	prev := slog.Default()
	t.Cleanup(func() { slog.SetDefault(prev) })
	setLogging("info", &buf)

	done := make(chan int, 1)
	go func() { done <- verifierForever(stop, 5*time.Millisecond, backend, nil) }()
	select {
	case code := <-done:
		if code != 0 {
			t.Errorf("退出码 %d（要 0）", code)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("收到停止信号后 10 秒还没退出")
	}
	if backend.calls != 4 {
		t.Errorf("停止信号在第 4 轮到达，应在第 4 轮跑完后退出；实际跑了 %d 轮", backend.calls)
	}
	want := strings.Join([]string{
		"ERROR ohpcd-scheduler: verifier round failed err=database has gone away\n",
		"INFO ohpcd-scheduler: verifier round: {'checked': 1, 'passed': 1, 'failed': 0, 'errors': 0}\n",
		"INFO ohpcd-scheduler: verifier round: {'checked': 2, 'passed': 2, 'failed': 0, 'errors': 0}\n",
	}, "")
	if bodies := withoutTimestamps(buf.String()); bodies != want {
		t.Errorf("日志去掉时间之后 = %q；应为 %q", bodies, want)
	}
}

// 数据库的事件通知到了就不等定时的间隔：间隔放到 10 秒，第一轮进行中来了「有任务上报了结果」——第二轮立刻开始。
func TestVerifierForeverWakeStartsTheNextRoundAtOnce(t *testing.T) {
	stop := make(chan os.Signal, 1)
	wake := make(chan struct{}, 1)
	backend := &stubVerifierBackend{stats: []verifier.Stats{{}, {}}, errs: []error{nil, nil}}
	backend.onRound = func(n int) {
		switch n {
		case 1:
			wake <- struct{}{}
		case 2:
			stop <- syscall.SIGTERM
		}
	}
	done := make(chan int, 1)
	go func() { done <- verifierForever(stop, 10*time.Second, backend, wake) }()
	select {
	case code := <-done:
		if code != 0 {
			t.Errorf("退出码 %d（要 0）", code)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("通知到了 5 秒还没开始第二轮")
	}
	if backend.calls != 2 {
		t.Errorf("通知之后应立刻跑第二轮（第 2 轮进行中收到停止信号，跑完这一轮退出）；实际跑了 %d 轮", backend.calls)
	}
}

// verifierWake：只认「有任务上报了结果」；信号最多留一个，不叠加。
func TestVerifierWakeOnlyCarriesResultsAndDoesNotStack(t *testing.T) {
	var onEvent func(string)
	ready := make(chan struct{})
	original := listenWake
	listenWake = func(ctx context.Context, dbURL string, handler func(string), onReady func()) {
		onEvent = handler
		close(ready)
	}
	t.Cleanup(func() { listenWake = original })

	wake := verifierWake(context.Background(), "postgresql+asyncpg://u:p@"+"127.0.0.5:5432/x")
	<-ready // 监听是在另一个 goroutine 里起来的，等它开始听
	onEvent(control.WakeTaskEnqueued)
	select {
	case <-wake:
		t.Fatal("「有任务入库」不归验收器管，不该给验收器信号")
	case <-time.After(100 * time.Millisecond):
	}
	onEvent(control.WakeTaskVerifying)
	onEvent(control.WakeTaskVerifying)
	received := 0
	for {
		select {
		case <-wake:
			received++
			continue
		case <-time.After(100 * time.Millisecond):
		}
		break
	}
	if received != 1 {
		t.Errorf("两次通知只该留下一个信号，实际收到 %d 个", received)
	}
}

// withoutTimestamps：日志每行去掉开头的时间戳（形如「YYYY-MM-DD HH:MM:SS,mmm 」，固定 23 个字符加一个空格）。
func withoutTimestamps(log string) string {
	lines := strings.Split(strings.TrimSuffix(log, "\n"), "\n")
	for j, line := range lines {
		if len(line) > 24 {
			lines[j] = line[24:]
		}
	}
	return strings.Join(lines, "\n") + "\n"
}

// 配置摘要里的库地址：只给主机 / 端口 / 库名。
func TestVerifierDBTarget(t *testing.T) {
	for _, c := range []struct{ dbURL, want string }{
		{"postgresql+asyncpg://u:p@" + "127.0.0.5:5432/ohpcd_control", "127.0.0.5:5432/ohpcd_control"},
		{"postgresql+asyncpg://u:p@" + "db.internal/ohpcd_control", "db.internal/ohpcd_control"},
		{"postgresql+asyncpg://u:p@[::1]:5432/ohpcd_control", "::1:5432/ohpcd_control"},
		{"postgresql+asyncpg://u:p@" + "db.internal", "db.internal/?"},
		{"postgresql+asyncpg:///ohpcd_control", "?/ohpcd_control"},
		{"::bad", "unparsed"},
		{"postgresql+asyncpg://u:p@" + "127.0.0.5:abc/ohpcd_control", "unparsed"},
	} {
		if got := dbTarget(c.dbURL); got != c.want {
			t.Errorf("dbTarget(%q) = %q，应为 %q", c.dbURL, got, c.want)
		}
	}
}
