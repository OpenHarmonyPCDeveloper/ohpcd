package entry

// export-routes 子命令：清单写到标准输出或 --out 指定的文件；内容合格式，来源带着这个程序的版本号；参数不对是 2。

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/api"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/app"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/version"
)

func TestExportRoutes(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if rc := runExportRoutes(nil, &stdout, &stderr); rc != 0 {
		t.Fatalf("export-routes 返回 %d：%s", rc, stderr.String())
	}
	text := stdout.Bytes()
	if digest, errs := api.CheckRoutesDocument(text); len(errs) > 0 {
		t.Fatalf("导出的清单不合格式（摘要值 %s）：%v", digest, errs)
	}
	if want := `"source": "ohpcd-scheduler ` + version.Version + `"`; !bytes.Contains(text, []byte(want)) {
		t.Errorf("清单里没有写明来源 %s", want)
	}
	if !bytes.HasSuffix(text, []byte("}\n")) || bytes.Contains(text, []byte("\r")) {
		t.Error("清单应当以一个换行结尾，不用 CRLF")
	}
	if stderr.Len() > 0 {
		t.Errorf("正常导出时不应有错误输出：%s", stderr.String())
	}

	// --out：写到文件，内容与写到标准输出的相同；标准输出不再写
	path := filepath.Join(t.TempDir(), "routes.json")
	stdout.Reset()
	if rc := runExportRoutes([]string{"--out", path}, &stdout, &stderr); rc != 0 {
		t.Fatalf("export-routes --out 返回 %d：%s", rc, stderr.String())
	}
	stored, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读不到写出的清单：%v", err)
	}
	if !bytes.Equal(stored, text) {
		t.Error("写到文件里的清单与写到标准输出的不同")
	}
	if stdout.Len() > 0 {
		t.Error("给了 --out 时不应再写标准输出")
	}
	// 文件里的内容已经相同就不重写；内容不同就换掉
	if err := os.WriteFile(path, []byte("旧的内容\n"), 0o644); err != nil {
		t.Fatalf("写文件失败：%v", err)
	}
	if rc := runExportRoutes([]string{"--out", path}, &stdout, &stderr); rc != 0 {
		t.Fatalf("export-routes --out 返回 %d：%s", rc, stderr.String())
	}
	if stored, _ = os.ReadFile(path); !bytes.Equal(stored, text) {
		t.Error("文件里的内容不同时应当换成新导出的清单")
	}

	// 用法：多出来的参数、不认识的选项、选项缺值（与其它子命令一样：标准输出不写，标准错误里写明原因，退出码 2）
	for _, args := range [][]string{{"extra"}, {"--bogus"}, {"--out"}} {
		stdout.Reset()
		stderr.Reset()
		if rc := runExportRoutes(args, &stdout, &stderr); rc != 2 {
			t.Errorf("参数 %v 时应返回 2，返回了 %d", args, rc)
		}
		if stdout.Len() > 0 || stderr.Len() == 0 {
			t.Errorf("参数 %v 时应只写标准错误，得到 %q / %q", args, stdout.String(), stderr.String())
		}
	}
}

// TestRoutesDocumentInRepo：仓库里的路由登记清单（docs/control-routes.json）就是这个公开构建导出的那一份——内核加 CI，
// 没有 AI 的路由。路由改了就重新导出（ohpcd-scheduler export-routes --out docs/control-routes.json）。
// 按内容比较，不比行尾：Windows 检出（core.autocrlf=true）会把 LF 换成 CRLF。
func TestRoutesDocumentInRepo(t *testing.T) {
	// 照程序入口的样子定下这个构建的功能包（Run：调用方带来的在前，CI 在后）；用完恢复，别的用例按没有功能包算
	saved := extraFeatures
	t.Cleanup(func() { extraFeatures = saved })
	var stdout, stderr bytes.Buffer
	if rc := Run([]string{"export-routes"}, &stdout, &stderr); rc != 0 {
		t.Fatalf("公开构建的 export-routes 返回 %d：%s", rc, stderr.String())
	}
	stored, err := os.ReadFile(filepath.Join("..", "docs", "control-routes.json"))
	if err != nil {
		t.Fatalf("读不到仓库里的路由登记清单：%v", err)
	}
	trim := func(b []byte) []byte { return bytes.ReplaceAll(b, []byte("\r\n"), []byte("\n")) }
	if !bytes.Equal(trim(stored), trim(stdout.Bytes())) {
		t.Fatal("docs/control-routes.json 与这个公开构建导出的清单不同：路由改了就重新导出（ohpcd-scheduler export-routes --out docs/control-routes.json）")
	}
	doc, err := app.RoutesDocument(extraFeatures...)
	if err != nil {
		t.Fatalf("生成清单失败：%v", err)
	}
	if want := "ohpcd-scheduler " + version.Version; doc.Source != want {
		t.Errorf("source 是 %q，应为 %q", doc.Source, want)
	}
	if want := []string{"ci", "kernel"}; !slices.Equal(doc.Packages, want) {
		t.Errorf("packages 是 %v，应为 %v", doc.Packages, want)
	}
	if digest, errs := api.CheckRoutesDocument(stored); len(errs) > 0 {
		t.Fatalf("docs/control-routes.json 不合格式：%v", digest)
	}
}
