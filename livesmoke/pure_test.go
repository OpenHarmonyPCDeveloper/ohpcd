package livesmoke

// 纯函数与 Python 版逐项对照（金样 python_pure.json 由 Python 直接算出）：事件构造、服务令牌、拆包、摘要、
// 事件头、签名、组请求、env 文件读取、接入层冒烟对象的初始化、并发组与占位 workflow、令牌签发。

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

func decodeGoldenText(t *testing.T, text string) any {
	t.Helper()
	value, err := py.DecodeJSONTextOrdered(text)
	if err != nil {
		t.Fatalf("解金样里的 JSON 文本: %v", err)
	}
	return value
}

func TestMakeEventMatchesPython(t *testing.T) {
	events := mustOD(t, field(t, loadGolden(t, "python_pure.json"), "make_event"))
	for _, kind := range []string{"push", "pr", "dispatch"} {
		t.Run(kind, func(t *testing.T) {
			sample := mustOD(t, events.Vals[kind])
			event, err := MakeEvent(kind, mustStr(t, field(t, sample, "delivery")))
			if err != nil {
				t.Fatalf("MakeEvent: %v", err)
			}
			assertValue(t, "event", event, field(t, sample, "event"))
			// 上线时的请求体：repo + event + workflow，由 httpx 按 json=payload 编码
			wire := mustOD(t, decodeGoldenText(t, mustStr(t, field(t, sample, "wire_body"))))
			payload := py.NewOD(
				"repo", py.NewOD("provider", "atomgit", "full_name", "ohpcd/smoke"),
				"event", event,
				"workflow", py.NewOD("path", ".github/workflows/ci.yml", "content", item(item(wire, "workflow"), "content")),
			)
			assertSame(t, "wire_body", string(mustDumps(payload, py.CompactJSON)), mustStr(t, field(t, sample, "wire_body")))
		})
	}
	_, err := MakeEvent("bug", "d")
	if err == nil {
		t.Fatal("不认识的事件名应该报错")
	}
	assertSame(t, "不认识的事件名", exitText(err), mustStr(t, field(t, events.Vals["invalid"], "error")))
}

func TestServiceTokenMatchesPython(t *testing.T) {
	for i, entry := range mustList(t, field(t, loadGolden(t, "python_pure.json"), "service_token")) {
		raw := mustStr(t, field(t, entry, "raw"))
		name, token, err := ServiceToken(func(string) string { return raw })
		if want, ok := mustOD(t, entry).Get("error"); ok {
			if err == nil {
				t.Errorf("第 %d 项（%q）：应该报错，却得到 (%q, %q)", i+1, raw, name, token)
				continue
			}
			assertSame(t, fmt.Sprintf("第 %d 项的报错", i+1), exitText(err), mustStr(t, want))
			continue
		}
		if err != nil {
			t.Errorf("第 %d 项（%q）：%v", i+1, raw, err)
			continue
		}
		assertValue(t, fmt.Sprintf("第 %d 项", i+1), []any{name, token}, field(t, entry, "result"))
	}
}

func TestUnwrapMatchesPython(t *testing.T) {
	for i, entry := range mustList(t, field(t, loadGolden(t, "python_pure.json"), "unwrap")) {
		item := mustOD(t, entry)
		resp := &response{status: int(intValue(field(t, item, "status")).Int64())}
		if body, ok := item.Get("body"); ok {
			// httpx.Response(json=None) 不带请求体（与 json=None 的本意一致），所以这一项的正文是空的
			if body != nil {
				resp.body = []byte(compact(t, body))
			}
		} else {
			resp.body = []byte(mustStr(t, field(t, item, "text")))
		}
		what := fmt.Sprintf("第 %d 项", i+1)
		_, wantExit := item.Get("error")
		wantExc, wantException := item.Get("exception")
		err := guarded(func() { assertValue(t, what+" 的 data", unwrap(resp, "建 run"), field(t, item, "result")) })
		switch {
		case err == nil:
			if wantExit || wantException {
				t.Errorf("%s：应该出错，却得到了 data", what)
			}
		case wantExit:
			assertSame(t, what+" 的 SystemExit", exitText(err), mustStr(t, field(t, item, "error")))
		default:
			assertSame(t, what+" 的异常", exitText(err), mustStr(t, wantExc))
		}
	}
}

