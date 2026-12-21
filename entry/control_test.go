package entry

// control 子命令的契约（装配本身在内核仓库的 control/app 另测）：退出码、--check 的摘要、输出里不回显任何值、
// 真起服务时能答探针并在 ctx 结束后收摊。装配入口换成桩，所以这一组不需要数据库。
//
// 这一组对照的是 control.go 文件头写的契约：
// 配置、连库、接线任一不过都是 4；监听失败或 HTTP 服务自己出错退出是 1。

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/app"
)

// 单测夹具值，不是真实凭证。
const (
	testControlDBURL = "postgresql://control.invalid/ohpcd_control_test"
	testControlKey   = "unit-test-control-jwt-secret-0123456789abcdef0123456789abcdef"
)

// clearControlEnv：清掉进程里全部 OHPCD_CONTROL_*，测试结束后原样恢复。
func clearControlEnv(t *testing.T) {
	t.Helper()
	for _, kv := range os.Environ() {
		key, value, _ := strings.Cut(kv, "=")
		if strings.HasPrefix(key, "OHPCD_CONTROL_") {
			t.Setenv(key, value)
			os.Unsetenv(key)
		}
	}
}

// setControlEnv：一组合法的 OHPCD_CONTROL_*（env=test 下只有 db_url 是必填）。
func setControlEnv(t *testing.T) {
	t.Helper()
	clearControlEnv(t)
	t.Setenv("OHPCD_CONTROL_ENV", "test")
	t.Setenv("OHPCD_CONTROL_DB_URL", testControlDBURL)
	t.Setenv("OHPCD_CONTROL_LOOPS_ENABLED", "false")
	t.Setenv("OHPCD_CONTROL_JWT_SECRET", testControlKey)
}

// stubControlApp：装配好的控制面的桩——记下 Start / Close 的先后。
type stubControlApp struct {
	handler http.Handler
	loops   bool
	// summary：启动摘要里属于功能包的几项（FeatureSummary 的样子：「 名字=值 …」，前面带一个空格；两条摘要各一份）。
	// 没有，就是不带功能包的构建。
	summary map[app.SummaryLine]string
	notice  []string // 功能包登记的启动告警
	calls   []string
}

func (s *stubControlApp) Handler() http.Handler { return s.handler }
func (s *stubControlApp) LoopsEnabled() bool    { return s.loops }
func (s *stubControlApp) FeatureSummary(line app.SummaryLine) string {
	return s.summary[line]
}
func (s *stubControlApp) StartupNotices() []string { return s.notice }
func (s *stubControlApp) Start(context.Context)    { s.calls = append(s.calls, "start") }
func (s *stubControlApp) Close()                   { s.calls = append(s.calls, "close") }

// stubControl：把装配入口换成桩（err 不是 nil 就让装配报这个错），日志丢掉；测试结束后恢复。
func stubControl(t *testing.T, app *stubControlApp, err error) {
	t.Helper()
	origNew, origOut := newControlApp, logOutput
	newControlApp = func(context.Context, *control.Settings) (controlApp, error) { return app, err }
	logOutput = io.Discard
	t.Cleanup(func() {
		newControlApp, logOutput = origNew, origOut
	})
}

