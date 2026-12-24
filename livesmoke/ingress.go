package livesmoke

// smoke ingress：模拟 AtomGit 事件打给接入层，核对
// 「验签 → 落库 → 建 run → 工位执行 → 回写评论 → 手动触发 → 与控制面对账」这条链。43 项核对的文字与顺序
// 中途出错（响应不是对象之类）整个检查中止，退出码 1。

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

const (
	demoRepo   = "ohpcd-demo/hello"
	ciWorkflow = ".github/workflows/ci.yml"
	releaseYML = ".github/workflows/release.yml"
	// ingressTimeout 对应 urlopen(timeout=15)。
	ingressTimeout = 15 * time.Second
)

// IngressOptions 是 `smoke ingress` 解析好的参数。
type IngressOptions struct {
	EnvFile string
	URL     string
	Timeout float64
}

// httpDoer 是原冒烟脚本的 http() 与原注入脚本的 send() 共用的出口：→ (状态码, 正文)。
// 非 2xx 也当响应读回来（HTTPError 的读法）；连不上、超时交成 error。
type httpDoer func(method, target string, body []byte, headers []header) (int, string, error)

type ingressSmoke struct {
	url         string
	secret      string
	wrongSecret string // 「密钥不对」那一项用的密钥：运行时按投递前缀拼出来，不会与配置里的密钥相同
	token       string
	control     string
	comments    string // 评论日志文件；空串 = 没配
	provider    string
	timeout     float64
	tag         string
	pr          int64
	passed      int
	failed      int
	out         io.Writer
	do          httpDoer
	clock       func() float64
	sleep       func(float64)
}

// RunIngress 读 env 文件后跑冒烟。退出码：0 全部通过；1 有核对不过或脚本中途出错；2 = env 文件里缺密钥或令牌。
func RunIngress(opts IngressOptions, stdout, stderr io.Writer) int {
	return runIngress(opts, stdout, stderr, realRuntime())
}

func runIngress(opts IngressOptions, stdout, stderr io.Writer, rt *runtime) (code int) {
	defer func() {
		if r := recover(); r != nil {
			if exc, ok := r.(*pyExc); ok {
				// 只打印一行原因
				fmt.Fprintln(stderr, exitText(exc))
				code = 1
				return
			}
			panic(r)
		}
	}()
	env, err := LoadEnvFile(opts.EnvFile)
	if err != nil {
		panic(err)
	}
	if !truthy(env.Vals["OHPCD_WEBHOOK_WEBHOOK_SECRET"]) || !truthy(env.Vals["OHPCD_WEBHOOK_CONTROL_TOKEN"]) {
		fmt.Fprintf(stderr, "%s 里缺 webhook 密钥或控制面令牌（只报名字，不报值）\n", opts.EnvFile)
		return 2
	}
	s := newIngressSmoke(env, opts.URL, opts.Timeout, stdout, rt)
	return s.run()
}

func newIngressSmoke(env *py.OD, url string, timeout float64, out io.Writer, rt *runtime) *ingressSmoke {
	first, _, _ := strings.Cut(pyStr(orElse(env.Vals["OHPCD_WEBHOOK_WEBHOOK_SECRET"], "")), ",")
	comments := ""
	if root := pyStr(orElse(env.Vals["OHPCD_WEBHOOK_LOCAL_ROOT"], "")); root != "" {
		comments = path.Join(root, "_comments.jsonl")
	}
	tag := rt.wall().Format("smoke-150405")
	return &ingressSmoke{
		url:         strings.TrimRight(url, "/"),
		secret:      py.Strip(first),
		wrongSecret: "wrong-" + tag,
		token:       pyStr(orElse(env.Vals["OHPCD_WEBHOOK_CONTROL_TOKEN"], "")),
		control:     strings.TrimRight(pyStr(orElse(env.Vals["OHPCD_WEBHOOK_CONTROL_BASE_URL"], "http://127.0.0.1:8091")), "/"),
		comments:    comments,
		provider:    strings.ToLower(py.Strip(pyStr(orElse(env.Vals["OHPCD_WEBHOOK_REPO_PROVIDER"], "atomgit")))),
		timeout:     timeout,
		tag:         tag,
		pr:          rt.wall().Unix() % 1_000_000,
		out:         out,
		do:          urllibRequest,
		clock:       rt.clock,
		sleep:       rt.sleep,
	}
}

