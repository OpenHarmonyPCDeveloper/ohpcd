package livesmoke

// 冒烟脚本共用的几个函数（手写的归一化事件、服务令牌、响应拆包、run 摘要），
// 以及 httpx 客户端的对应物。函数体逐条照 Python 直译，出错时抛出 *pyExc。

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

const (
	// serviceTokensEnv 是服务令牌表，形如 name:token,…；脚本只取第一项。
	serviceTokensEnv = "OHPCD_CONTROL_SERVICE_TOKENS"
	// replayHeader 由控制面在重投（幂等命中）时带上。
	replayHeader = "x-ohpcd-idempotent-replay"
	// controlBaseURLEnv 是 --base-url 缺省值的来源。
	controlBaseURLEnv = "OHPCD_CONTROL_BASE_URL"
	// defaultControlBaseURL 与 Python 脚本的缺省值相同。
	defaultControlBaseURL = "http://127.0.0.1:8091"
	// requestTimeout 对应 httpx.Client(timeout=20)。
	requestTimeout = 20 * time.Second
)

// MakeEvent 对应 simulate_run.make_event：手写的归一化事件，只有 push / pr / dispatch 三种，
// 键的顺序与取值与 Python 相同。别的事件名返回 SystemExit（见 ExitMessage）。
func MakeEvent(kind, delivery string) (*py.OD, error) {
	sha := strings.Repeat("b", 40)
	switch kind {
	case "push":
		return py.NewOD(
			"delivery_id", delivery,
			"name", "push",
			"ref", "refs/heads/main",
			"head_sha", sha,
			"actor", "octocat",
			"write_access", true,
			"display_title", "simulate_run: push",
		), nil
	case "pr":
		// 无写权限的首次贡献者：没有 fork / first_contribution 标记，靠 write_access 判定
		return py.NewOD(
			"delivery_id", delivery,
			"name", "pull_request",
			"action", "opened",
			"head_sha", sha,
			"head_ref", "feat/simulate",
			"base_ref", "main",
			"pull_number", 1,
			"actor", "newbie",
			"write_access", false,
			"display_title", "simulate_run: pull_request",
		), nil
	case "dispatch":
		// 手动触发：有写权限的人点的，不走 PR 的放行；只触发写了 workflow_dispatch 的 workflow
		return py.NewOD(
			"delivery_id", delivery,
			"name", "workflow_dispatch",
			"ref", "refs/heads/main",
			"head_sha", sha,
			"actor", "octocat",
			"write_access", true,
			"display_title", "simulate_run: workflow_dispatch",
		), nil
	}
	return nil, &pyExc{kind: "SystemExit", msg: fmt.Sprintf("--event 只认 push / pr / dispatch，得到 %s", py.ReprStr(kind))}
}

// ServiceToken 对应 simulate_run.service_token：服务令牌表的第一项 → (名字, 令牌)。
func ServiceToken(getenv func(string) string) (name, token string, err error) {
	first := py.Strip(strings.SplitN(getenv(serviceTokensEnv), ",", 2)[0])
	name, token, found := strings.Cut(first, ":")
	if !found || token == "" {
		return "", "", &pyExc{kind: "SystemExit", msg: "OHPCD_CONTROL_SERVICE_TOKENS 里没有可用的服务令牌（name:token）"}
	}
	return name, token, nil
}

// ExitMessage 取出脚本以 SystemExit 中止时要打到 stderr 的那句话；不是这类错误返回 false。
func ExitMessage(err error) (string, bool) {
	var exc *pyExc
	if errors.As(err, &exc) && exc.kind == "SystemExit" {
		return exc.msg, true
	}
	return "", false
}

// response 是一次 HTTP 响应在脚本里用到的部分。
type response struct {
	status int
	header http.Header
	body   []byte
}

// Client：带 base 与服务令牌的 HTTP 客户端：相对路径接在 base 后面（base 的末尾补上 /）；不跟随重定向。
type Client struct {
	base  string // 以 / 结尾
	token string
	http  *http.Client
}

// NewClient 建一个带服务令牌的客户端。hc 为 nil 时用不跟随重定向、超时 20 秒的默认客户端。
func NewClient(baseURL, token string, hc *http.Client) *Client {
	if hc == nil {
		hc = &http.Client{
			Timeout:       requestTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		}
	}
	return &Client{base: strings.TrimRight(baseURL, "/") + "/", token: token, http: hc}
}

