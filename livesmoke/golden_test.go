package livesmoke

// 金样回放的公用部分。金样由 Python 脚本在固定的时钟、固定的随机数下跑出来（testdata/*.json），
// 测试用同样的假时钟、假随机数把同一段流程再跑一遍，逐项对照输出、退出码与发出的请求。

import (
	"crypto/sha256"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

// loadGolden 读 testdata/<name>，保持键的先后顺序。
func loadGolden(t *testing.T, name string) any {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		if os.IsNotExist(err) {
			t.Skipf("金样没有随公开仓导出，跳过：testdata/%s", name)
		}
		t.Fatalf("读金样 %s: %v", name, err)
	}
	value, err := py.DecodeJSONOrdered(raw)
	if err != nil {
		t.Fatalf("解金样 %s: %v", name, err)
	}
	return value
}

// mustOD / mustList / mustStr 是金样字段的取法：类型不对直接算测试写错了。
func mustOD(t *testing.T, value any) *py.OD {
	t.Helper()
	dict, ok := value.(*py.OD)
	if !ok {
		t.Fatalf("金样里这一项不是对象，而是 %s", typeName(value))
	}
	return dict
}

func mustList(t *testing.T, value any) []any {
	t.Helper()
	list, ok := value.([]any)
	if !ok {
		t.Fatalf("金样里这一项不是数组，而是 %s", typeName(value))
	}
	return list
}

func mustStr(t *testing.T, value any) string {
	t.Helper()
	text, ok := value.(string)
	if !ok {
		t.Fatalf("金样里这一项不是字符串，而是 %s", typeName(value))
	}
	return text
}

func field(t *testing.T, dict any, key string) any {
	t.Helper()
	return item(mustOD(t, dict), key)
}

// compact 是对照用的规范化写法：键按插入顺序、不留空白。
func compact(t *testing.T, value any) string {
	t.Helper()
	text, err := py.DumpsSeps(value, py.CompactJSON)
	if err != nil {
		t.Fatalf("序列化: %v", err)
	}
	return text
}

// assertSame 对照两段文本：不一样时报出第一处不同的位置。两边都按 %+q 转成纯 ASCII 再打印
// （只打印不同处前后的一小段），失败信息里不会出现别的字符。
func assertSame(t *testing.T, what, got, want string) {
	t.Helper()
	if got == want {
		return
	}
	i := 0
	for i < len(got) && i < len(want) && got[i] == want[i] {
		i++
	}
	t.Errorf("%s 与金样不同：Go %d 字节，金样 %d 字节，第 %d 个字节起不同\n  Go：  %+q\n  金样：%+q",
		what, len(got), len(want), i, window(got, i), window(want, i))
}

// window 取第 at 个字节前后各 120 字节（按字符边界切）。
func window(text string, at int) string {
	start, end := at-120, at+120
	if start < 0 {
		start = 0
	}
	if end > len(text) {
		end = len(text)
	}
	for start < len(text) && !utf8.RuneStart(text[start]) {
		start++
	}
	for end < len(text) && !utf8.RuneStart(text[end]) {
		end++
	}
	return text[start:end]
}

// assertValue 对照一个值（按 compact 的写法比）。
func assertValue(t *testing.T, what string, got, want any) {
	t.Helper()
	assertSame(t, what, compact(t, got), compact(t, want))
}

// ── 假时钟、假随机数（与生成金样时的取法相同） ──

const (
	goldenClockStart = 1_700_000_000.0
	goldenSecret     = "test-secret"
	goldenTokens     = "ci:unit-token-0"
	goldenBaseURL    = "http://control.invalid"
)

// newReplayRuntime：time.time() 不走，time.sleep() 推进时钟；uuid4().hex 是 1、2、3… 的 32 位十六进制。
func newReplayRuntime(env map[string]string, newHTTP func() *http.Client) (*runtime, *float64) {
	now := goldenClockStart
	n := 0
	return &runtime{
		clock:   func() float64 { return now },
		wall:    func() time.Time { return time.Unix(1_700_000_000, 0) },
		sleep:   func(sec float64) { now += sec },
		newHex:  func() string { n++; return fmt.Sprintf("%032x", n) },
		getenv:  func(name string) string { return env[name] },
		newHTTP: newHTTP,
	}, &now
}

// ── httpx 的替身：按 (方法, 路径) 依次给出金样 script 里的应答，记下每个请求 ──

type scriptedResponse struct {
	method, path string // "*" = 任意（兜底的那一条）
	status       int
	body         string
	header       http.Header
	keep         bool // 用过不删：对每个请求都答这一条
}

// replayServer 实现 http.RoundTripper。金样 script 里没写的请求答 599（与生成金样时相同）。
type replayServer struct {
	script []scriptedResponse
	log    []any
}

