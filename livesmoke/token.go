package livesmoke

// smoke token：用门户的 JWT_SECRET 签一枚管理员令牌。
// 密钥只用来签名，任何输出里都不出现；令牌只写标准输出（不带换行）。

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

const (
	// defaultSecretsEnv 是门户的密钥文件。
	defaultSecretsEnv = "/etc/ohpcd/secrets.env"
	// defaultTokenMinutes 是令牌的缺省有效期（分钟）。
	defaultTokenMinutes = 60
)

// TokenOptions 是 `smoke token` 解析好的参数。
type TokenOptions struct {
	EnvFile string
	Minutes int
}

// RunToken 签一枚令牌写到 stdout。密钥文件读不了、缺键 → 一句话打到 stderr，退出码 1。
func RunToken(opts TokenOptions, stdout, stderr io.Writer) int {
	token, err := MintToken(opts.EnvFile, time.Now().Unix(), opts.Minutes)
	if err != nil {
		fmt.Fprintln(stderr, exitText(err))
		return 1
	}
	io.WriteString(stdout, token)
	return 0
}

// MintToken：从 envFile 取 JWT_SECRET 与 ADMIN_GITCODE_LOGINS（各取文件里第一个值），
// 签一枚从 now（秒）起 minutes 分钟有效的 HS256 令牌。载荷的字段：
// sub / username / role / iat / exp / jti。
func MintToken(envFile string, now int64, minutes int) (string, error) {
	first, err := firstValues(envFile)
	if err != nil {
		return "", err
	}
	logins, err := gatewayEnv(first, "ADMIN_GITCODE_LOGINS")
	if err != nil {
		return "", err
	}
	username, _, _ := strings.Cut(py.Strip(logins), ",")
	secret, err := gatewayEnv(first, "JWT_SECRET")
	if err != nil {
		return "", err
	}
	head, _ := json.Marshal(jwtHead{Alg: "HS256", Typ: "JWT"})
	claims, _ := json.Marshal(portalClaims{
		Sub: "0", Username: username, Role: "admin",
		Iat: now, Exp: now + int64(minutes)*60, Jti: "smoke",
	})
	signing := base64.RawURLEncoding.EncodeToString(head) + "." + base64.RawURLEncoding.EncodeToString(claims)
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(signing))
	return signing + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil)), nil
}

type jwtHead struct {
	Alg string `json:"alg"`
	Typ string `json:"typ"`
}

type portalClaims struct {
	Sub      string `json:"sub"`
	Username string `json:"username"`
	Role     string `json:"role"`
	Iat      int64  `json:"iat"`
	Exp      int64  `json:"exp"`
	Jti      string `json:"jti"`
}

// firstValues 逐行读 KEY=VALUE，每个键只记第一次出现的值。
func firstValues(path string) (*py.OD, error) {
	text, err := readTextFile(path)
	if err != nil {
		return nil, err
	}
	out := py.NewOD()
	for _, line := range py.SplitLines(text) {
		key, value, found := strings.Cut(line, "=")
		if !found {
			continue
		}
		if _, seen := out.Get(key); !seen {
			out.Set(key, value)
		}
	}
	return out, nil
}

// gatewayEnv：取 name 那一行的值，去掉首尾空白与成对的引号。
func gatewayEnv(values *py.OD, name string) (string, error) {
	v, found := values.Get(name)
	if !found {
		return "", &pyExc{kind: "SystemExit", msg: fmt.Sprintf("测试网关 env 缺少 %s", name)}
	}
	return strings.Trim(strings.Trim(py.Strip(pyStr(v)), "\""), "'"), nil
}
