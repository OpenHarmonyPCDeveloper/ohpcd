package entry

// smoke 子命令的契约：分发、参数错误的退出码、--env-file 与 --base-url 缺省值的取法、token 只往 stdout 写。
// 冒烟本身的输出在 internal/livesmoke 里对着 Python 生成的样本逐字核对；这里只跑到本机的 httptest 服务为止。

import (
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// smokeTokensEnv / smokeBaseURLEnv：冒烟命令从环境变量里取的两个键。
const (
	smokeTokensEnv  = "OHPCD_CONTROL_SERVICE_TOKENS"
	smokeBaseURLEnv = "OHPCD_CONTROL_BASE_URL"
)

// withoutEnvKey：测试期间让这个键不在环境变量里，结束后原样恢复。
func withoutEnvKey(t *testing.T, key string) {
	t.Helper()
	value, present := os.LookupEnv(key)
	os.Unsetenv(key)
	t.Cleanup(func() {
		if present {
			os.Setenv(key, value)
		} else {
			os.Unsetenv(key)
		}
	})
}

// smokeRequest：httptest 服务记下的一次请求。
type smokeRequest struct {
	method, path, auth string
	body               []byte
}

// smokeServer：本机的假控制面——记下每个请求，固定回一个 500。
func smokeServer(t *testing.T) (*httptest.Server, *[]smokeRequest) {
	t.Helper()
	var seen []smokeRequest
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		seen = append(seen, smokeRequest{method: r.Method, path: r.URL.Path, auth: r.Header.Get("Authorization"), body: body})
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusInternalServerError)
		io.WriteString(w, `{"ok": false, "error": {"code": "internal", "message": "boom"}}`)
	}))
	t.Cleanup(srv.Close)
	return srv, &seen
}