// urllibRequest 是 http() 的真实实现，规矩与 urllib.request 相同：带请求体而没给 Content-Type 时补
// application/x-www-form-urlencoded；重定向照常跟随。
func urllibRequest(method, target string, body []byte, headers []header) (int, string, error) {
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(context.Background(), method, target, rd)
	if err != nil {
		return 0, "", err
	}
	hasType := false
	for _, h := range headers {
		req.Header.Set(h.Name, h.Value)
		if strings.EqualFold(h.Name, "Content-Type") {
			hasType = true
		}
	}
	if body != nil && !hasType {
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
	client := &http.Client{Timeout: ingressTimeout}
	resp, err := client.Do(req)
	if err != nil {
		return 0, "", err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return 0, "", err
	}
	return resp.StatusCode, decodeReplace(raw), nil
}

// http：发请求 → (状态码, 正文)。连不上、超时往外抛。
func (s *ingressSmoke) http(method, target string, body []byte, headers []header) (int, string) {
	status, text, err := s.do(method, target, body, headers)
	if err != nil {
		panic(&pyExc{kind: "URLError", msg: err.Error()})
	}
	return status, text
}

// decodeOrText 对应 json.loads(text)：解不出来就把正文原样交回去。
func decodeOrText(text string) any {
	body, err := py.DecodeJSONTextOrdered(text)
	if err != nil {
		return text
	}
	return body
}

// decodeErrorText 把 JSON 解析错写成 str(JSONDecodeError)。
func decodeErrorText(err error) string {
	var je *py.JSONError
	if errors.As(err, &je) {
		return je.Error()
	}
	return err.Error()
}

// ── 工具 ──

func (s *ingressSmoke) check(name string, ok bool, detail string) {
	mark := "✗"
	if ok {
		s.passed++
		mark = "✓"
	} else {
		s.failed++
	}
	line := "  " + mark + " " + name
	if detail != "" {
		line += " —— " + detail
	}
	fmt.Fprintln(s.out, line)
}

// admin 带服务令牌调接入层的管理端点。
func (s *ingressSmoke) admin(method, path string, body *py.OD) (int, any) {
	headers := []header{{"Authorization", "Bearer " + s.token}}
	var raw []byte
	if body != nil {
		raw = mustDumps(body, py.EncOpts{ItemSep: ", ", KeySep: ": ", EnsureASCII: true})
		headers = append(headers, header{"Content-Type", "application/json"})
	}
	status, text := s.http(method, s.url+path, raw, headers)
	return status, decodeOrText(text)
}

type sendOptions struct {
	event       string // 空 = 按夹具名推
	tokenHeader bool
	mutate      func(*py.OD)
	secret      string // 空 = 接入层配的那把
	unsigned    bool
	tamper      bool
}

// send：取一个夹具，签名后投给接入层。
func (s *ingressSmoke) send(fixture, delivery string, opt sendOptions) (int, any) {
	body, err := LoadFixture(fixture)
	if err != nil {
		panic(&pyExc{kind: "FileNotFoundError", msg: fmt.Sprintf("没有夹具 %s.json", fixture)})
	}
	if opt.mutate != nil {
		opt.mutate(body)
	}
	secret := opt.secret
	if secret == "" {
		secret = s.secret
	}
	event := opt.event
	if event == "" {
		if event, err = EventHeaderFor(fixture); err != nil {
			panic(err)
		}
	}
	headers, raw, err := BuildRequest(body, secret, event, delivery, opt.tokenHeader)
	if err != nil {
		panic(err)
	}
	if opt.unsigned {
		headers = dropHeaders(headers, "X-GitCode-Signature-256", "X-GitCode-Token")
	}
	if opt.tamper {
		raw = append(raw, ' ')
	}
	status, text := s.http("POST", s.url+"/webhook/atomgit", raw, headers)
	return status, decodeOrText(text)
}

func dropHeaders(headers []header, names ...string) []header {
	out := make([]header, 0, len(headers))
	for _, h := range headers {
		if !seqContains(strList(names...), h.Name) {
			out = append(out, h)
		}
	}
	return out
}

// waitFor 轮询到 done(pick()) 为真；超时打印最后一次看到的值，返回 nil。limit 为 0 时用 --timeout。
func (s *ingressSmoke) waitFor(what string, pick func() any, done func(any) bool, limit float64) any {
	if limit == 0 {
		limit = s.timeout
	}
	deadline := s.clock() + limit
	var value any
	for s.clock() < deadline {
		value = pick()
		if truthy(done(value)) {
			return value
		}
		s.sleep(2)
	}
	fmt.Fprintf(s.out, "    （等 %s 超时，最后一次看到：%s）\n", what, repr(value))
	return nil
}

func (s *ingressSmoke) deliveries() any {
	_, data := s.admin("GET", "/v1/deliveries?limit=500", nil)
	if _, isDict := data.(*py.OD); !isDict {
		return py.NewOD()
	}
	rows := py.NewOD()
	for _, row := range iterate(item(data, "items")) {
		dictSet(rows, item(row, "delivery_id"), row)
	}
	return rows
}

func (s *ingressSmoke) runs() any {
	_, data := s.admin("GET", "/v1/runs?limit=500", nil)
	if _, isDict := data.(*py.OD); !isDict {
		return []any{}
	}
	return item(data, "items")
}

func (s *ingressSmoke) commentEvents() []any {
	out := []any{}
	if s.comments == "" {
		return out
	}
	if _, err := os.Stat(s.comments); err != nil {
		return out
	}
	raw, err := os.ReadFile(s.comments)
	if err != nil {
		panic(osError(err, s.comments))
	}
	text, err := decodeUTF8(raw)
	if err != nil {
		panic(err)
	}
	for _, line := range py.SplitLines(text) {
		if py.Strip(line) == "" {
			continue
		}
		event, err := py.DecodeJSONTextOrdered(line)
		if err != nil {
			panic(&pyExc{kind: "JSONDecodeError", msg: decodeErrorText(err)})
		}
		if pyEq(get(event, "repo"), demoRepo) && pyEq(get(event, "number"), s.pr) {
			out = append(out, event)
		}
	}
	return out
}

// controlGet 直接问控制面（与接入层同一枚服务令牌）：对账用。→ (状态码, data 字段)。
func (s *ingressSmoke) controlGet(path string) (int, any) {
	auth := []header{{"Authorization", "Bearer " + s.token}}
	status, text := s.http("GET", s.control+path, nil, auth)
	body, err := py.DecodeJSONTextOrdered(text)
	if err != nil {
		return status, nil
	}
	return status, get(body, "data")
}

// rsplitLast 是 s.rsplit(sep, 1)[-1]。
func rsplitLast(s, sep string) string {
	if i := strings.LastIndex(s, sep); i >= 0 {
		return s[i+len(sep):]
	}
	return s
}

func firstLineOf(body string) string {
	return py.SplitLines(body)[0]
}

// commitMarkerSHA：评论正文里的归属标记「<!-- CI-BOT:pr-<编号>-<头提交号> -->」的头提交号。
// 发到托管平台上的评论，标记在头提交号后面还带着一段校验值（「-」加 12 位十六进制）；两种写法都认，只取出头提交号。
// 正文里没有这个合并请求的标记时 ok 为 false。
func commitMarkerSHA(body string, pr int64) (string, bool) {
	prefix := fmt.Sprintf("<!-- CI-BOT:pr-%d-", pr)
	i := strings.Index(body, prefix)
	if i < 0 {
		return "", false
	}
	rest := body[i+len(prefix):]
	if j := strings.Index(rest, " -->"); j >= 0 {
		rest = rest[:j]
	}
	if k := strings.LastIndex(rest, "-"); k >= 0 && len(rest)-k-1 == 12 && isHexString(rest[k+1:]) {
		rest = rest[:k]
	}
	return rest, true
}

func isHexString(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {
			return false
		}
	}
	return true
}