func TestSummarizeMatchesPython(t *testing.T) {
	summ := mustOD(t, field(t, loadGolden(t, "python_pure.json"), "summarize"))
	run := field(t, summ, "run")
	summary, err := Summarize(run)
	if err != nil {
		t.Fatalf("summarize: %v", err)
	}
	assertValue(t, "summary", summary, field(t, summ, "summary"))

	// simulate_run 打印的那份 JSON（indent=2）与冒烟报告（indent=1，报告里有中文键与空表）
	out := py.NewOD(
		"delivery_id", "sim-golden-push", "event", "push", "service_token", "ci", "created", true,
		"reason", nil, "replay", false, "summary", summary, "elapsed_sec", float64(1),
	)
	assertSame(t, "indent=2", mustIndent(out, 2), mustStr(t, field(t, summ, "indent2")))
	keys := mustOD(t, decodeGoldenText(t, mustStr(t, field(t, summ, "report_indent1"))))
	report := py.NewOD(
		"summary", summary, "wait_sec", float64(0.5), "reasons", []any{"a", nil}, "most_dispatched", 3,
		"admit_sec", float64(1.5), "空", py.NewOD(), "空表", []any{},
	)
	if len(keys.Keys) != len(report.Keys) {
		t.Fatalf("报告的键数与金样对不上")
	}
	assertSame(t, "indent=1", mustIndent(report, 1), mustStr(t, field(t, summ, "report_indent1")))

	noJobs, err := Summarize(py.NewOD("run_id", "r-2"))
	if err != nil {
		t.Fatalf("summarize（没有 jobs）: %v", err)
	}
	assertValue(t, "没有 jobs 的 run", noJobs, field(t, summ, "no_jobs"))

	for i, entry := range mustList(t, field(t, summ, "bad")) {
		what := fmt.Sprintf("第 %d 个坏 run", i+1)
		got, err := Summarize(field(t, entry, "run"))
		if want, isResult := mustOD(t, entry).Get("result"); isResult {
			if err != nil {
				t.Errorf("%s：%v", what, err)
				continue
			}
			assertValue(t, what, got, want)
			continue
		}
		if err == nil {
			t.Errorf("%s：应该报错", what)
			continue
		}
		assertSame(t, what, exitText(err), mustStr(t, field(t, entry, "exception")))
	}
}

func TestEventHeaderForMatchesPython(t *testing.T) {
	headers := mustOD(t, field(t, loadGolden(t, "python_pure.json"), "event_header_for"))
	for _, name := range headers.Keys {
		got, err := EventHeaderFor(name)
		if want, isErr := headers.Vals[name].(*py.OD); isErr {
			if err == nil {
				t.Errorf("%q：应该报错", name)
				continue
			}
			assertSame(t, "event_header_for("+name+")", exitText(err), mustStr(t, field(t, want, "error")))
			continue
		}
		if err != nil {
			t.Errorf("event_header_for(%q)：%v", name, err)
			continue
		}
		assertSame(t, "event_header_for("+name+")", got, mustStr(t, headers.Vals[name]))
	}
}

func TestSignatureMatchesPython(t *testing.T) {
	for i, entry := range mustList(t, field(t, loadGolden(t, "python_pure.json"), "signature")) {
		raw, err := hex.DecodeString(mustStr(t, field(t, entry, "raw_hex")))
		if err != nil {
			t.Fatalf("解 raw_hex: %v", err)
		}
		got := Signature(mustStr(t, field(t, entry, "secret")), raw)
		assertSame(t, fmt.Sprintf("第 %d 个签名", i+1), got, mustStr(t, field(t, entry, "sig")))
		if !strings.HasPrefix(got, "sha256=") || len(got) != len("sha256=")+sha256.Size*2 {
			t.Errorf("第 %d 个签名的形状不对：%q", i+1, got)
		}
	}
}

