package livesmoke

// 脚本依赖的外界：时钟、睡眠、随机、环境变量、HTTP 客户端。冒烟命令用真实实现；测试换成确定性的假实现，
// 这样金样里的秒数、投递 id 都能对上。

import (
	"net/http"
	"os"
	"time"
)

type runtime struct {
	clock   func() float64
	wall    func() time.Time // 墙上时间（本地时区）：接入层冒烟的批次标签与 PR 号取自它
	sleep   func(sec float64)
	newHex  func() string
	getenv  func(name string) string
	newHTTP func() *http.Client
}

func realRuntime() *runtime {
	return &runtime{
		clock: func() float64 {
			now := time.Now()
			return float64(now.Unix()) + float64(now.Nanosecond())/1e9
		},
		wall: time.Now,
		sleep: func(sec float64) {
			time.Sleep(time.Duration(sec * float64(time.Second)))
		},
		newHex:  randomHex,
		getenv:  os.Getenv,
		newHTTP: func() *http.Client { return nil },
	}
}
