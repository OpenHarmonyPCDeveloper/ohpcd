package entry

// export-routes 子命令：按这个构建里登记的路由写出路由登记清单（格式 ohpcd-control-routes/1，说明见
// docs/control-routes-format.md）。门户（平台仓库）按这份清单生成转发白名单。不连库、不读配置：清单的内容取自这个
// 构建里装了哪些功能包——代码里的 CI，加上调用方带来的功能包（extraFeatures）。仓库里的 docs/control-routes.json 就是这个
// 公开构建导出的那一份，测试逐字核对（TestRoutesDocumentInRepo）。
//
// 退出码：0 正常；2 用法错；1 清单写不出来，或者不合格式（登记得不合规的路由，应当在测试里就发现）。

import (
	"bytes"
	"flag"
	"fmt"
	"io"
	"os"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/app"
)

func runExportRoutes(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("export-routes", flag.ContinueOnError)
	fs.SetOutput(stderr)
	out := fs.String("out", "", "写到这个文件；不给就写标准输出")
	fs.Usage = func() {
		fmt.Fprintln(stderr, "用法：ohpcd-scheduler export-routes [--out 文件]")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 多出来的参数 %q\n", fs.Arg(0))
		return 2
	}
	doc, err := app.RoutesDocument(extraFeatures...)
	if err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 路由登记清单生成不了：%v\n", err)
		return 1
	}
	text, err := doc.Canonical()
	if err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 路由登记清单写不出来：%v\n", err)
		return 1
	}
	if *out == "" {
		if _, err := stdout.Write(text); err != nil {
			fmt.Fprintf(stderr, "ohpcd-scheduler: 写标准输出失败：%v\n", err)
			return 1
		}
		return 0
	}
	// 文件里的内容已经相同就不重写：重复导出不改动文件
	if old, err := os.ReadFile(*out); err == nil && bytes.Equal(old, text) {
		return 0
	}
	if err := os.WriteFile(*out, text, 0o644); err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 写 %s 失败：%v\n", *out, err)
		return 1
	}
	return 0
}