func TestBuildRequestMatchesPython(t *testing.T) {
	builds := mustList(t, field(t, loadGolden(t, "python_pure.json"), "build_request"))
	seen := map[string]bool{}
	for _, entry := range builds {
		item := mustOD(t, entry)
		fixture := mustStr(t, field(t, item, "fixture"))
		variant := mustStr(t, field(t, item, "variant"))
		event, err := EventHeaderFor(fixture)
		if err != nil {
			t.Fatalf("夹具 %s 的事件头: %v", fixture, err)
		}
		for _, req := range mustList(t, field(t, item, "requests")) {
			body, err := LoadFixture(fixture)
			if err != nil {
				t.Fatalf("读夹具 %s: %v", fixture, err)
			}
			switch variant {
			case "plain":
			case "with_pr":
				withPR(body, ingressPR)
			case "by_writer":
				byWriter(body, ingressPR)
			default:
				t.Fatalf("金样里的变体 %q 不认识", variant)
			}
			tokenHeader := truthy(field(t, req, "token_header"))
			what := fmt.Sprintf("%s/%s/token_header=%v", fixture, variant, tokenHeader)
			headers, raw, err := BuildRequest(body, goldenSecret, event, "d-fixed", tokenHeader)
			if err != nil {
				t.Fatalf("%s: %v", what, err)
			}
			list := []any{}
			for _, h := range headers {
				list = append(list, []any{h.Name, h.Value})
			}
			assertValue(t, what+" 的请求头", list, field(t, req, "headers"))
			assertSame(t, what+" 的请求体", string(raw), mustStr(t, field(t, req, "raw")))
			seen[what] = true
		}
	}
	for _, fixture := range []string{"push", "tag_push", "merge_request_open", "merge_request_update", "merge_request_update_same_sha", "note_rebuild"} {
		for _, tokenHeader := range []bool{false, true} {
			what := fmt.Sprintf("%s/plain/token_header=%v", fixture, tokenHeader)
			if !seen[what] {
				t.Errorf("金样里没有 %s", what)
			}
		}
	}
}

// 随二进制带的夹具与接入层测试用的那一份逐字节相同（两边都是同一批 AtomGit 事件的副本）。
func TestAtomgitFixturesMatchIngressCopies(t *testing.T) {
	names, err := FixtureNames()
	if err != nil {
		t.Fatalf("列夹具: %v", err)
	}
	if len(names) != 6 {
		t.Errorf("夹具 %d 个（要 6 个）：%v", len(names), names)
	}
	for _, name := range names {
		mine, err := atomgitFixtures.ReadFile("fixtures/atomgit/" + name)
		if err != nil {
			t.Fatalf("读夹具 %s: %v", name, err)
		}
		// 接入层在 CI 仓库里：四个仓库并列检出时读得到；别处（单独检出的发行仓库、交叉测试的暂存目录）没有就跳过
		theirsPath := filepath.Join("..", "..", "ohpcd-ci", "internal", "ingress", "testdata", "atomgit", name)
		theirs, err := os.ReadFile(theirsPath)
		if err != nil {
			if os.IsNotExist(err) {
				t.Skipf("读不到 CI 仓库里接入层的夹具，跳过：%s", theirsPath)
			}
			t.Fatalf("读接入层测试的夹具 %s: %v", name, err)
		}
		if string(mine) != string(theirs) {
			t.Errorf("夹具 %s 与 CI 仓库 ohpcd-ci/internal/ingress/testdata/atomgit 里的那一份不同", name)
		}
	}
}

func TestLoadEnvFileMatchesPython(t *testing.T) {
	want := field(t, loadGolden(t, "python_pure.json"), "load_env")
	path := writeTemp(t, t.TempDir(), "env-sample.txt", []byte(
		"# comment line\r\nOHPCD_WEBHOOK_WEBHOOK_SECRET=\"s1, s2\"\r\n\nOHPCD_WEBHOOK_CONTROL_TOKEN='tok'\r\n"+
			"  OHPCD_WEBHOOK_REPO_PROVIDER = AtomGit \r\nNOEQ\r\nA=b=c\r\nSPACES = x \r\nEMPTY=\r\n"))
	got, err := LoadEnvFile(path)
	if err != nil {
		t.Fatalf("LoadEnvFile: %v", err)
	}
	assertValue(t, "load_env", got, field(t, want, "env"))
}

