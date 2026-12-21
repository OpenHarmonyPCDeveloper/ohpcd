package livesmoke

// 冒烟脚本用到的部分：AtomGit 夹具、夹具名 → 事件头、签名、组请求。

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"fmt"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

//go:embed fixtures/atomgit/*.json
var atomgitFixtures embed.FS

// eventByFixture 是夹具名 → 请求头 X-GitCode-Event（顺序有意义：tag_push 要排在 push 前面）。
var eventByFixture = []struct{ prefix, header string }{
	{"tag_push", "Tag Push Hook"},
	{"push", "Push Hook"},
	{"merge_request", "Merge Request Hook"},
	{"note", "Note Hook"},
}

// header 是按给定顺序发出的一个请求头。
type header struct{ Name, Value string }

// EventHeaderFor 对应 inject_webhook.event_header_for：按夹具名推 X-GitCode-Event。
func EventHeaderFor(name string) (string, error) {
	for _, e := range eventByFixture {
		if name == e.prefix || len(name) > len(e.prefix) && name[:len(e.prefix)+1] == e.prefix+"_" {
			return e.header, nil
		}
	}
	return "", &pyExc{
		kind: "SystemExit",
		msg:  fmt.Sprintf("推不出 %s 对应的 X-GitCode-Event，请用 --event 指定", py.ReprStr(name)),
	}
}

// Signature 对应 inject_webhook.signature：sha256=<hex(HMAC-SHA256(密钥, 请求体字节))>。
// 与接入层验签的算法相同；密钥只在这里用，不进日志。
func Signature(secret string, raw []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write(raw)
	return "sha256=" + hex.EncodeToString(mac.Sum(nil))
}

// BuildRequest 对应 inject_webhook.build_request：→ (请求头, 请求体字节)。
// 签名是对最终发出的字节算的，所以先定字节再签名。delivery 为空时新生成一个。
func BuildRequest(body *py.OD, secret, event, delivery string, tokenHeader bool) ([]header, []byte, error) {
	text, err := py.DumpsSeps(body, py.SpacedJSON)
	if err != nil {
		return nil, nil, err
	}
	raw := []byte(text)
	if delivery == "" {
		delivery = "inject-" + randomHex()[:16]
	}
	headers := []header{
		{"Content-Type", "application/json"},
		{"X-GitCode-Event", event},
		{"X-GitCode-Delivery", delivery},
	}
	if tokenHeader {
		headers = append(headers, header{"X-GitCode-Token", secret})
	} else {
		headers = append(headers, header{"X-GitCode-Signature-256", Signature(secret, raw)})
	}
	return headers, raw, nil
}

// randomHex 对应 uuid.uuid4().hex：32 个十六进制字符。
func randomHex() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b[:])
}

// LoadFixture 读一个 AtomGit 夹具（对应 FIXTURE_DIR / "<名>.json"），保持键的顺序。
func LoadFixture(name string) (*py.OD, error) {
	raw, err := atomgitFixtures.ReadFile("fixtures/atomgit/" + name + ".json")
	if err != nil {
		return nil, err
	}
	body, err := py.DecodeJSONOrdered(raw)
	if err != nil {
		return nil, err
	}
	dict, ok := body.(*py.OD)
	if !ok {
		return nil, fmt.Errorf("fixture %s 不是 JSON 对象", name)
	}
	return dict, nil
}

// FixtureNames 列出随二进制带的 AtomGit 夹具名。
func FixtureNames() ([]string, error) {
	entries, err := atomgitFixtures.ReadDir("fixtures/atomgit")
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		names = append(names, e.Name())
	}
	return names, nil
}

// withPR：把夹具里的 PR 号换成这次冒烟用的。
func withPR(payload *py.OD, pr int64) {
	if oa, ok := get(payload, "object_attributes").(*py.OD); ok {
		for _, key := range []string{"iid", "target_iid"} {
			if _, has := oa.Get(key); has {
				oa.Set(key, pr)
			}
		}
	}
	if mr, ok := get(payload, "merge_request").(*py.OD); ok {
		mr.Set("iid", pr)
	}
}

// byWriter：换成有写权限的人发起。
func byWriter(payload *py.OD, pr int64) {
	withPR(payload, pr)
	setItem(item(payload, "user"), "username", "zhangsan")
}