func newReplayServer(t *testing.T, script any) *replayServer {
	t.Helper()
	rs := &replayServer{}
	for _, entry := range mustList(t, script) {
		r := scriptedResponse{
			method: mustStr(t, field(t, entry, "method")),
			path:   mustStr(t, field(t, entry, "path")),
			status: int(intValue(field(t, entry, "status")).Int64()),
			keep:   truthy(mustOD(t, entry).Vals["keep"]),
		}
		if body, ok := mustOD(t, entry).Get("json"); ok {
			r.body = compact(t, body)
		} else if text, ok := mustOD(t, entry).Get("text"); ok {
			r.body = mustStr(t, text)
		}
		if headers, ok := mustOD(t, entry).Get("headers"); ok && headers != nil {
			r.header = http.Header{}
			for _, k := range mustOD(t, headers).Keys {
				r.header.Set(k, pyStr(mustOD(t, headers).Vals[k]))
			}
		}
		rs.script = append(rs.script, r)
	}
	return rs
}

func (rs *replayServer) RoundTrip(req *http.Request) (*http.Response, error) {
	var body any
	entry := py.NewOD("method", req.Method, "path", req.URL.Path, "query", req.URL.RawQuery, "headers", sortedHeaders(req), "body", nil)
	if req.Body != nil {
		raw, err := io.ReadAll(req.Body)
		if err != nil {
			return nil, err
		}
		body = string(raw)
		entry.Set("body", body)
		entry.Set("body_sha256", sha256Hex(raw))
		entry.Set("body_len", len(raw))
	}
	rs.log = append(rs.log, entry)
	for i, r := range rs.script {
		if (r.method == req.Method || r.method == "*") && (r.path == req.URL.Path || r.path == "*") {
			if !r.keep {
				rs.script = append(rs.script[:i], rs.script[i+1:]...)
			}
			return &http.Response{
				StatusCode: r.status, Header: r.header, Request: req,
				Body: io.NopCloser(strings.NewReader(r.body)),
			}, nil
		}
	}
	return &http.Response{
		StatusCode: 599, Header: http.Header{}, Request: req,
		Body: io.NopCloser(strings.NewReader("no scripted response")),
	}, nil
}

// sortedHeaders 是请求头的 [[名, 值]]，按名字排好序（net/http 里请求头是一张表，没有先后顺序可对）。
func sortedHeaders(req *http.Request) []any {
	names := make([]string, 0, len(req.Header))
	for name := range req.Header {
		names = append(names, name)
	}
	sort.Strings(names)
	out := make([]any, 0, len(names))
	for _, name := range names {
		out = append(out, []any{name, req.Header.Get(name)})
	}
	return out
}

// assertRequests 对照发出的请求（数量、方法、路径、查询串、请求头、请求体）。金样只留了前面一段请求时
// （total 不为 nil）对照这一段与总数；请求体太长时金样只记摘要与长度。
func assertRequests(t *testing.T, got []any, want any, total any) {
	t.Helper()
	wanted := mustList(t, want)
	if total == nil && len(got) != len(wanted) {
		t.Errorf("发出的请求 %d 个，金样 %d 个", len(got), len(wanted))
	}
	if total != nil {
		assertValue(t, "请求总数", len(got), total)
	}
	for i := len(wanted); i < len(got); i++ {
		t.Errorf("多出来的请求：%s", compact(t, got[i]))
	}
	for i := len(got); i < len(wanted); i++ {
		t.Errorf("少发的请求：%s", compact(t, wanted[i]))
	}
	for i := 0; i < len(got) && i < len(wanted); i++ {
		g, w := mustOD(t, got[i]), mustOD(t, wanted[i])
		keys := []string{"method", "path", "query", "body"}
		if _, digested := w.Get("body_sha256"); digested {
			keys = []string{"method", "path", "query", "body_sha256", "body_len"}
		}
		for _, k := range keys {
			assertValue(t, fmt.Sprintf("第 %d 个请求的 %s", i+1, k), g.Vals[k], w.Vals[k])
		}
		assertValue(t, fmt.Sprintf("第 %d 个请求的 headers", i+1), g.Vals["headers"], sortHeaderList(t, field(t, w, "headers")))
	}
}

// sortHeaderList 把金样里的 [[名, 值]] 按名字排序，好与 sortedHeaders 比。
func sortHeaderList(t *testing.T, value any) []any {
	t.Helper()
	if value == nil {
		return nil
	}
	rows := append([]any{}, mustList(t, value)...)
	sort.SliceStable(rows, func(i, j int) bool {
		return mustStr(t, mustList(t, rows[i])[0]) < mustStr(t, mustList(t, rows[j])[0])
	})
	return rows
}