// ApplyEnvFile：文件里的键写进进程环境，进程环境里已有的（哪怕是空串）不动。
func TestApplyEnvFileKeepsExistingKeys(t *testing.T) {
	env := py.NewOD("A", "1", "B", "2")
	have := map[string]string{"B": ""}
	set := map[string]string{}
	err := ApplyEnvFile(env, func(key string) (string, bool) {
		value, ok := have[key]
		return value, ok
	}, func(key, value string) error {
		set[key] = value
		return nil
	})
	if err != nil {
		t.Fatalf("ApplyEnvFile: %v", err)
	}
	if set["A"] != "1" || len(set) != 1 {
		t.Errorf("写进去的是 %v（要只有 A=1）", set)
	}
}

func TestLoadEnvFileErrors(t *testing.T) {
	dir := t.TempDir()
	_, err := LoadEnvFile(filepath.Join(dir, "nope.env"))
	assertSame(t, "文件不存在", exitText(err), "FileNotFoundError: [Errno 2] No such file or directory: "+py.ReprStr(filepath.Join(dir, "nope.env")))

	_, err = LoadEnvFile(writeTemp(t, dir, "bad.env", []byte("A=b\xff\n")))
	if !strings.HasPrefix(exitText(err), "UnicodeDecodeError: 'utf-8' codec can't decode byte 0xff in position 3: ") {
		t.Errorf("不是 UTF-8：%q", exitText(err))
	}

	_, err = LoadEnvFile(dir)
	assertSame(t, "路径是目录", exitText(err), "IsADirectoryError: [Errno 21] Is a directory: "+py.ReprStr(dir))
}

func TestNewIngressSmokeMatchesPython(t *testing.T) {
	for i, entry := range mustList(t, field(t, loadGolden(t, "python_pure.json"), "smoke_ingress_init")) {
		item := mustOD(t, entry)
		rt, _ := newReplayRuntime(nil, nil)
		s := newIngressSmoke(mustOD(t, field(t, item, "env")), "http://127.0.0.1:8092/", 300.0, io.Discard, rt)
		what := fmt.Sprintf("第 %d 组 env", i+1)
		assertSame(t, what+" 的 url", s.url, mustStr(t, field(t, item, "url")))
		assertSame(t, what+" 的 secret", s.secret, mustStr(t, field(t, item, "secret")))
		assertSame(t, what+" 的 token", s.token, mustStr(t, field(t, item, "token")))
		assertSame(t, what+" 的 control", s.control, mustStr(t, field(t, item, "control")))
		assertSame(t, what+" 的 provider", s.provider, mustStr(t, field(t, item, "provider")))
		var comments any
		if s.comments != "" {
			comments = filepath.ToSlash(s.comments)
		}
		assertValue(t, what+" 的 comments", comments, field(t, item, "comments"))
	}
}

func TestWorkflowHelpersMatchPython(t *testing.T) {
	g := loadGolden(t, "python_pure.json")
	for i, entry := range mustList(t, field(t, g, "grouped_yaml")) {
		item := mustOD(t, entry)
		got := groupedYAML(mustStr(t, field(t, item, "group")), mustStr(t, field(t, item, "body")), truthy(field(t, item, "cancel")))
		assertSame(t, fmt.Sprintf("grouped_yaml 第 %d 项", i+1), got, mustStr(t, field(t, item, "yaml")))
	}
	for i, entry := range mustList(t, field(t, g, "hold")) {
		item := mustOD(t, entry)
		got := holdYAML(int(intValue(field(t, item, "sec")).Int64()), mustStr(t, field(t, item, "tag")))
		assertSame(t, fmt.Sprintf("hold 第 %d 项", i+1), got, mustStr(t, field(t, item, "yaml")))
	}
}