// 参数写错、命令不认识：退出码 2，stdout 不动。
func TestSmokeUsageErrorsExitTwo(t *testing.T) {
	clearControlEnv(t)
	for _, c := range []struct {
		name   string
		args   []string
		stderr string
	}{
		{"后面没有命令", []string{"smoke"}, "用法：ohpcd-scheduler smoke <命令> [选项]"},
		{"不认识的命令", []string{"smoke", "nope"}, `不认识的冒烟命令 "nope"`},
		{"control 的 --wait 不是整数", []string{"smoke", "control", "--wait", "x"}, "parse error"},
		{"control 不认识的开关", []string{"smoke", "control", "--nope"}, "flag provided but not defined"},
		{"control 多余的参数", []string{"smoke", "control", "extra"}, `多出来的参数 "extra"`},
		{"ingress 的 --timeout 不是数字", []string{"smoke", "ingress", "--timeout", "x"}, "parse error"},
		{"simulate 的事件类型不认识", []string{"smoke", "simulate", "--workflow", "a.yml", "--event", "bogus"}, "--event 只能是"},
		{"simulate 没给 workflow", []string{"smoke", "simulate"}, "必须给 --workflow"},
		{"simulate 的 --poll 不是数字", []string{"smoke", "simulate", "--workflow", "a.yml", "--poll", "x"}, "parse error"},
		{"simulate 的 --cancel-after 不是数字", []string{"smoke", "simulate", "--workflow", "a.yml", "--cancel-after", "x"}, "--cancel-after 要写成一个数字"},
		{"token 的有效期不是正数", []string{"smoke", "token", "--minutes", "0"}, "--minutes 至少是 1"},
		{"token 的有效期不是整数", []string{"smoke", "token", "--minutes", "x"}, "parse error"},
	} {
		t.Run(c.name, func(t *testing.T) {
			var stdout, stderr strings.Builder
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

// 没有服务令牌、点名的场景不存在：退出码 1，还没发出任何请求。
func TestSmokeControlStopsBeforeTheNetwork(t *testing.T) {
	clearControlEnv(t)
	var stdout, stderr strings.Builder
	if code := run([]string{"smoke", "control"}, &stdout, &stderr); code != 1 {
		t.Errorf("没有服务令牌：退出码 %d（要 1）；stderr=%q", code, stderr.String())
	}
	if want := "OHPCD_CONTROL_SERVICE_TOKENS 里没有可用的服务令牌（name:token）"; !strings.Contains(stderr.String(), want) {
		t.Errorf("没有服务令牌：stderr 里没有 %q：stderr=%q", want, stderr.String())
	}
	t.Setenv(smokeTokensEnv, "ci:unit-token-0")
	stdout.Reset()
	stderr.Reset()
	if code := run([]string{"smoke", "control", "--only", "no-such-scenario"}, &stdout, &stderr); code != 1 {
		t.Errorf("场景不存在：退出码 %d（要 1）；stderr=%q", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "没有这些场景：no-such-scenario（有：") {
		t.Errorf("场景不存在：stderr=%q", stderr.String())
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout 不该有输出：%q", stdout.String())
	}
}

// --env-file：文件里的键读进环境变量，进程里已有的键不覆盖；--base-url 不给时取环境变量里的地址。
func TestSmokeControlEnvFile(t *testing.T) {
	clearControlEnv(t)
	srv, seen := smokeServer(t)
	withoutEnvKey(t, smokeBaseURLEnv)
	// 令牌进程里已经有了：env 文件里写的那个不该覆盖它
	t.Setenv(smokeTokensEnv, "ci:process-token-1")
	envFile := filepath.Join(t.TempDir(), "control.env")
	if err := os.WriteFile(envFile, []byte("OHPCD_CONTROL_BASE_URL="+srv.URL+"/\n"+smokeTokensEnv+"=ci:file-token-2\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	var stdout, stderr strings.Builder
	code := run([]string{"smoke", "control", "--env-file", envFile, "--only", "hello"}, &stdout, &stderr)
	if code != 1 {
		t.Fatalf("退出码 %d（要 1，场景没过）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if !strings.Contains(stdout.String(), "FAIL hello ") || !strings.Contains(stdout.String(), "请求出错：") || !strings.Contains(stdout.String(), "0/1 通过，") {
		t.Errorf("stdout 里没有场景没过的报告：stdout=%q", stdout.String())
	}
	if len(*seen) != 1 || (*seen)[0].method != "POST" || (*seen)[0].path != "/v1/runs" {
		t.Fatalf("发出的请求 %v，要的是只向 /v1/runs 发一个 POST", *seen)
	}
	if want := "Bearer process-token-1"; (*seen)[0].auth != want {
		t.Errorf("服务令牌取的是 %q，要的是进程里原有的 %q", (*seen)[0].auth, want)
	}
	if got := os.Getenv(smokeBaseURLEnv); got != srv.URL+"/" {
		t.Errorf("env 文件里的地址没有读进环境变量：%q", got)
	}
	// 输出里不出现令牌
	if strings.Contains(stdout.String()+stderr.String(), "process-token-1") || strings.Contains(stdout.String()+stderr.String(), "file-token-2") {
		t.Error("输出里出现了服务令牌")
	}

	// 读不了的 env 文件：退出码 2，没发出请求
	stdout.Reset()
	stderr.Reset()
	if code := run([]string{"smoke", "control", "--env-file", filepath.Join(t.TempDir(), "missing.env")}, &stdout, &stderr); code != 2 {
		t.Errorf("env 文件读不了：退出码 %d（要 2）；stderr=%q", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "读不了环境变量文件") || stdout.Len() != 0 || len(*seen) != 1 {
		t.Errorf("env 文件读不了：stdout=%q stderr=%q，请求数 %d", stdout.String(), stderr.String(), len(*seen))
	}
}

// --base-url 不给：取环境变量 OHPCD_CONTROL_BASE_URL，再没有就是本机 8091；给了以给的为准。
func TestSmokeBaseURLDefaults(t *testing.T) {
	clearControlEnv(t)
	t.Setenv(smokeTokensEnv, "ci:unit-token-0")
	srv, seen := smokeServer(t)
	workflow := filepath.Join(t.TempDir(), "ci.yml")
	if err := os.WriteFile(workflow, []byte("jobs: {}\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	// simulate：地址取环境变量；事件类型、投递 id、令牌都按参数带到请求里
	withoutEnvKey(t, smokeBaseURLEnv)
	t.Setenv(smokeBaseURLEnv, srv.URL)
	var stdout, stderr strings.Builder
	if code := run([]string{"smoke", "simulate", "--workflow", workflow, "--event", "pr", "--delivery", "d-1"}, &stdout, &stderr); code != 1 {
		t.Fatalf("退出码 %d（要 1，控制面报了错）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if len(*seen) != 1 || (*seen)[0].path != "/v1/runs" || (*seen)[0].auth != "Bearer unit-token-0" {
		t.Fatalf("发出的请求 %v", *seen)
	}
	var payload struct {
		Event struct {
			Name       string `json:"name"`
			DeliveryID string `json:"delivery_id"`
		} `json:"event"`
		Workflow struct {
			Path    string `json:"path"`
			Content string `json:"content"`
		} `json:"workflow"`
		Repo struct {
			FullName string `json:"full_name"`
		} `json:"repo"`
	}
	if err := json.Unmarshal((*seen)[0].body, &payload); err != nil {
		t.Fatalf("请求体不是 JSON：%v", err)
	}
	if payload.Event.Name != "pull_request" || payload.Event.DeliveryID != "d-1" || payload.Workflow.Path != ".github/workflows/ci.yml" ||
		payload.Workflow.Content != "jobs: {}\n" || payload.Repo.FullName != "ohpcd/smoke" {
		t.Errorf("送进控制面的内容不对：%s", (*seen)[0].body)
	}
	if stdout.Len() != 0 || !strings.Contains(stderr.String(), "建 run：HTTP 500") {
		t.Errorf("控制面报错时 stdout 应为空、stderr 说明原因：stdout=%q stderr=%q", stdout.String(), stderr.String())
	}

	// control：环境变量没有地址时用本机 8091（那里没有服务：连接被拒，记成本场景没过，退出码 1）
	os.Unsetenv(smokeBaseURLEnv)
	stdout.Reset()
	stderr.Reset()
	if code := run([]string{"smoke", "control", "--only", "hello"}, &stdout, &stderr); code != 1 || !strings.Contains(stdout.String(), "FAIL hello ") {
		t.Errorf("退出码 %d；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
}

// smoke ingress：env 文件缺密钥或令牌是 2；读不了是 1。两种情况 stdout 都不动。
func TestSmokeIngressEnvFileErrors(t *testing.T) {
	dir := t.TempDir()
	missing := filepath.Join(dir, "missing.env")
	empty := filepath.Join(dir, "engine.env")
	if err := os.WriteFile(empty, []byte("OHPCD_WEBHOOK_ENV=test\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	var stdout, stderr strings.Builder
	if code := run([]string{"smoke", "ingress", "--env", empty}, &stdout, &stderr); code != 2 {
		t.Errorf("缺密钥：退出码 %d（要 2）；stderr=%q", code, stderr.String())
	}
	if want := empty + " 里缺 webhook 密钥或控制面令牌（只报名字，不报值）"; stderr.String() != want+"\n" {
		t.Errorf("缺密钥：stderr=%q", stderr.String())
	}
	stderr.Reset()
	if code := run([]string{"smoke", "ingress", "--env", missing}, &stdout, &stderr); code != 1 || stderr.Len() == 0 {
		t.Errorf("读不了：退出码 %d（要 1）；stderr=%q", code, stderr.String())
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout 不该有输出：%q", stdout.String())
	}
}

// smoke token：只有令牌进 stdout（不带换行），密钥不出现在任何输出里；有效期缺省 1 小时，--minutes 能改；
// 密钥文件缺键是 1。
func TestSmokeTokenWritesOnlyTheToken(t *testing.T) {
	const secret = "unit-test-gateway-jwt-secret-0123456789abcdef"
	dir := t.TempDir()
	full := filepath.Join(dir, "secrets.env")
	if err := os.WriteFile(full, []byte("ADMIN_GITCODE_LOGINS=\"alice, bob\"\nJWT_SECRET="+secret+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	claims := func(stdout string) map[string]any {
		parts := strings.Split(stdout, ".")
		if len(parts) != 3 {
			t.Fatalf("令牌不是三段：%q", stdout)
		}
		raw, err := base64.RawURLEncoding.DecodeString(parts[1])
		if err != nil {
			t.Fatalf("载荷解不出来：%v", err)
		}
		var out map[string]any
		if err := json.Unmarshal(raw, &out); err != nil {
			t.Fatalf("载荷不是 JSON：%v", err)
		}
		return out
	}
	for _, c := range []struct {
		args []string
		want float64
	}{
		{[]string{"smoke", "token", "--env", full}, 3600},
		{[]string{"smoke", "token", "--env", full, "--minutes", "30"}, 1800},
	} {
		var stdout, stderr strings.Builder
		if code := run(c.args, &stdout, &stderr); code != 0 {
			t.Errorf("%v：退出码 %d（要 0）；stderr=%q", c.args, code, stderr.String())
		}
		token := stdout.String()
		if token == "" || strings.ContainsAny(token, "\r\n") {
			t.Errorf("%v：stdout 不是单独一行令牌：%q", c.args, token)
		}
		got := claims(token)
		if got["sub"] != "0" || got["username"] != "alice" || got["role"] != "admin" || got["jti"] != "smoke" {
			t.Errorf("%v：载荷不对：%v", c.args, got)
		}
		if span := got["exp"].(float64) - got["iat"].(float64); span != c.want {
			t.Errorf("%v：有效期 %v 秒（要 %v）", c.args, span, c.want)
		}
		if stderr.Len() != 0 {
			t.Errorf("%v：stderr 不该有输出：%q", c.args, stderr.String())
		}
		if strings.Contains(token+stderr.String(), secret) {
			t.Error("输出里出现了密钥")
		}
	}

	noKey := filepath.Join(dir, "no-key.env")
	if err := os.WriteFile(noKey, []byte("ADMIN_GITCODE_LOGINS=alice\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	var stdout, stderr strings.Builder
	if code := run([]string{"smoke", "token", "--env", noKey}, &stdout, &stderr); code != 1 || stdout.Len() != 0 {
		t.Errorf("缺键：退出码 %d（要 1）；stdout=%q", code, stdout.String())
	}
	if want := "测试网关 env 缺少 JWT_SECRET\n"; stderr.String() != want {
		t.Errorf("缺键：stderr=%q（要 %q）", stderr.String(), want)
	}
}
