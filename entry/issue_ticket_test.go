package entry

// control issue-ticket 的契约：参数、租户、配置各自的退出码；票据只写进 --out 指的新文件，不进任何输出；
// 签不出、连不上库时各怎么说。签票据的入口换成桩，所以这一组不需要数据库。

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/credential"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/domain"
	"github.com/OpenHarmonyPCDeveloper/ohpcd/livesmoke"
)

// issueCall：桩收到的参数。
type issueCall struct {
	dbURL    string
	jwtKey   string
	tenantID string
	opts     livesmoke.TicketOptions
}

// stubIssueTicket：把签票据换成桩——记下参数，返回给定的错误，或者照 ticket 的样子签一张（次数、有效期、
// 工位组、限定的主机名按收到的参数填，与真的签票据那层一样）。测试结束后恢复。
func stubIssueTicket(t *testing.T, ticket *livesmoke.IssuedTicket, err error, calls *[]issueCall) {
	t.Helper()
	orig := issueTicket
	issueTicket = func(_ context.Context, dbURL string, cred *credential.Service, tenantID string,
		opts livesmoke.TicketOptions) (*livesmoke.IssuedTicket, error) {
		*calls = append(*calls, issueCall{dbURL: dbURL, jwtKey: cred.JWTSecret, tenantID: tenantID, opts: opts})
		if err != nil {
			return nil, err
		}
		issued := *ticket
		issued.MaxUses, issued.TTLMinutes, issued.Hostname, issued.GroupName = opts.MaxUses, opts.TTLMinutes, opts.Hostname, opts.Group
		return &issued, nil
	}
	t.Cleanup(func() { issueTicket = orig })
}

// setTicketEnv：能走到签票据那一步的最小环境（配置合法、租户给了）。
func setTicketEnv(t *testing.T) {
	t.Helper()
	setControlEnv(t)
	t.Setenv(ticketTenantEnv, "11111111-1111-4111-8111-111111111111")
}