// request 发一次带服务令牌的请求：body 不为 nil 时按 JSON 发。连不上、超时、地址不合规矩
// 都对应 httpx 的 HTTPError 一族（冒烟脚本把它们记成「请求出错」）。
func (c *Client) request(method, path string, body []byte) *response {
	target := c.base + strings.TrimLeft(path, "/")
	if !strings.HasPrefix(target, "http://") && !strings.HasPrefix(target, "https://") {
		throw("HTTPError", "Request URL is missing an 'http://' or 'https://' protocol.")
	}
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(context.Background(), method, target, rd)
	if err != nil {
		throwf("HTTPError", "%s", err)
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		throwf("HTTPError", "%s", transportError(err))
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		throwf("HTTPError", "%s", transportError(err))
	}
	return &response{status: resp.StatusCode, header: resp.Header, body: raw}
}

// queryValues 按 Python urlencode 的规矩把查询串编码（空格写成 +），保持给出的顺序。
func queryValues(pairs ...string) string {
	parts := make([]string, 0, len(pairs)/2)
	for i := 0; i+1 < len(pairs); i += 2 {
		parts = append(parts, url.QueryEscape(pairs[i])+"="+url.QueryEscape(pairs[i+1]))
	}
	return strings.Join(parts, "&")
}

// transportError 去掉 net/http 包在错误外面套的一层「方法 + 地址」，只留原因。
func transportError(err error) error {
	var ue *url.Error
	if errors.As(err, &ue) {
		return ue.Err
	}
	return err
}

// decodeReplace 按 UTF-8 解码，解不了的字节换成 U+FFFD（对应 bytes.decode("utf-8", errors="replace")）。
func decodeReplace(b []byte) string {
	if utf8.Valid(b) {
		return string(b)
	}
	var sb strings.Builder
	for len(b) > 0 {
		r, size := utf8.DecodeRune(b)
		if r == utf8.RuneError && size == 1 {
			sb.WriteRune(0xFFFD)
			b = b[1:]
			continue
		}
		sb.WriteRune(r)
		b = b[size:]
	}
	return sb.String()
}

// jsonBody 对应 resp.json()：解不出来抛 JSONDecodeError。
func jsonBody(resp *response) any {
	return jsonLoads(resp.body)
}

// jsonLoads 对应 json.loads(bytes)：解不出来抛 JSONDecodeError。
func jsonLoads(raw []byte) any {
	body, err := py.DecodeJSONOrdered(raw)
	if err == nil {
		return body
	}
	if rec := py.RecursionError(err); rec != nil {
		panic(&pyExc{kind: rec.Kind, msg: rec.Msg})
	}
	var je *py.JSONError
	if errors.As(err, &je) {
		throw("JSONDecodeError", je.Error())
	}
	throw("ValueError", err.Error())
	return nil
}

// unwrap 对应 simulate_run.unwrap：拆 {ok, data, error} 包。不是 JSON、状态码 >= 400 或 ok 不为真
// 都抛 SystemExit，文案与 Python 相同。
func unwrap(resp *response, what string) any {
	body, err := py.DecodeJSONOrdered(resp.body)
	if err != nil {
		throwf("SystemExit", "%s：HTTP %d，响应不是 JSON：%s", what, resp.status, py.Trunc(decodeReplace(resp.body), 200))
	}
	if resp.status >= 400 || !truthy(get(body, "ok")) {
		var detail any
		if _, isDict := body.(*py.OD); isDict {
			detail = get(body, "error")
		}
		text, _ := py.DumpsSeps(detail, py.SpacedJSON)
		throwf("SystemExit", "%s：HTTP %d %s", what, resp.status, py.Trunc(text, 400))
	}
	return get(body, "data")
}

// Summarize 对应 simulate_run.summarize：从 run 里挑出要打印的字段，作业只留结果文件等几项。
func Summarize(run any) (summary *py.OD, err error) {
	err = guarded(func() {
		jobs := []any{}
		for _, j := range iterate(orElse(get(run, "jobs"), []any{})) {
			jobs = append(jobs, py.NewOD(
				"key", get(j, "key"),
				"name", get(j, "name"),
				"needs", get(j, "needs"),
				"status", get(j, "status"),
				"conclusion", get(j, "conclusion"),
				"error", get(j, "error"),
				"started_at", get(j, "started_at"),
				"completed_at", get(j, "completed_at"),
				"result", get(j, "result"),
			))
		}
		summary = py.NewOD(
			"run_id", get(run, "run_id"),
			"run_number", get(run, "run_number"),
			"status", get(run, "status"),
			"conclusion", get(run, "conclusion"),
			"error", get(run, "error"),
			"jobs", jobs,
		)
	})
	return summary, err
}