// ── 原冒烟脚本的 http() 与 inject_webhook.send() 的替身 ──

// ingressServer 按「方法 路径?查询串」依次给出应答，记下每个请求；记法与金样 requests[] 相同。
type ingressServer struct {
	t      *testing.T
	script []any
	log    []any
	hosts  map[string]string // 主机名 → 金样里的代称
}

func newIngressServer(t *testing.T, script any, hosts map[string]string) *ingressServer {
	t.Helper()
	return &ingressServer{t: t, script: append([]any{}, mustList(t, script)...), hosts: hosts}
}

func (is *ingressServer) call(method, target string, body []byte, headers []header) (int, string, error) {
	u, err := url.Parse(target)
	if err != nil {
		return 0, "", err
	}
	key := method + " " + u.Path
	if u.RawQuery != "" {
		key += "?" + u.RawQuery
	}
	to := u.Host
	if name, ok := is.hosts[u.Host]; ok {
		to = name
	}
	hdrs := make([]any, 0, len(headers))
	for _, h := range headers {
		hdrs = append(hdrs, []any{h.Name, h.Value})
	}
	row := py.NewOD("to", to, "key", key, "headers", hdrs, "body", nil, "body_sha256", nil, "body_len", nil)
	if body != nil {
		text := decodeReplace(body)
		if py.Len(text) <= 400 {
			row.Set("body", text)
		}
		row.Set("body_sha256", sha256Hex(body))
		row.Set("body_len", len(body))
	}
	is.log = append(is.log, row)
	for i, entry := range is.script {
		if pyStr(field(is.t, entry, "key")) == key {
			is.script = append(is.script[:i], is.script[i+1:]...)
			if value, ok := mustOD(is.t, entry).Get("json"); ok {
				return int(intValue(field(is.t, entry, "status")).Int64()), string(mustDumps(value, py.SpacedJSON)), nil
			}
			return int(intValue(field(is.t, entry, "status")).Int64()), mustStr(is.t, field(is.t, entry, "text")), nil
		}
	}
	return 599, "no scripted response", nil
}

func (is *ingressServer) doer() httpDoer {
	return func(method, target string, body []byte, headers []header) (int, string, error) {
		return is.call(method, target, body, headers)
	}
}

// ingressTag / ingressPR / ingressWrongSecret 与生成金样时的批次标签、PR 号、「密钥不对」那一项用的密钥相同
// （正式运行时这个密钥由构造函数按投递前缀拼出来）。
const (
	ingressTag         = "smoke-123456"
	ingressPR          = 424242
	ingressWrongSecret = "another-secret-that-is-not-configured"
)

// newGoldenIngressSmoke 按生成金样时的配置建冒烟对象：env 是接入层的四（五）个键，comments 是评论日志的内容
// （空串 = 不配本地仓库根目录）。
func newGoldenIngressSmoke(t *testing.T, comments string, timeout float64, out io.Writer) *ingressSmoke {
	t.Helper()
	env := py.NewOD(
		"OHPCD_WEBHOOK_WEBHOOK_SECRET", goldenSecret,
		"OHPCD_WEBHOOK_CONTROL_TOKEN", "unit-token-0",
		"OHPCD_WEBHOOK_CONTROL_BASE_URL", goldenBaseURL,
		"OHPCD_WEBHOOK_REPO_PROVIDER", "atomgit",
	)
	if comments != "" {
		root := t.TempDir()
		if err := os.WriteFile(filepath.Join(root, "_comments.jsonl"), []byte(comments), 0o600); err != nil {
			t.Fatalf("写评论日志: %v", err)
		}
		env.Set("OHPCD_WEBHOOK_LOCAL_ROOT", root)
	}
	rt, _ := newReplayRuntime(nil, nil)
	s := newIngressSmoke(env, "http://ingress.invalid", timeout, out, rt)
	s.tag, s.pr, s.wrongSecret = ingressTag, ingressPR, ingressWrongSecret
	return s
}

func sha256Hex(raw []byte) string {
	sum := sha256.Sum256(raw)
	return fmt.Sprintf("%x", sum)
}

// writeTemp 在 dir 下写一个文件，返回它的路径。
func writeTemp(t *testing.T, dir, name string, content []byte) string {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, content, 0o600); err != nil {
		t.Fatalf("写 %s: %v", name, err)
	}
	return path
}

// isUsageFlow：金样里 argparse 报错退出的那几段。用法文字是 Python 的，Go 版另有自己的用法，
// 所以这几段只对照退出码与 stdout，不对照 stderr。
func isUsageFlow(exit int, stderr string) bool {
	return exit == 2 && strings.Contains(stderr, "usage:")
}