// ── 冒烟本体 ──

func (s *ingressSmoke) run() int {
	t := s.tag
	pr := s.pr
	withPr := func(payload *py.OD) { withPR(payload, pr) }
	byWriterPR := func(payload *py.OD) { byWriter(payload, pr) }

	fmt.Fprintf(s.out, "接入层 %s · PR #%d · 投递前缀 %s-\n", s.url, pr, t)

	fmt.Fprintln(s.out, "【拒绝】不该进账本的")
	unsigned, _ := s.send("push", t+"-x1", sendOptions{unsigned: true})
	s.check("没带签名 / 密码 → 403", unsigned == 403, strconv.Itoa(unsigned))
	wrong, _ := s.send("push", t+"-x2", sendOptions{secret: s.wrongSecret})
	s.check("密钥不对 → 403", wrong == 403, strconv.Itoa(wrong))
	tampered, _ := s.send("push", t+"-x3", sendOptions{tamper: true})
	s.check("签名后改了请求体 → 403", tampered == 403, strconv.Itoa(tampered))
	badJSON, _ := s.http("POST", s.url+"/webhook/atomgit", []byte("not json"), []header{
		{"Content-Type", "application/json"}, {"X-GitCode-Event", "Push Hook"}, {"X-GitCode-Token", s.secret},
	})
	s.check("密码对但请求体不是 JSON → 400", badJSON == 400, strconv.Itoa(badJSON))
	// 两个来源缺省都启用着：换了入口也要签名（403）；没启用 GitHub 来源的部署回 404。都不会放行
	status, _ := s.http("POST", s.url+"/webhook/github", []byte("{}"), nil)
	s.check("GitHub 入口不带签名 → 403（这个来源没启用时 404）", status == 403 || status == 404, strconv.Itoa(status))
	status, _ = s.http("POST", s.url+"/webhook/not-a-source", []byte("{}"), nil)
	s.check("不认识的来源 → 404", status == 404, strconv.Itoa(status))
	status, _ = s.http("GET", s.url+"/v1/deliveries", nil, nil)
	s.check("管理端点不带令牌 → 401", status == 401, strconv.Itoa(status))

	fmt.Fprintln(s.out, "【受理】验签 → 落库 → 2xx")
	status, first := s.send("push", t+"-push", sendOptions{})
	ok := status == 200 && pyEq(get(first, "status"), "accepted")
	s.check("签名 push → accepted", ok, fmt.Sprintf("HTTP %d %s", status, pyStr(first)))
	status, again := s.send("push", t+"-push", sendOptions{})
	s.check("同一 delivery 重发 → replay（不重复建 run）",
		status == 200 && pyEq(get(again, "status"), "replay"), fmt.Sprintf("HTTP %d %s", status, pyStr(again)))
	status, tagged := s.send("tag_push", t+"-tag", sendOptions{tokenHeader: true})
	s.check("密码头（X-GitCode-Token）打标签 push → accepted",
		status == 200 && pyEq(get(tagged, "status"), "accepted"), fmt.Sprintf("HTTP %d %s", status, pyStr(tagged)))
	for _, c := range []struct {
		name, fixture string
		mutate        func(*py.OD)
	}{
		{"合并请求 open", "merge_request_open", withPr},
		{"合并请求 update（新提交）", "merge_request_update", withPr},
	} {
		status, out := s.send(c.fixture, t+"-"+c.fixture, sendOptions{mutate: c.mutate})
		s.check(c.name+" → accepted", status == 200 && pyEq(get(out, "status"), "accepted"),
			fmt.Sprintf("HTTP %d", status))
	}
	status, out := s.send("note_rebuild", t+"-note-outsider", sendOptions{})
	s.check("无写权限的人评论 /rebuild → 照样受理（拒绝在后面）", status == 200, fmt.Sprintf("HTTP %d", status))
	status, out = s.send("note_rebuild", t+"-note-writer", sendOptions{mutate: byWriterPR})
	s.check("有写权限的人评论 /rebuild → accepted", status == 200, fmt.Sprintf("HTTP %d", status))

	fmt.Fprintln(s.out, "【处理】后台循环：翻译 → 取 workflow → 建 run")
	settled := []string{"push", "tag", "merge_request_open", "merge_request_update", "note-outsider", "note-writer"}
	processed := func(rows any) bool {
		for _, key := range settled {
			row := get(orElse(get(rows, t+"-"+key), py.NewOD()), "state")
			if !pyContains(strList("submitted", "ignored", "failed"), row) {
				return false
			}
		}
		return true
	}
	d := py.NewOD()
	if listed := s.waitFor("投递处理完", s.deliveries, processed, 0); listed != nil {
		d = listed.(*py.OD)
	}
	stateOf := func(row any) string { return pyStr(get(row, "state")) }
	reasonOf := func(row any) string {
		return fmt.Sprintf("state=%s reason=%s", stateOf(row), pyStr(get(row, "reason")))
	}
	row := orElse(get(d, t+"-push"), py.NewOD())
	reason := pyStr(get(row, "reason"))
	s.check("push：只跑 ci.yml（release.yml 的 on: tags 不匹配）",
		stateOf(row) == "submitted" && strings.Contains(reason, ciWorkflow+": #") &&
			strings.Contains(reason, releaseYML+": branches"), reasonOf(row))
	row = orElse(get(d, t+"-tag"), py.NewOD())
	reason = pyStr(get(row, "reason"))
	s.check("tag push：只跑 release.yml（ci.yml 的 on: branches 不匹配）",
		stateOf(row) == "submitted" && strings.Contains(reason, releaseYML+": #") &&
			strings.Contains(reason, ciWorkflow+": tags"), reasonOf(row))
	for _, c := range []struct{ key, action string }{
		{"merge_request_open", "opened"}, {"merge_request_update", "synchronize"},
	} {
		row = orElse(get(d, t+"-"+c.key), py.NewOD())
		s.check(fmt.Sprintf("合并请求 %s → %s，已提交", rsplitLast(c.key, "_"), c.action),
			stateOf(row) == "submitted" && pyEq(get(row, "action"), c.action),
			fmt.Sprintf("state=%s action=%s", stateOf(row), pyStr(get(row, "action"))))
	}
	row = orElse(get(d, t+"-note-outsider"), py.NewOD())
	s.check("无写权限的 /rebuild 被拒", stateOf(row) == "ignored" && pyEq(get(row, "reason"), "unauthorized:lisi"),
		fmt.Sprintf("%s %s", stateOf(row), pyStr(get(row, "reason"))))
	row = orElse(get(d, t+"-note-writer"), py.NewOD())
	s.check("有写权限的 /rebuild 以最新头 SHA 重投",
		stateOf(row) == "submitted" && strings.Contains(pyStr(get(row, "reason")), ciWorkflow+": #"), reasonOf(row))
	refused := false
	for _, k := range iterate(d) {
		if strings.HasPrefix(pyStr(k), t+"-x") {
			refused = true
			break
		}
	}
	s.check("被拒的那几条没有进账本", !refused, "")

	expectedKeys := []any{}
	for _, key := range []string{"push", "tag", "merge_request_open", "merge_request_update", "note-writer"} {
		expectedKeys = append(expectedKeys, t+"-"+key)
	}
	expected := pySet(expectedKeys)
	inExpected := func(deliveryID any) bool { return pyContains(expected, deliveryID) }
	mine, briefs := []any{}, []string{}
	for _, r := range iterate(s.runs()) {
		if inExpected(get(r, "delivery_id")) {
			mine = append(mine, r)
			briefs = append(briefs, fmt.Sprintf("%s→#%s", rsplitLast(pyStr(item(r, "delivery_id")), "-"),
				pyStr(get(r, "run_number"))))
		}
	}
	s.check("每个投递建出 1 个 run（共 5 个）", len(mine) == 5,
		fmt.Sprintf("%d 个: %s", len(mine), strings.Join(briefs, ", ")))
	// 仓库是按 (provider, owner/repo) 登记的：owner 被当成 provider 的话这里就查不到
	status, found := s.controlGet(fmt.Sprintf("/v1/repositories?provider=%s&q=%s&limit=5", s.provider, demoRepo))
	var items any = []any{}
	if _, isDict := found.(*py.OD); isDict {
		items = get(found, "items")
	}
	matched, names := false, []string{}
	for _, r := range iterate(items) {
		if pyEq(get(r, "full_name"), demoRepo) && pyEq(get(r, "provider"), s.provider) {
			matched = true
		}
		names = append(names, fmt.Sprintf("%s/%s", pyStr(get(r, "provider")), pyStr(get(r, "full_name"))))
	}
	s.check("控制面里的仓库登记是 (provider, owner/repo)", status == 200 && matched,
		fmt.Sprintf("HTTP %d %s", status, strings.Join(names, ", ")))

	fmt.Fprintln(s.out, "【执行】控制面派给 strong 工位，等 run 跑完")
	allCompleted := func(rows any) bool {
		for _, r := range iterate(rows) {
			if !pyEq(get(r, "status"), "completed") {
				return false
			}
		}
		return true
	}
	final := []any{}
	for _, r := range iterate(orElse(s.waitFor("run 跑完", s.runs, allCompleted, 0), []any{})) {
		if inExpected(get(r, "delivery_id")) {
			final = append(final, r)
		}
	}
	runNumber := func(r any) any { return orElse(get(r, "run_number"), 0) }
	ordered := append([]any{}, final...)
	sort.SliceStable(ordered, func(i, j int) bool { return pyCompare(runNumber(ordered[i]), runNumber(ordered[j])) < 0 })
	for _, r := range ordered {
		which := rsplitLast(pyStr(item(r, "delivery_id")), "-")
		c := pyStr(get(r, "conclusion"))
		progress := fmt.Sprintf("%s → %s", pyStr(get(r, "workflow_path")), c)
		if which == "merge_request_open" {
			// 新提交紧跟在后：旧 run 被顶掉（已取消）；赶在新提交之前就跑完了也算对
			s.check(fmt.Sprintf("open 那一轮的 run #%s：被新提交取消，或已先跑完", pyStr(get(r, "run_number"))),
				c == "cancelled" || c == "success", progress)
		} else {
			s.check(fmt.Sprintf("%s 的 run #%s：工位执行成功", which, pyStr(get(r, "run_number"))), c == "success", progress)
		}
	}
	shasOf := func(keys ...string) []any {
		shas := []any{}
		for _, r := range final {
			if pyContains(strList(keys...), item(r, "delivery_id")) {
				shas = append(shas, get(r, "head_sha"))
			}
		}
		return pySet(shas)
	}
	heads := shasOf(t + "-merge_request_open")
	newShas := shasOf(t+"-merge_request_update", t+"-note-writer")
	brief := func(shas []any) string {
		parts := []string{}
		for _, h := range pySorted(listComp(shas, func(h any) any { return orElse(h, "?") })) {
			parts = append(parts, pyStr(h))
		}
		return strings.Join(parts, "/")
	}
	disjoint := true
	for _, h := range heads {
		if seqContains(newShas, h) {
			disjoint = false
			break
		}
	}
	s.check("/rebuild 用的是新提交的头 SHA", len(heads) > 0 && len(newShas) > 0 && disjoint,
		fmt.Sprintf("open=%s update/rebuild=%s", brief(heads), brief(newShas)))

	// 一个提交一条评论：open 是一个提交，新提交与 /rebuild 是同一个提交。
	// 同一个提交上的几轮构建在同一条评论里，每个工作流只列最近的一轮
	prShas := []any{}
	for _, h := range shasOf(t+"-merge_request_open", t+"-merge_request_update", t+"-note-writer") {
		if !pyEq(h, nil) && !pyEq(h, "") {
			prShas = append(prShas, h)
		}
	}
	prShas = pySet(prShas)
	want := len(prShas)
	finished := func(events []any) int {
		n := 0
		for _, e := range events {
			if strings.Contains(pyStr(get(e, "body")), "<!-- LVL:2 -->") {
				n++
			}
		}
		return n
	}

	fmt.Fprintln(s.out, "【回写】PR 评论（一个提交一条，随状态更新）")
	pickEvents := func() any { return s.commentEvents() }
	s.waitFor("最终评论", pickEvents, func(ev any) bool { return finished(ev.([]any)) >= want }, 0)
	events := s.commentEvents()
	posts, patches := []any{}, []any{}
	for _, e := range events {
		switch {
		case pyEq(get(e, "op"), "post"):
			posts = append(posts, e)
		case pyEq(get(e, "op"), "patch"):
			patches = append(patches, e)
		}
	}
	s.check(fmt.Sprintf("PR 的 %d 个提交各发一条评论（同提交的几轮合在一条里）", want), len(posts) == want,
		fmt.Sprintf("post %d 条", len(posts)))
	latest := py.NewOD()
	for _, e := range events {
		dictSet(latest, item(e, "id"), pyStr(orElse(get(e, "body"), "")))
	}
	finalBodies := []string{}
	for _, b := range dictValues(latest) {
		if strings.Contains(pyStr(b), "<!-- LVL:2 -->") {
			finalBodies = append(finalBodies, pyStr(b))
		}
	}
	s.check("每条评论都更新到了「已完成」", len(finalBodies) == want,
		fmt.Sprintf("%d 条到 LVL:2；patch %d 次", len(finalBodies), len(patches)))
	marked := []any{}
	for _, b := range finalBodies {
		if sha, ok := commitMarkerSHA(b, pr); ok {
			marked = append(marked, sha)
		}
	}
	marked = pySet(marked)
	marks := listComp(pySorted(listComp(marked, func(m any) any { return py.Trunc(pyStr(m), 10) + "…" })),
		func(m any) any { return pyStr(m) })
	markLine := strings.Join(pyStrings(marks), " ")
	if markLine == "" {
		markLine = "没有标记"
	}
	s.check("评论按提交做标记（一个提交一条）", pySetEq(marked, prShas), markLine)
	hasTable := true
	for _, b := range finalBodies {
		if !strings.Contains(b, "| 工作流 | 状态 | 耗时 |") || !strings.Contains(b, "`"+ciWorkflow+"` #") {
			hasTable = false
			break
		}
	}
	tableLine := "无"
	if len(finalBodies) > 0 {
		tableLine = firstLineOf(finalBodies[0])
	}
	s.check("评论带工作流表", hasTable, tableLine)
	newBodies, oldBodies := []string{}, []string{}
	for _, b := range finalBodies {
		fresh := false
		for _, sha := range newShas {
			if strings.Contains(firstLineOf(b), py.Trunc(pyStr(sha), 10)) {
				fresh = true
				break
			}
		}
		if fresh {
			newBodies = append(newBodies, b)
		} else {
			oldBodies = append(oldBodies, b)
		}
	}
	icons := []string{}
	for _, b := range finalBodies {
		switch {
		case strings.Contains(b, "✅"):
			icons = append(icons, "✅")
		case strings.Contains(b, "🚫"):
			icons = append(icons, "🚫")
		default:
			icons = append(icons, "?")
		}
	}
	s.check("新提交那条评论写的是「成功」",
		len(newBodies) == 1 && strings.Contains(newBodies[0], "✅") && strings.Contains(newBodies[0], "`"+ciWorkflow+"` #"),
		strings.Join(icons, "/"))
	oldSettled := true
	for _, b := range oldBodies {
		if !strings.Contains(b, "🚫") && !strings.Contains(b, "✅") {
			oldSettled = false
			break
		}
	}
	s.check("被顶掉的旧提交那条写的是「已取消」（赶在新提交之前跑完的算成功）",
		len(oldBodies) == want-len(newBodies) && oldSettled, strings.Join(icons, "/"))
	wb := py.NewOD()
	for _, r := range final {
		dictSet(wb, rsplitLast(pyStr(item(r, "delivery_id")), "-"), get(r, "writeback"))
	}
	pushed := true
	for _, k := range []string{"push", "tag"} {
		if !pyContains(strList("skipped", "done"), get(wb, k)) {
			pushed = false
			break
		}
	}
	s.check("台账收口：PR 的 run 回写 done、push 的 skipped",
		pyEq(get(wb, "writer"), "done") && pyEq(get(wb, "merge_request_update"), "done") && pushed, pyStr(wb))

	fmt.Fprintln(s.out, "【手动触发】POST /v1/dispatch（合成 workflow_dispatch）")
	did := t + "-dispatch"
	status, out = s.admin("POST", "/v1/dispatch", py.NewOD(
		"repo", demoRepo, "ref", "main", "workflow", "ci.yml", "delivery_id", did))
	madeRun := false
	created := "?"
	if dict, isDict := out.(*py.OD); isDict {
		created = pyStr(get(dict, "created"))
		madeRun = pyEq(get(dict, "created"), 1) && truthy(get(item(item(dict, "runs"), 0), "run_id"))
	}
	s.check("dispatch → 建 run", status == 200 && madeRun, fmt.Sprintf("HTTP %d created=%s", status, created))
	status, replay := s.admin("POST", "/v1/dispatch", py.NewOD(
		"repo", demoRepo, "ref", "main", "workflow", "ci.yml", "delivery_id", did))
	if _, isDict := replay.(*py.OD); !isDict {
		replay = py.NewOD()
	}
	replayed, isBool := get(replay, "replay").(bool)
	s.check("同一幂等键再调 → replay，不新建",
		status == 200 && isBool && replayed && pyEq(get(replay, "created"), 1),
		fmt.Sprintf("HTTP %d replay=%s", status, pyStr(get(replay, "replay"))))
	status, refusedOut := s.admin("POST", "/v1/dispatch", py.NewOD(
		"repo", demoRepo, "ref", "main", "workflow", "release.yml", "delivery_id", t+"-dispatch-no"))
	if _, isDict := refusedOut.(*py.OD); !isDict {
		refusedOut = py.NewOD()
	}
	notTriggered := listComp(orElse(get(refusedOut, "runs"), []any{}), func(r any) any { return get(r, "reason") })
	s.check("没有 workflow_dispatch 触发器 → 200 但 created=0",
		status == 200 && pyEq(get(refusedOut, "created"), 0) && pyEq(notTriggered, strList("event_name")),
		fmt.Sprintf("HTTP %d created=%s reason=%s", status, pyStr(get(refusedOut, "created")), pyStr(notTriggered)))
	status, _ = s.admin("POST", "/v1/dispatch", py.NewOD("repo", "no-slash", "ref", "main"))
	s.check("入参不对 → 400", status == 400, strconv.Itoa(status))
	status, _ = s.admin("POST", "/v1/dispatch", py.NewOD("repo", demoRepo, "ref", "main", "workflow", "nope.yml"))
	s.check("ref 上没有这个 workflow → 400", status == 400, strconv.Itoa(status))

	fmt.Fprintln(s.out, "【对账】接入层台账里的 run 在控制面确实存在")
	var probe any
	if len(final) > 0 {
		probe = final[0]
	}
	if truthy(probe) {
		status, text := s.http("GET", fmt.Sprintf("%s/v1/runs/%s", s.control, pyStr(item(probe, "run_id"))), nil,
			[]header{{"Authorization", "Bearer " + s.token}})
		// json.loads 解不出来（ValueError）时 data 当空表；回包不是对象时 .get 抛 AttributeError
		var data any = py.NewOD()
		if body, err := py.DecodeJSONOrdered([]byte(text)); err == nil {
			data = orElse(get(body, "data"), py.NewOD())
		}
		if _, isDict := data.(*py.OD); !isDict {
			throwf("AttributeError", "'%s' object has no attribute 'get'", typeName(data))
		}
		s.check("控制面 GET /v1/runs/{id} 与台账一致",
			status == 200 && pyEq(get(data, "run_id"), item(probe, "run_id")) &&
				pyEq(get(data, "status"), get(probe, "status")) && pyEq(get(data, "conclusion"), get(probe, "conclusion")),
			fmt.Sprintf("HTTP %d status=%s conclusion=%s", status, pyStr(get(data, "status")), pyStr(get(data, "conclusion"))))
	}
	dispatchDone := func(rows any) bool {
		for _, r := range iterate(rows) {
			if pyEq(get(r, "delivery_id"), did) && !pyEq(get(r, "status"), "completed") {
				return false
			}
		}
		return true
	}
	dr := []any{}
	for _, r := range iterate(orElse(s.waitFor("dispatch 的 run 跑完", s.runs, dispatchDone, 0), []any{})) {
		if pyEq(get(r, "delivery_id"), did) {
			dr = append(dr, r)
		}
	}
	conclusion := "没建出来"
	if len(dr) > 0 {
		conclusion = pyStr(get(dr[0], "conclusion"))
	}
	s.check("dispatch 的 run 也被执行成功", len(dr) > 0 && conclusion == "success", conclusion)

	fmt.Fprintf(s.out, "\n冒烟 %s：%d 通过 / %d 失败\n", s.tag, s.passed, s.failed)
	if s.failed > 0 {
		return 1
	}
	return 0
}

func pyStrings(xs []any) []string {
	out := make([]string, 0, len(xs))
	for _, x := range xs {
		out = append(out, pyStr(x))
	}
	return out
}