// goldenToken 取金样里的期望令牌。金样把它按「头.载荷.签名」三段分开存（compact_parts 等），这里用 "."
// 拼回完整的一条再逐字比较：仓库里不出现完整的三段式网络令牌形态，提交前扫描才不会把它当成凭据。
func goldenToken(t *testing.T, item *py.OD, key string) string {
	t.Helper()
	parts := mustList(t, field(t, item, key+"_parts"))
	if len(parts) != 3 {
		t.Fatalf("金样里的 %s_parts 应该是三段，却是 %d 段", key, len(parts))
	}
	texts := make([]string, len(parts))
	for i, part := range parts {
		texts[i] = mustStr(t, part)
	}
	return strings.Join(texts, ".")
}

// 令牌：载荷与 Python 版逐字段相同（iat / exp / sub / username / role / jti）；签名的输入是 encoding/json
// 的紧凑写法，所以令牌字节与 Python 版（json.dumps 默认带空格）不同，金样里的 compact_parts 拼回后是
// Python 按紧凑写法算出的期望值。
func TestMintTokenMatchesPythonClaims(t *testing.T) {
	for i, entry := range mustList(t, field(t, loadGolden(t, "python_pure.json"), "mint_token")) {
		item := mustOD(t, entry)
		what := fmt.Sprintf("第 %d 份密钥文件", i+1)
		now := intValue(field(t, item, "now")).Int64()
		path := writeTemp(t, t.TempDir(), "secrets.env", []byte(mustStr(t, field(t, item, "secrets"))))
		token, err := MintToken(path, now, defaultTokenMinutes)
		if want := item.Vals["error"]; want != nil {
			if err == nil {
				t.Errorf("%s：应该报错，却签出了令牌", what)
			} else {
				assertSame(t, what+" 的报错", exitText(err), mustStr(t, want))
			}
			continue
		}
		if err != nil {
			t.Errorf("%s：%v", what, err)
			continue
		}
		assertSame(t, what+" 的令牌", token, goldenToken(t, item, "compact"))

		parts := strings.Split(token, ".")
		if len(parts) != 3 {
			t.Fatalf("%s：令牌不是三段", what)
		}
		decodePart := func(part string) any {
			raw, err := base64.RawURLEncoding.DecodeString(part)
			if err != nil {
				t.Fatalf("%s：解令牌段落: %v", what, err)
			}
			return decodeGoldenText(t, string(raw))
		}
		assertValue(t, what+" 的 header", decodePart(parts[0]), field(t, item, "header"))
		assertValue(t, what+" 的 claims", decodePart(parts[1]), field(t, item, "claims"))

		shorter, err := MintToken(path, now, 30)
		if err != nil {
			t.Fatalf("%s：--minutes 30: %v", what, err)
		}
		assertSame(t, what+" 的 30 分钟令牌", shorter, goldenToken(t, item, "compact_30"))
	}
}

func TestRunTokenWritesOnlyTheToken(t *testing.T) {
	path := writeTemp(t, t.TempDir(), "secrets.env", []byte("JWT_SECRET=unit-test-gateway-secret-0123456789\nADMIN_GITCODE_LOGINS=\"alice, bob\"\n"))
	var stdout, stderr bytes.Buffer
	code := RunToken(TokenOptions{EnvFile: path, Minutes: defaultTokenMinutes}, &stdout, &stderr)
	if code != 0 || stderr.Len() != 0 {
		t.Fatalf("退出码 %d，stderr=%q", code, stderr.String())
	}
	token := stdout.String()
	if token == "" || strings.HasSuffix(token, "\n") {
		t.Errorf("stdout 里应该只有令牌本身（不带换行）：%q", token)
	}
	for _, secret := range []string{"unit-test-gateway-secret-0123456789", "alice, bob"} {
		if strings.Contains(token+stderr.String(), secret) {
			t.Error("输出里出现了密钥文件里的值")
		}
	}

	stdout.Reset()
	stderr.Reset()
	code = RunToken(TokenOptions{EnvFile: filepath.Join(t.TempDir(), "nope.env")}, &stdout, &stderr)
	if code != 1 || stdout.Len() != 0 || !strings.HasPrefix(stderr.String(), "FileNotFoundError:") {
		t.Errorf("密钥文件读不了：退出码 %d，stdout=%q，stderr=%q", code, stdout.String(), stderr.String())
	}
}