// --check：校验通过打一行摘要退 0——监听地址、周期循环开没开、接口文档开没开；其余不带任何值；不起循环（只有 close）；
// --port 不给用配置里的 port，给了以给的为准。内核的几项之后、docs= 之前是功能包登记的几项（装配好的控制面给出，
// 按登记的先后，比如源码直连的总开关 source_direct=）；没有功能包的构建没有这一段。
// docs= 跟着进程环境变量 OHPCD_DOCS_ENABLED 走：缺省 false，设成 1 才是 true（与环境无关），
// 见 TestControlCheckReportsDocsSwitch。
func TestControlCheckReportsSummaryWithoutValues(t *testing.T) {
	const withFeature = " source_direct=true"
	for _, c := range []struct {
		name    string
		args    []string
		summary map[app.SummaryLine]string
		want    string
	}{
		{"缺省", nil, map[app.SummaryLine]string{app.SummaryCheck: withFeature},
			"配置可用：env=test listen=127.0.0.1:8091 db=ok loops=true" + withFeature + " docs=false（值不回显）\n"},
		{"--port", []string{"--port", "9555"}, nil,
			"配置可用：env=test listen=127.0.0.1:9555 db=ok loops=true docs=false（值不回显）\n"},
		{"--host 与 --port", []string{"--host", "127.0.0.2", "--port", "9556"},
			map[app.SummaryLine]string{app.SummaryCheck: withFeature},
			"配置可用：env=test listen=127.0.0.2:9556 db=ok loops=true" + withFeature + " docs=false（值不回显）\n"},
	} {
		t.Run(c.name, func(t *testing.T) {
			setControlEnv(t)
			t.Setenv(control.DocsEnabledEnv, "")
			stub := &stubControlApp{handler: http.NotFoundHandler(), loops: true, summary: c.summary}
			stubControl(t, stub, nil)
			args := append([]string{"control", "--check"}, c.args...)
			var stdout, stderr bytes.Buffer
			code := run(args, &stdout, &stderr)
			if code != 0 {
				t.Fatalf("退出码 %d（要 0）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
			}
			if stdout.String() != c.want {
				t.Errorf("stdout = %q；要 %q", stdout.String(), c.want)
			}
			if stderr.Len() != 0 {
				t.Errorf("stderr 不该有输出：%q", stderr.String())
			}
			if want := []string{"close"}; !reflect.DeepEqual(stub.calls, want) {
				t.Errorf("--check 不该起周期循环，调用序是 %v，应为 %v", stub.calls, want)
			}
		})
	}
}

// 监听地址不是回环地址：不管环境是不是 prod，密钥的硬性要求都要满足——退出码 4，报错说明是因为
// 监听地址，不回显任何值，也不去装配控制面（连库之前就拦住）。回环地址上同样的配置照常可用；只迁移（--migrate）
// 不起服务，不受这一步影响。
func TestControlOffTheLoopbackNeedsTheSecrets(t *testing.T) {
	// 单测夹具值，不是真实凭证。
	const (
		testControlCredentialKey = "unit-test-control-credential-key-0123456789abcdef0123456789abcdefA1"
		testControlInternalToken = "unit-test-control-internal-token-0123456789abcdef0123456789abcdefB2"
		testControlPortalSecret  = "unit-test-control-portal-secret-0123456789abcdef0123456789abcdefC3"
	)
	// env=test，只设了 db_url 与 jwt_secret：非回环地址上过不了
	for _, host := range []string{"0.0.0.0", "192.168.0.20"} {
		setControlEnv(t)
		app := &stubControlApp{handler: http.NotFoundHandler()}
		stubControl(t, app, nil)
		var stdout, stderr bytes.Buffer
		code := run([]string{"control", "--check", "--host", host}, &stdout, &stderr)
		want := "ohpcd-scheduler: 配置不对：\n  - 监听地址不是回环地址时必须设置 OHPCD_CONTROL_CREDENTIAL_ENCRYPTION_KEY\n"
		if code != 4 || stderr.String() != want {
			t.Errorf("监听 %s：退出码 %d，stderr=%q；要退出码 4、stderr=%q", host, code, stderr.String(), want)
		}
		if stdout.Len() != 0 {
			t.Errorf("监听 %s：stdout 不该有输出：%q", host, stdout.String())
		}
		if len(app.calls) != 0 {
			t.Errorf("监听 %s：不该装配控制面，调用序是 %v", host, app.calls)
		}
	}

	// 同样的配置，监听回环地址：照常可用
	setControlEnv(t)
	app := &stubControlApp{handler: http.NotFoundHandler()}
	stubControl(t, app, nil)
	var stdout, stderr bytes.Buffer
	if code := run([]string{"control", "--check", "--host", "127.0.0.1"}, &stdout, &stderr); code != 0 {
		t.Fatalf("监听回环地址：退出码 %d（要 0）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}

	// 该设的都设了：非回环地址也能启动，摘要里是给的监听地址
	setControlEnv(t)
	t.Setenv("OHPCD_CONTROL_CREDENTIAL_ENCRYPTION_KEY", testControlCredentialKey)
	t.Setenv("OHPCD_CONTROL_INTERNAL_TOKEN", testControlInternalToken)
	t.Setenv("OHPCD_CONTROL_PORTAL_JWT_SECRET", testControlPortalSecret)
	t.Setenv("OHPCD_CONTROL_ADMIN_USERNAMES", "unit-test-admin")
	app = &stubControlApp{handler: http.NotFoundHandler(), loops: true}
	stubControl(t, app, nil)
	stdout.Reset()
	stderr.Reset()
	if code := run([]string{"control", "--check", "--host", "0.0.0.0"}, &stdout, &stderr); code != 0 {
		t.Fatalf("密钥齐全、监听 0.0.0.0：退出码 %d（要 0）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if want := "配置可用：env=test listen=0.0.0.0:8091 db=ok loops=true docs=false（值不回显）\n"; stdout.String() != want {
		t.Errorf("密钥齐全、监听 0.0.0.0：stdout = %q；要 %q", stdout.String(), want)
	}
	for _, secret := range []string{testControlKey, testControlCredentialKey, testControlInternalToken, testControlPortalSecret} {
		if strings.Contains(stdout.String()+stderr.String(), secret) {
			t.Error("输出里回显了密钥")
		}
	}

	// 只迁移不起服务：密钥不全、带上了非回环的 --host，也照常迁移
	setControlEnv(t)
	orig := migrateDatabase
	migrateDatabase = func(context.Context, string) ([]string, int, error) { return nil, 21, nil }
	t.Cleanup(func() { migrateDatabase = orig })
	app = &stubControlApp{handler: http.NotFoundHandler()}
	stubControl(t, app, nil)
	stdout.Reset()
	stderr.Reset()
	if code := run([]string{"control", "--migrate", "--host", "0.0.0.0"}, &stdout, &stderr); code != 0 || stderr.Len() != 0 {
		t.Errorf("--migrate --host 0.0.0.0：退出码 %d（要 0），stderr=%q", code, stderr.String())
	}
}

// 设了 OHPCD_DOCS_ENABLED=1：--check 的 docs= 是 true；别的取值都是 false。--check 不装配真的控制面，所以这里
// 只看这一项的取值（装配层按同一个判断决定登记不登记接口文档，见内核仓库 control/app 的 TestNew_DocsFollowTheEnvSwitch）。
func TestControlCheckReportsDocsSwitch(t *testing.T) {
	for _, c := range []struct {
		value string
		want  string
	}{
		{"1", "docs=true"}, {"", "docs=false"}, {"true", "docs=false"}, {"0", "docs=false"},
	} {
		setControlEnv(t)
		t.Setenv(control.DocsEnabledEnv, c.value)
		stubControl(t, &stubControlApp{handler: http.NotFoundHandler(), loops: true}, nil)
		var stdout, stderr bytes.Buffer
		if code := run([]string{"control", "--check"}, &stdout, &stderr); code != 0 {
			t.Fatalf("OHPCD_DOCS_ENABLED=%q：退出码 %d（要 0）；stderr=%q", c.value, code, stderr.String())
		}
		// 摘要行里 loops= 与 docs= 之间是功能包登记的几项（这里没有功能包）
		if !strings.Contains(stdout.String(), " loops=true "+c.want+"（值不回显）") {
			t.Errorf("OHPCD_DOCS_ENABLED=%q：stdout = %q；要带 %q", c.value, stdout.String(), " loops=true "+c.want+"（值不回显）")
		}
	}
}

// 功能包登记的几项在摘要里的位置：配置自检（--check）那一行与「监听」那一行各有一份，接在内核的几项之后，
// 原样照装配好的控制面给出的写（各项只报开没开或数值，由功能包自己的测试核对）；「监听」那一行见
// TestServeControlAnswersUntilContextEnds。
func TestControlCheckReportsTheFeatureSummary(t *testing.T) {
	setControlEnv(t)
	stubControl(t, &stubControlApp{handler: http.NotFoundHandler(), loops: true,
		summary: map[app.SummaryLine]string{app.SummaryCheck: " source_direct=true"}}, nil)
	var stdout, stderr bytes.Buffer
	if code := run([]string{"control", "--check"}, &stdout, &stderr); code != 0 {
		t.Fatalf("退出码 %d（要 0）；stderr=%q", code, stderr.String())
	}
	if want := "配置可用：env=test listen=127.0.0.1:8091 db=ok loops=true source_direct=true docs=false（值不回显）\n"; stdout.String() != want {
		t.Errorf("stdout = %q；要 %q", stdout.String(), want)
	}
}

// 数值配置项写错了（不在允许的范围里）：退出码 4，报错里点名字段与允许的范围、不回显输入值。
func TestControlCheckRejectsAnOutOfRangeNumber(t *testing.T) {
	setControlEnv(t)
	t.Setenv("OHPCD_CONTROL_PORT", "70000")
	stubControl(t, nil, nil)
	var stdout, stderr bytes.Buffer
	if code := run([]string{"control", "--check"}, &stdout, &stderr); code != 4 {
		t.Fatalf("端口写成 70000 时退出码是 %d（要 4）；stderr=%q", code, stderr.String())
	}
	if want := "ohpcd-scheduler: 配置不对：\n  - port: Input should be less than or equal to 65535\n"; stderr.String() != want {
		t.Errorf("端口写成 70000 时 stderr = %q；要 %q", stderr.String(), want)
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout 不该有输出：%q", stdout.String())
	}
}

// 配置不对：退出码 4，每个问题一行，不回显输入值；连不上库 / 接线不过同样是 4。
func TestControlStartupFailuresAreListedWithoutValues(t *testing.T) {
	clearControlEnv(t)
	t.Setenv("OHPCD_CONTROL_ENV", "not-an-env")
	t.Setenv("OHPCD_CONTROL_DB_URL", "sqlite:///tmp/never-opened.db")
	t.Setenv("OHPCD_CONTROL_JWT_SECRET", "short-key-value")
	stubControl(t, nil, nil)
	var stdout, stderr bytes.Buffer
	code := run([]string{"control", "--check"}, &stdout, &stderr)
	if code != 4 {
		t.Fatalf("退出码 %d（要 4）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	want := strings.Join([]string{
		"ohpcd-scheduler: 配置不对：",
		"  - env: Input should be 'dev', 'test' or 'prod'",
		"  - db_url: db_url 必须是 PostgreSQL（本系统不再支持 SQLite 双方言）",
		`  - jwt_secret: jwt_secret 太短（< 32 字节）；用 ` + "`python -c \"import secrets; print(secrets.token_urlsafe(48))\"`" + ` 生成`,
	}, "\n") + "\n"
	if stderr.String() != want {
		t.Errorf("stderr = %q；要 %q", stderr.String(), want)
	}
	for _, value := range []string{"not-an-env", "sqlite:///tmp/never-opened.db", "short-key-value"} {
		if strings.Contains(stderr.String(), value) {
			t.Error("报错里回显了输入值")
		}
	}

	// 连不上库：退出码 4，正文是装配层给的那一句（装配层保证不带连接串）
	setControlEnv(t)
	stubControl(t, nil, errors.New("database unreachable at startup：连不上数据库的地址与端口"))
	stdout.Reset()
	stderr.Reset()
	if code := run([]string{"control", "--check"}, &stdout, &stderr); code != 4 {
		t.Errorf("连不上库：退出码 %d（要 4）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stderr.String() != "ohpcd-scheduler: database unreachable at startup：连不上数据库的地址与端口\n" {
		t.Errorf("连不上库：stderr = %q", stderr.String())
	}
	if strings.Contains(stderr.String(), "control.invalid") {
		t.Error("连不上库的报错里带了连接串")
	}
}

// --migrate：把没登记的迁移应用到数据库就退出——不装配控制面、不起服务；打一行结果（本次应用了哪些文件、
// 登记到第几版），不带任何值。迁移这一步换成桩，所以不连库。
func TestControlMigrateAppliesPendingMigrationsAndExits(t *testing.T) {
	for _, c := range []struct {
		name    string
		applied []string
		want    string
	}{
		{"有待应用的", []string{"034_example.sql", "1002_ci_example.sql"}, "迁移完成：本次应用 2 个（034_example.sql、1002_ci_example.sql）；已登记到第 34 版\n"},
		{"没有待应用的", nil, "迁移完成：没有待应用的迁移；已登记到第 34 版\n"},
	} {
		t.Run(c.name, func(t *testing.T) {
			setControlEnv(t)
			var gotURL string
			orig := migrateDatabase
			migrateDatabase = func(_ context.Context, dbURL string) ([]string, int, error) {
				gotURL = dbURL
				return c.applied, 34, nil
			}
			t.Cleanup(func() { migrateDatabase = orig })
			app := &stubControlApp{handler: http.NotFoundHandler()}
			stubControl(t, app, nil)
			var stdout, stderr bytes.Buffer
			code := run([]string{"control", "--migrate"}, &stdout, &stderr)
			if code != 0 {
				t.Fatalf("退出码 %d（要 0）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
			}
			if stdout.String() != c.want {
				t.Errorf("stdout = %q；要 %q", stdout.String(), c.want)
			}
			if stderr.Len() != 0 {
				t.Errorf("stderr 不该有输出：%q", stderr.String())
			}
			// --migrate 用的是配置里的库；不装配、不起服务
			if gotURL != testControlDBURL {
				t.Errorf("迁移用的不是配置里的库")
			}
			if len(app.calls) != 0 {
				t.Errorf("--migrate 不该装配或起服务，调用序是 %v", app.calls)
			}
		})
	}
}

// 迁移没完成：退出码 4，stderr 写明失败前应用了几个，不带连接串；stdout 不写「迁移完成」。
func TestControlMigrateFailureExitsFour(t *testing.T) {
	setControlEnv(t)
	orig := migrateDatabase
	migrateDatabase = func(context.Context, string) ([]string, int, error) {
		return []string{"034_example.sql"}, 0, errors.New("迁移 035_next.sql 失败: 已回滚这一个文件")
	}
	t.Cleanup(func() { migrateDatabase = orig })
	stubControl(t, nil, nil)
	var stdout, stderr bytes.Buffer
	code := run([]string{"control", "--migrate"}, &stdout, &stderr)
	if code != 4 {
		t.Fatalf("退出码 %d（要 4）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	want := "ohpcd-scheduler: 迁移没有完成（失败前已应用 1 个）: 迁移 035_next.sql 失败: 已回滚这一个文件\n"
	if stderr.String() != want {
		t.Errorf("stderr = %q；要 %q", stderr.String(), want)
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout 不该有输出：%q", stdout.String())
	}
}

// 用法错：多余的参数、不认识的开关、越界的端口——退出码 2。
func TestControlUsageErrorsExitTwo(t *testing.T) {
	setControlEnv(t)
	stubControl(t, &stubControlApp{handler: http.NotFoundHandler()}, nil)
	for _, c := range []struct {
		name   string
		args   []string
		stderr string
	}{
		{"多余的参数", []string{"control", "extra"}, `多出来的参数 "extra"`},
		{"不认识的开关", []string{"control", "--nope"}, "flag provided but not defined"},
		{"--check 与 --migrate 同用", []string{"control", "--check", "--migrate"}, "--check 与 --migrate 不能一起用"},
		{"端口不是数字", []string{"control", "--port", "abc"}, "parse error"},
		{"端口为 0", []string{"control", "--port", "0"}, "--port 必须在 1..65535"},
		{"端口越界", []string{"control", "--port", "70000"}, "--port 必须在 1..65535"},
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
}

// 端口被占：退出码 1，装配好的控制面照样关掉。
func TestControlListenFailureExitsOne(t *testing.T) {
	setControlEnv(t)
	occupied, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("占一个端口: %v", err)
	}
	defer occupied.Close()
	port := occupied.Addr().(*net.TCPAddr).Port
	app := &stubControlApp{handler: http.NotFoundHandler()}
	stubControl(t, app, nil)

	var stdout, stderr bytes.Buffer
	code := run([]string{"control", "--port", fmt.Sprint(port)}, &stdout, &stderr)
	if code != 1 {
		t.Fatalf("退出码 %d（要 1）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout 不该有输出：%q", stdout.String())
	}
	if want := fmt.Sprintf("ohpcd-scheduler: 监听 127.0.0.1:%d 失败: ", port); !strings.HasPrefix(stderr.String(), want) {
		t.Errorf("stderr = %q；要以 %q 开头", stderr.String(), want)
	}
	if want := []string{"close"}; !reflect.DeepEqual(app.calls, want) {
		t.Errorf("监听失败时还没起过循环，调用序应为 %v，实际 %v", want, app.calls)
	}
}

// 真起服务：能答探针，ctx 结束后收摊退 0；周期循环先起、HTTP 服务退出后才关。「监听」那一行在内核的几项之后
// 带着功能包登记的几项（比如接入层配齐了没有 ingress=）。
func TestServeControlAnswersUntilContextEnds(t *testing.T) {
	setControlEnv(t)
	settings, err := control.SettingsFromEnv(os.LookupEnv)
	if err != nil {
		t.Fatalf("配置: %v", err)
	}
	stub := &stubControlApp{
		handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok": true, "service": "ohpcd-control"}`))
		}),
		loops:   true,
		summary: map[app.SummaryLine]string{app.SummaryListen: " ingress=false"},
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("监听: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	var stderr bytes.Buffer
	done := make(chan int, 1)
	go func() { done <- serveControl(ctx, stub, ln, ln.Addr().String(), settings, &stderr) }()

	client := &http.Client{Timeout: 10 * time.Second}
	resp, err := client.Get("http://" + ln.Addr().String() + "/healthz")
	if err != nil {
		cancel()
		t.Fatalf("请求 /healthz: %v", err)
	}
	body := make([]byte, 64)
	n, _ := resp.Body.Read(body)
	resp.Body.Close()
	if resp.StatusCode != 200 || string(body[:n]) != `{"ok": true, "service": "ohpcd-control"}` {
		t.Errorf("/healthz：状态 %d，正文 %s", resp.StatusCode, body[:n])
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
	if want := fmt.Sprintf("ohpcd-scheduler control 监听 %s env=test loops=true ingress=false\n", ln.Addr()); stderr.String() != want {
		t.Errorf("stderr = %q；要 %q", stderr.String(), want)
	}
	if want := []string{"start", "close"}; !reflect.DeepEqual(stub.calls, want) {
		t.Errorf("调用序是 %v，应为 %v（先起循环，HTTP 服务退出后才关）", stub.calls, want)
	}
	if c, err := net.DialTimeout("tcp", ln.Addr().String(), 200*time.Millisecond); err == nil {
		c.Close()
		t.Error("退出后端口不该还在监听")
	}
}

// 功能包登记的启动告警：服务起来之后每条打一行告警（走配置的日志），不影响启动。
func TestServeControlLogsTheStartupNotices(t *testing.T) {
	setControlEnv(t)
	settings, err := control.SettingsFromEnv(os.LookupEnv)
	if err != nil {
		t.Fatalf("配置: %v", err)
	}
	stub := &stubControlApp{handler: http.NotFoundHandler(),
		notice: []string{"unit-test notice one", "unit-test notice two"}}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("监听: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	// serveControl 用缺省的日志器打告警：换成写缓冲区的
	var logs bytes.Buffer
	prev := slog.Default()
	t.Cleanup(func() { slog.SetDefault(prev) })
	setLogging("info", &logs)
	var stderr bytes.Buffer
	done := make(chan int, 1)
	go func() { done <- serveControl(ctx, stub, ln, ln.Addr().String(), settings, &stderr) }()
	// 等两条告警都打出来再收摊
	deadline := time.Now().Add(10 * time.Second)
	for strings.Count(logs.String(), " WARNING ") < 2 {
		if time.Now().After(deadline) {
			t.Fatalf("10 秒内没有打出两条告警：日志 = %q", logs.String())
		}
		time.Sleep(20 * time.Millisecond)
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
	for _, notice := range stub.notice {
		// 每行是「时间 级别 名字: 正文」，名字是程序名（入口代码统一记在它下面）；时间取当前时刻，只核对级别之后的部分
		if !strings.Contains(logs.String(), " WARNING ohpcd-scheduler: "+notice+"\n") {
			t.Errorf("日志里没有告警 %q：日志 = %q", notice, logs.String())
		}
	}
	if strings.Contains(logs.String(), "INFO") {
		t.Errorf("告警之外不该有别的日志：%q", logs.String())
	}
}

// HTTP 服务自己出错退出（不是 ctx 结束引起的）才是 1：把监听提前关掉，Serve 立刻返回错误。
func TestServeControlReportsServerErrors(t *testing.T) {
	setControlEnv(t)
	settings, err := control.SettingsFromEnv(os.LookupEnv)
	if err != nil {
		t.Fatalf("配置: %v", err)
	}
	app := &stubControlApp{handler: http.NotFoundHandler()}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("监听: %v", err)
	}
	ln.Close()
	var stderr bytes.Buffer
	done := make(chan int, 1)
	go func() { done <- serveControl(context.Background(), app, ln, ln.Addr().String(), settings, &stderr) }()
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

// 日志：Python logging 的缺省格式（时间,毫秒 级别 名字: 正文 键=值），级别名照 Python 的写法，按配置的级别过滤。
func TestPythonLogFormat(t *testing.T) {
	stamp := time.Date(2026, 12, 5, 10, 0, 0, 123_000_000, time.FixedZone("CST", 8*3600))
	buf := &bytes.Buffer{}
	h := newPythonHandler(buf, slog.LevelInfo)

	record := func(level slog.Level, msg string, attrs ...slog.Attr) {
		r := slog.NewRecord(stamp, level, msg, 0)
		r.AddAttrs(attrs...)
		if err := h.Handle(context.Background(), r); err != nil {
			t.Fatalf("写日志: %v", err)
		}
	}
	// 低于配置级别的记录由 Enabled 挡掉（Handle 本身不看级别）
	if h.Enabled(context.Background(), slog.LevelDebug) || !h.Enabled(context.Background(), slog.LevelInfo) {
		t.Error("INFO 级别下 DEBUG 不该写出、INFO 该写出")
	}
	record(slog.LevelInfo, "起来了", slog.String("env", "test"), slog.Int("n", 3))
	record(slog.LevelWarn, "小心")
	record(slog.LevelError, "出错了")
	want := strings.Join([]string{
		"2026-12-05 10:00:00,123 INFO ?: 起来了 env=test n=3",
		"2026-12-05 10:00:00,123 WARNING ?: 小心",
		"2026-12-05 10:00:00,123 ERROR ?: 出错了",
	}, "\n") + "\n"
	if buf.String() != want {
		t.Errorf("日志 = %q；要 %q", buf.String(), want)
	}

	// 真实调用：名字取发出记录的源文件所在目录；With 带上的属性写在前面。
	// PC 只在默认日志器需要它的时候才采集（slog.SetDefault 的规矩），所以要走一次 setLogging。
	buf.Reset()
	prev := slog.Default()
	t.Cleanup(func() { slog.SetDefault(prev) })
	setLogging("info", buf)
	slog.Default().With("a", 1).Error("带属性的", "b", "two")
	// 时间取当前时刻，只核对时间之后的部分
	line := buf.String()
	if i := strings.Index(line, " ERROR "); i < 0 || line[i:] != " ERROR ohpcd-scheduler: 带属性的 a=1 b=two\n" {
		t.Errorf("带属性的记录 = %q", line)
	}

	for _, c := range []struct {
		name string
		want slog.Level
	}{
		{"INFO", slog.LevelInfo}, {"info", slog.LevelInfo}, {"", slog.LevelInfo}, {"DEBUG", slog.LevelDebug},
		{"WARNING", slog.LevelWarn}, {"ERROR", slog.LevelError}, {"CRITICAL", slog.LevelError}, {"nonsense", slog.LevelInfo},
	} {
		if got := pythonLevel(c.name); got != c.want {
			t.Errorf("pythonLevel(%q) = %v，应为 %v", c.name, got, c.want)
		}
	}
}