// 用法错、租户没配：退出码 2；配置不对：4。三种情况都没有走到签票据。
func TestIssueTicketStopsBeforeIssuing(t *testing.T) {
	clearControlEnv(t)
	var calls []issueCall
	stubIssueTicket(t, nil, errors.New("不该走到签票据"), &calls)
	for _, c := range []struct {
		name    string
		prepare func(t *testing.T)
		flags   []string // --out 之外的参数；noOut 时连 --out 也不给
		noOut   bool
		code    int
		stderr  string
	}{
		{"没给 --out", func(t *testing.T) { setTicketEnv(t) }, nil, true, 2, "必须给 --out"},
		{"租户没配", func(t *testing.T) { setControlEnv(t) }, nil, false, 2, ticketTenantEnv + " 未设置"},
		{"配置不对", func(t *testing.T) { t.Setenv(ticketTenantEnv, "t") }, nil, false, 4, "  - db_url: Field required"},
		{"多余的参数", func(t *testing.T) { setTicketEnv(t) }, []string{"extra"}, false, 2, `多出来的参数 "extra"`},
		{"不认识的开关", func(t *testing.T) { setTicketEnv(t) }, []string{"--nope"}, false, 2, "flag provided but not defined"},
		{"--max-uses 不是整数", func(t *testing.T) { setTicketEnv(t) }, []string{"--max-uses", "n"}, false, 2, "parse error"},
		{"--owner 的用户不存在", func(t *testing.T) { setTicketEnv(t) }, []string{"--owner", "no-such-user-ohpcd"}, false, 2, "--owner no-such-user-ohpcd：找不到这个用户"},
	} {
		t.Run(c.name, func(t *testing.T) {
			c.prepare(t)
			args := []string{"control", "issue-ticket"}
			if !c.noOut {
				args = append(args, "--out", filepath.Join(t.TempDir(), "join.ticket"))
			}
			args = append(args, c.flags...)
			var stdout, stderr strings.Builder
			code := run(args, &stdout, &stderr)
			if code != c.code {
				t.Errorf("退出码 %d（要 %d）；stdout=%q stderr=%q", code, c.code, stdout.String(), stderr.String())
			}
			if !strings.Contains(stderr.String(), c.stderr) {
				t.Errorf("stderr 里没有 %q：stderr=%q", c.stderr, stderr.String())
			}
			if stdout.Len() != 0 {
				t.Errorf("stdout 不该有输出：%q", stdout.String())
			}
		})
	}
	// --out 指的文件已经有了：签票据之前就拒掉，原有内容不动
	setTicketEnv(t)
	dir := t.TempDir()
	taken := filepath.Join(dir, "join.ticket")
	if err := os.WriteFile(taken, []byte("old-ticket"), 0o600); err != nil {
		t.Fatal(err)
	}
	var stdout, stderr strings.Builder
	if code := run([]string{"control", "issue-ticket", "--out", taken}, &stdout, &stderr); code != 2 {
		t.Errorf("--out 已有：退出码 %d（要 2）；stderr=%q", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "已经有了，不覆盖") {
		t.Errorf("--out 已有：stderr=%q", stderr.String())
	}
	if raw, _ := os.ReadFile(taken); string(raw) != "old-ticket" {
		t.Errorf("--out 已有：原有文件被改写了：%q", raw)
	}
	if len(calls) != 0 {
		t.Errorf("不该走到签票据：调用 %d 次", len(calls))
	}
}

// 正常路径：票据明文只进新文件（内容就是明文，不带换行），stdout 只有不含明文的那一行；参数原样交给签票据的那一层。
func TestIssueTicketWritesTicketToANewFile(t *testing.T) {
	setTicketEnv(t)
	var calls []issueCall
	stubIssueTicket(t, &livesmoke.IssuedTicket{
		TicketID: "t-1", Secret: "unit-test-join-ticket-secret-0123456789",
		GroupName: "build", MaxUses: 3, TTLMinutes: 30,
	}, nil, &calls)
	out := filepath.Join(t.TempDir(), "runner", "sub", "join.ticket")

	var stdout, stderr strings.Builder
	code := run([]string{"control", "issue-ticket", "--out", out, "--max-uses", "3", "--ttl-minutes", "30",
		"--group", "build", "--note", "ops", "--hostname", "worker-a"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("退出码 %d（要 0）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatalf("票据文件没有写出来：%v", err)
	}
	if string(raw) != "unit-test-join-ticket-secret-0123456789" {
		t.Errorf("票据文件的内容不对：%q", raw)
	}
	want := "票据已写入 " + filepath.Clean(out) + "（max_uses=3，ttl=30 分钟，登记后进工位组 build，只限主机名 worker-a，ticket_id=t-1）\n"
	if stdout.String() != want {
		t.Errorf("stdout = %q；要 %q", stdout.String(), want)
	}
	if stderr.Len() != 0 {
		t.Errorf("stderr 不该有输出：%q", stderr.String())
	}
	if strings.Contains(stdout.String()+stderr.String(), "unit-test-join-ticket-secret-0123456789") {
		t.Error("票据明文出现在输出里")
	}
	if len(calls) != 1 {
		t.Fatalf("签票据调用 %d 次（要 1 次）", len(calls))
	}
	got := calls[0]
	if got.dbURL != testControlDBURL || got.jwtKey != testControlKey || got.tenantID != "11111111-1111-4111-8111-111111111111" {
		t.Errorf("连接库与租户没有按 control 子命令的配置传下去")
	}
	opts := got.opts
	host := "worker-a"
	if opts.MaxUses != 3 || opts.TTLMinutes != 30 || opts.Group != "build" || opts.Note != "ops" ||
		opts.Hostname == nil || *opts.Hostname != host || opts.Out != out {
		t.Errorf("传下去的参数不对：%+v", opts)
	}

	// 不给的选项取缺省值：主机名不限定（nil）、备注是命令名
	stdout.Reset()
	plain := filepath.Join(t.TempDir(), "plain.ticket")
	if code := run([]string{"control", "issue-ticket", "--out", plain}, &stdout, &stderr); code != 0 {
		t.Fatalf("不带可选项：退出码 %d；stderr=%q", code, stderr.String())
	}
	opts = calls[len(calls)-1].opts
	if opts.MaxUses != 1 || opts.TTLMinutes != 60 || opts.Group != "" || opts.Hostname != nil ||
		opts.Note != "ohpcd-scheduler control issue-ticket" {
		t.Errorf("缺省值不对：%+v", opts)
	}
	if want := "票据已写入 " + filepath.Clean(plain) + "（max_uses=1，ttl=60 分钟，登记后进租户的默认组，主机名不限，ticket_id=t-1）\n"; stdout.String() != want {
		t.Errorf("stdout = %q；要 %q", stdout.String(), want)
	}
	// --hostname 给了空串：照样交给服务层去拒（与 Python 版相同），不当成没给
	if code := run([]string{"control", "issue-ticket", "--out", filepath.Join(t.TempDir(), "h.ticket"), "--hostname", ""}, &stdout, &stderr); code != 0 {
		t.Fatalf("--hostname 空串：退出码 %d；stderr=%q", code, stderr.String())
	}
	if last := calls[len(calls)-1].opts; last.Hostname == nil || *last.Hostname != "" {
		t.Errorf("--hostname 空串被当成了没给：%+v", last)
	}
}

// 连不上库是 4（只报粗分类，不带地址）；签不出（组不存在、参数不合法）是 2；别的错误是 1。都不写文件。
func TestIssueTicketFailures(t *testing.T) {
	setTicketEnv(t)
	unreachable := errors.New("dial tcp 10.0.0.9:5432: connect: connection refused")
	for _, c := range []struct {
		name   string
		err    error
		code   int
		stderr string
	}{
		{"连不上库", &livesmoke.DBOpenError{Err: unreachable}, 4, "ohpcd-scheduler: 连不上数据库\n"},
		{"工位组不存在", domain.NotFound("worker group not found: build"), 2, "签发失败：worker group not found: build\n"},
		{"参数不合法", domain.Validation("max_uses 必须是 >= 1 的整数"), 2, "签发失败：max_uses 必须是 >= 1 的整数\n"},
		{"别的错误", errors.New("boom"), 1, "ohpcd-scheduler: 签发票据出错: boom\n"},
	} {
		t.Run(c.name, func(t *testing.T) {
			var calls []issueCall
			stubIssueTicket(t, nil, c.err, &calls)
			out := filepath.Join(t.TempDir(), "join.ticket")
			var stdout, stderr strings.Builder
			code := run([]string{"control", "issue-ticket", "--out", out}, &stdout, &stderr)
			if code != c.code {
				t.Errorf("退出码 %d（要 %d）；stderr=%q", code, c.code, stderr.String())
			}
			if stderr.String() != c.stderr {
				t.Errorf("stderr = %q；要 %q", stderr.String(), c.stderr)
			}
			if strings.Contains(stderr.String(), "10.0.0.9") {
				t.Error("报错里带着数据库的地址")
			}
			if stdout.Len() != 0 {
				t.Errorf("stdout 不该有输出：%q", stdout.String())
			}
			if _, err := os.Stat(out); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("签不出票据时不该写文件：%v", err)
			}
		})
	}
}

// 票签出来了却写不进文件（写之前那个位置上有了东西）：退出码 1，报错里带着 ticket_id，原有文件不动。
func TestIssueTicketReportFileItCouldNotWrite(t *testing.T) {
	setTicketEnv(t)
	dir := t.TempDir()
	out := filepath.Join(dir, "join.ticket")
	var calls []issueCall
	stubIssueTicket(t, &livesmoke.IssuedTicket{TicketID: "t-9", Secret: "unit-test-join-ticket-secret-9876", MaxUses: 1, TTLMinutes: 60},
		nil, &calls)
	// 桩在「签票据」的时候把 --out 的位置占上，模拟预检之后、写之前有人建了这个文件
	orig := issueTicket
	issueTicket = func(ctx context.Context, dbURL string, cred *credential.Service, tenantID string,
		opts livesmoke.TicketOptions) (*livesmoke.IssuedTicket, error) {
		if err := os.WriteFile(out, []byte("theirs"), 0o600); err != nil {
			return nil, err
		}
		return orig(ctx, dbURL, cred, tenantID, opts)
	}

	var stdout, stderr strings.Builder
	code := run([]string{"control", "issue-ticket", "--out", out}, &stdout, &stderr)
	if code != 1 {
		t.Fatalf("退出码 %d（要 1）；stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if !strings.Contains(stderr.String(), "票据没有写入") || !strings.Contains(stderr.String(), "ticket_id=t-9") {
		t.Errorf("stderr 里没有说明票据没写入与 ticket_id：stderr=%q", stderr.String())
	}
	if strings.Contains(stdout.String()+stderr.String(), "unit-test-join-ticket-secret-9876") {
		t.Error("票据明文出现在输出里")
	}
	if raw, _ := os.ReadFile(out); string(raw) != "theirs" {
		t.Errorf("别人建的那个文件被改写了：%q", raw)
	}
}

// control 子命令的用法里列着 issue-ticket；整份用法里列着 smoke。
func TestUsageListsOperationalCommands(t *testing.T) {
	var stdout, stderr strings.Builder
	if code := run([]string{"control", "--nope"}, &stdout, &stderr); code != 2 {
		t.Fatalf("退出码 %d（要 2）", code)
	}
	for _, want := range []string{"用法：ohpcd-scheduler control [--check | --migrate]", "ohpcd-scheduler control issue-ticket --out 文件"} {
		if !strings.Contains(stderr.String(), want) {
			t.Errorf("control 的用法里没有 %q：%q", want, stderr.String())
		}
	}
	var buf strings.Builder
	usage(&buf)
	for _, want := range []string{"ohpcd-scheduler smoke <control | ingress | simulate | token>", "control issue-ticket --out 文件"} {
		if !strings.Contains(buf.String(), want) {
			t.Errorf("整份用法里没有 %q", want)
		}
	}
}
